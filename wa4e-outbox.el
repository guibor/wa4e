;;; wa4e-outbox.el --- Durable local drafts and send recovery -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: MIT

;;; Code:
(require 'wa4e-bridge)
(require 'cl-lib)
(defvar wa4e-compose--buffers)
(defvar wa4e-compose--reply)
(defvar wa4e-compose--pending)
(defvar wa4e-compose-jid)
(defvar wa4e-compose--name)
(defvar wa4e-compose--attempt)
(defvar wa4e-compose--uncertain)
(defvar wa4e-compose--closing)
(defvar wa4e-compose--session)
(defvar wa4e-compose--snapshot-image)
(defvar wa4e-compose-image)
(declare-function wa4e-compose-buffer "wa4e-compose" (chat &optional reply-message))
(declare-function wa4e-compose--label "wa4e-compose" (text width))
(declare-function wa4e-compose--sent "wa4e-compose" (buf request &optional failure request-id))
(declare-function wa4e-compose--unchanged-p "wa4e-compose" (request))
(require 'seq)

(declare-function wa4e--by-jid "wa4e-headers" (jid))
(declare-function wa4e--open "wa4e" (chat &optional keep-focus through-id))
(declare-function wa4e--show-draft "wa4e" (buf))
(declare-function wa4e--render-headers "wa4e-headers" (&rest args))
(declare-function wa4e-compose-restore-image "wa4e-media" (image))

(defvar wa4e-outbox--root nil)
(defvar wa4e-outbox--items (make-hash-table :test #'equal))
(defvar wa4e-outbox--by-jid (make-hash-table :test #'equal))
(defvar-local wa4e-outbox--timer nil)
(defvar-local wa4e-outbox--saved nil)
(defvar-local wa4e-outbox--key nil)
(defvar-local wa4e-outbox--root-at-open nil)
(defvar-local wa4e-outbox--image nil)
(defvar-local wa4e-outbox--image-key nil)
(defvar wa4e-outbox--restoring nil)
(defvar wa4e-outbox--preserve nil)
(defvar wa4e-outbox--buffer nil)
(defvar wa4e-outbox--selection nil)

(defun wa4e-outbox--path (key &optional attachment)
  (unless (and wa4e-outbox--root (stringp key)
               (string-match-p (rx string-start (= 64 (any "0-9a-f")) string-end) key))
    (error "Invalid WhatsApp recovery key"))
  (expand-file-name (concat key (if attachment ".png64" ".json")) wa4e-outbox--root))

(defun wa4e-outbox--write (file contents)
  "Replace FILE atomically with private UTF-8 CONTENTS."
  (when (>= (string-bytes contents) (* 16 1024 1024))
    (user-error "Draft exceeds the local recovery limit. Shorten it before leaving"))
  (let ((tmp (make-temp-file (expand-file-name ".saving-" wa4e-outbox--root)))
        (coding-system-for-write (if (multibyte-string-p contents) 'utf-8-unix 'no-conversion))
        (write-region-inhibit-fsync nil))
    (unwind-protect
        (progn
          (set-file-modes tmp #o600)
          (write-region contents nil tmp nil 'silent)
          (rename-file tmp file t))
      (when (file-exists-p tmp) (delete-file tmp)))))

(defun wa4e-outbox--read (key &optional attachment)
  (let* ((file (wa4e-outbox--path key attachment))
         (attrs (file-attributes file)))
    (unless (and attrs (null (file-attribute-type attrs))
                 (< (file-attribute-size attrs) (* 16 1024 1024)))
      (error "WhatsApp recovery file missing or invalid"))
    (with-temp-buffer
      (let ((coding-system-for-read 'utf-8-unix))
        (insert-file-contents file))
      (if attachment (buffer-string)
        (json-parse-buffer :object-type 'alist :null-object nil :false-object nil)))))

(defun wa4e-outbox--index (key item)
  ;; Keep only metadata in memory. In particular, no text or image payloads.
  (unless (and (stringp (alist-get 'jid item)) (numberp (alist-get 'at item))
               (member (alist-get 'status item) '("draft" "pending" "failed" "unknown")))
    (error "Invalid WhatsApp recovery file"))
  (cl-pushnew key (gethash (alist-get 'jid item) wa4e-outbox--by-jid) :test #'equal)
  (puthash key (seq-remove (lambda (p) (memq (car p) '(text reply))) item)
           wa4e-outbox--items))

(defun wa4e-outbox--unlink-image (image)
  (when (and image (not (cl-loop for meta being the hash-values of wa4e-outbox--items
                                 thereis (equal image (alist-get 'image meta)))))
    (let ((file (wa4e-outbox--path image t)))
      (when (file-exists-p file) (delete-file file)))))

(defun wa4e-outbox--delete (key)
  (when-let* ((item (gethash key wa4e-outbox--items)))
    (delete-file (wa4e-outbox--path key))
    (remhash key wa4e-outbox--items)
    (let* ((jid (alist-get 'jid item))
           (remaining (delete key (gethash jid wa4e-outbox--by-jid))))
      (if remaining (puthash jid remaining wa4e-outbox--by-jid)
        (remhash jid wa4e-outbox--by-jid)))
    (wa4e-outbox--unlink-image (alist-get 'image item))
    (wa4e-outbox--render)))

(defun wa4e-outbox--save (key item)
  (let ((old (gethash key wa4e-outbox--items)))
    (wa4e-outbox--write (wa4e-outbox--path key) (json-serialize item))
    (wa4e-outbox--index key item)
    (wa4e-outbox--unlink-image (alist-get 'image old))
    (wa4e-outbox--render)))

(defun wa4e-outbox--entries (&optional jid)
  (let (rows)
    (if jid
        (dolist (key (gethash jid wa4e-outbox--by-jid))
          (when-let* ((meta (gethash key wa4e-outbox--items)))
            (push (cons key meta) rows)))
      (maphash (lambda (key item) (push (cons key item) rows)) wa4e-outbox--items))
    (sort rows (lambda (x y) (> (alist-get 'at (cdr x)) (alist-get 'at (cdr y)))))))

(defun wa4e-outbox--ours ()
  (and wa4e-outbox--root (equal wa4e-outbox--root wa4e-outbox--root-at-open)
       wa4e-compose-jid (eq (gethash wa4e-compose-jid wa4e-compose--buffers) (current-buffer))))

(defun wa4e-outbox--cancel-timer ()
  (when wa4e-outbox--timer (cancel-timer wa4e-outbox--timer))
  (setq wa4e-outbox--timer nil))

(defun wa4e-outbox--new-key ()
  (secure-hash 'sha256 (format "%s/%s/%s/%s" wa4e-compose-jid
                               (current-time) (emacs-pid) (random))))

(defun wa4e-outbox--checkpoint (&optional submit)
  "Save the draft and, for SUBMIT, persist its attempt before dispatch."
  (wa4e-outbox--cancel-timer)
  (when (wa4e-outbox--ours)
    (save-restriction
      (widen)
      (let* ((old (gethash wa4e-outbox--key wa4e-outbox--items))
             (prior (or wa4e-compose--pending (cdr wa4e-compose--uncertain)))
             (changed (and prior (not (wa4e-compose--unchanged-p prior))))
             (existing (alist-get 'attempt_id old)))
        (cond
         ((and (not submit) prior (not changed)) nil)
         ((and old (not submit)
               (equal wa4e-outbox--saved (list (buffer-chars-modified-tick)
                                               wa4e-compose--reply wa4e-compose-image))) nil)
         ((not (or wa4e-compose-image wa4e-compose--reply (> (buffer-size) 0)))
          (unless existing (wa4e-outbox--delete wa4e-outbox--key))
          (setq wa4e-outbox--key nil))
         (t
          (let* ((key (if (and old (not (and existing changed)))
                          wa4e-outbox--key (wa4e-outbox--new-key)))
                 (id (and submit (wa4e-outbox--new-key)))
                 (image (when wa4e-compose-image
                          (unless (eq wa4e-compose-image wa4e-outbox--image)
                            (setq wa4e-outbox--image-key (secure-hash 'sha256 wa4e-compose-image)
                                  wa4e-outbox--image wa4e-compose-image))
                          (let ((path (wa4e-outbox--path wa4e-outbox--image-key t)))
                            (unless (file-exists-p path)
                              (wa4e-outbox--write path wa4e-compose-image)))
                          wa4e-outbox--image-key)))
            (unless image (setq wa4e-outbox--image nil wa4e-outbox--image-key nil))
            (wa4e-outbox--save
             key (list (cons 'jid wa4e-compose-jid) (cons 'name wa4e-compose--name)
                       (cons 'at (float-time)) (cons 'attempt_id id)
                       (cons 'status (if submit "pending" "draft"))
                       (cons 'text (buffer-substring-no-properties (point-min) (point-max)))
                       (cons 'image image)
                       (cons 'reply (seq-filter (lambda (p) (memq (car p)
                                                            '(id chat_jid sender sender_name
                                                              from_me text media_type)))
                                               wa4e-compose--reply))))
            (setq wa4e-outbox--key key
                  wa4e-outbox--saved (list (buffer-chars-modified-tick)
                                           wa4e-compose--reply wa4e-compose-image))
            id)))))))

(defun wa4e-outbox-schedule (&rest _)
  "Coalesce typing into one local checkpoint after a short pause."
  (when (and (wa4e-outbox--ours) (not wa4e-outbox--restoring))
    (wa4e-outbox--cancel-timer)
    (setq wa4e-outbox--timer
          (run-at-time
           0.65 nil
           (lambda (buf)
             (when (buffer-live-p buf)
               (with-current-buffer buf
                 (condition-case nil (wa4e-outbox--checkpoint)
                   (error (message "WA · Could not save this draft locally. Keep it open."))))))
           (current-buffer)))))

(defun wa4e-outbox--forget ()
  (wa4e-outbox--cancel-timer)
  (when (and (wa4e-outbox--ours) (not wa4e-outbox--preserve)
             (not (or wa4e-compose--pending wa4e-compose--uncertain)))
    (wa4e-outbox--delete wa4e-outbox--key)))

(defun wa4e-outbox-attach (&optional restore)
  "Attach the current composer to its profile.  RESTORE reads one draft on demand."
  (when (and wa4e-outbox--root (eq wa4e-compose--session (wa4e-bridge-session)))
    (setq wa4e-outbox--root-at-open wa4e-outbox--root)
    (add-hook 'after-change-functions #'wa4e-outbox-schedule nil t)
    (when-let* ((entry (and restore (or wa4e-outbox--selection
                                        (car (wa4e-outbox--entries wa4e-compose-jid)))))
                (data (wa4e-outbox--read (car entry))))
      (unless (equal wa4e-compose-jid (alist-get 'jid data)) (error "Draft chat changed"))
      (let ((wa4e-outbox--restoring t)
            (buffer-undo-list t))
        (setq wa4e-outbox--key (car entry)
              wa4e-compose--reply (alist-get 'reply data))
        (insert (alist-get 'text data))
        (when-let* ((hash (alist-get 'image data)))
          (let ((image (wa4e-outbox--read hash t)))
            (unless (equal hash (secure-hash 'sha256 image)) (error "Draft image has changed"))
            (wa4e-compose-restore-image image)))
        (setq wa4e-outbox--saved (list (buffer-chars-modified-tick)
                                       wa4e-compose--reply wa4e-compose-image))
        (when (member (alist-get 'status data) '("pending" "unknown"))
          (setq wa4e-compose--attempt (alist-get 'attempt_id data)
                wa4e-compose--snapshot-image wa4e-compose-image
                wa4e-compose--uncertain
                (cons nil (cons (buffer-chars-modified-tick) wa4e-compose--reply))))))))

(defun wa4e-outbox--close-hidden (buffer attempt)
  (when (and (buffer-live-p buffer) (not (get-buffer-window buffer t)))
    (with-current-buffer buffer
      (when (and (wa4e-outbox--ours) (equal attempt wa4e-compose--attempt)
                 wa4e-compose--uncertain
                 (wa4e-compose--unchanged-p (cdr wa4e-compose--uncertain)))
        (let ((wa4e-compose--closing t) (wa4e-outbox--preserve t))
          (kill-buffer buffer))))))

(defun wa4e-outbox-result (jid attempt status)
  "Record STATUS only for the exact JID and ATTEMPT. Never dispatch here."
  (when (and attempt wa4e-outbox--root)
    (when-let* ((buf (gethash jid wa4e-compose--buffers)))
      (when (and (buffer-live-p buf) (equal attempt (buffer-local-value 'wa4e-compose--attempt buf)))
        (with-current-buffer buf
          (when (and (wa4e-outbox--ours) (eq wa4e-compose--session (wa4e-bridge-session))
                     (or wa4e-compose--uncertain wa4e-compose--pending)
                     (member status '("sent" "failed")))
            (unless wa4e-compose--pending
              (setq wa4e-compose--pending (cdr wa4e-compose--uncertain)))
            (wa4e-compose--sent buf wa4e-compose--pending
                                (and (equal status "failed") "Not sent. Check the Outbox."))))))
    (when-let* ((entry (cl-find-if (lambda (e) (equal attempt (alist-get 'attempt_id (cdr e))))
                                   (wa4e-outbox--entries jid)))
                (key (car entry)))
      (cond
       ((equal status "sent") (wa4e-outbox--delete key))
       ((and (member status '("failed" "unknown"))
             (not (member (alist-get 'status (cdr entry)) (list "failed" status))))
        (let ((data (wa4e-outbox--read key)))
          (setf (alist-get 'status data) status)
          (wa4e-outbox--save key data))))
      (when (equal status "unknown")
        (run-at-time 2 nil #'wa4e-outbox--close-hidden (gethash jid wa4e-compose--buffers) attempt))
      (wa4e--render-headers))))

(defun wa4e-outbox-check ()
  "Check unresolved receipts locally. No automatic retries."
  (interactive)
  (when (and wa4e-outbox--root (wa4e-bridge-live-p))
    (let ((session (wa4e-bridge-session)))
      (dolist (entry (wa4e-outbox--entries))
        (let ((attempt (alist-get 'attempt_id (cdr entry)))
              (jid (alist-get 'jid (cdr entry))))
          (when (and attempt (member (alist-get 'status (cdr entry)) '("unknown" "pending"))
                     (not (when-let* ((buf (gethash jid wa4e-compose--buffers)))
                            (and (buffer-live-p buf)
                                 (buffer-local-value 'wa4e-compose--pending buf)
                                 (equal attempt (buffer-local-value 'wa4e-compose--attempt buf))))))
            (wa4e-bridge-call
             "message.status" (list (cons 'jid jid) (cons 'attempt_id attempt))
             (lambda (data)
               (when (and (eq session (wa4e-bridge-session))
                          (equal jid (alist-get 'jid data))
                          (equal attempt (alist-get 'attempt_id data)))
                 (let ((status (alist-get 'status data)))
                   (when (or (not (equal status "sent")) (alist-get 'id data))
                     (wa4e-outbox-result jid attempt
                                         (if (equal status "pending") "unknown" status))))))
             #'ignore)))))))

(defun wa4e-outbox-start ()
  (let* ((cache (wa4e-bridge-wacli-p))
         (dir (and (stringp cache) (not (file-remote-p cache))
                   (expand-file-name "outbox-v1/" cache))))
    (unless (equal dir wa4e-outbox--root)
      (wa4e-outbox-stop)
      (when dir
        (let ((modes (default-file-modes)))
          (unwind-protect (progn (set-default-file-modes #o700) (make-directory dir t))
            (set-default-file-modes modes)))
        (set-file-modes dir #o700)
        (setq wa4e-outbox--root dir)
        (dolist (file (directory-files dir nil "\\.json\\'"))
          (let ((key (file-name-base file)))
            (condition-case nil (wa4e-outbox--index key (wa4e-outbox--read key))
              (error (message "WA · One recovery file could not be read. Kept on disk.")))))))
    (when dir
      (dolist (buf (hash-table-values wa4e-compose--buffers))
        (when (buffer-live-p buf)
          (with-current-buffer buf
            (when (derived-mode-p 'wa4e-compose-mode)
              (wa4e-outbox-attach)
              (wa4e-outbox-schedule))))))))

(defun wa4e-outbox-stop ()
  (setq wa4e-outbox--root nil)
  (clrhash wa4e-outbox--items)
  (clrhash wa4e-outbox--by-jid)
  (when (buffer-live-p wa4e-outbox--buffer) (kill-buffer wa4e-outbox--buffer)))

(defun wa4e-outbox-flush ()
  "Save all open drafts, refusing to close on failure."
  (when wa4e-outbox--root
    (dolist (buf (hash-table-values wa4e-compose--buffers))
      (when (buffer-live-p buf) (with-current-buffer buf (wa4e-outbox--checkpoint)))))
  t)

(defun wa4e-outbox--render ()
  (when (buffer-live-p wa4e-outbox--buffer)
    (with-current-buffer wa4e-outbox--buffer
      (let ((inhibit-read-only t) (pos (line-number-at-pos)))
        (erase-buffer)
        (dolist (entry (wa4e-outbox--entries))
          (let ((row (cdr entry)))
            (insert (propertize
                     (format "  %s   %-14s  %s%s\n"
                             (format-time-string "%d %b %H:%M" (alist-get 'at row))
                             (pcase (alist-get 'status row)
                               ("failed" "Not sent") ("pending" "Checking")
                               ("unknown" "Check chat") (_ "Draft"))
                             (wa4e-compose--label (alist-get 'name row) 40)
                             (if (alist-get 'image row) "  [image]" ""))
                     'wa4e-outbox-key (car entry)))))
        (when (zerop (buffer-size)) (insert "  No drafts or unresolved sends.\n"))
        (goto-char (point-min))
        (forward-line (min (1- pos) (1- (count-lines (point-min) (point-max)))))))))

(defun wa4e-outbox-open ()
  "Open this entry without sending. Reuse the existing composer for this chat."
  (interactive)
  (let* ((key (get-text-property (point) 'wa4e-outbox-key))
         (row (or (gethash key wa4e-outbox--items) (user-error "Choose an Outbox entry")))
         (jid (alist-get 'jid row))
         (buf (gethash jid wa4e-compose--buffers))
         (wa4e-outbox--selection (cons key row)))
    (when (and (buffer-live-p buf) (not (equal key (buffer-local-value 'wa4e-outbox--key buf))))
      (with-current-buffer buf
        (when wa4e-compose--pending (user-error "Another send is in progress"))
        (wa4e-outbox--checkpoint)
        (let ((wa4e-compose--closing t) (wa4e-outbox--preserve t))
          (unless (kill-buffer buf) (user-error "Existing draft remains open")))))
    (quit-window)
    (wa4e--open (or (wa4e--by-jid jid) row))
    (let ((draft (wa4e-compose-buffer (or (wa4e--by-jid jid) row))))
      (unless (equal key (buffer-local-value 'wa4e-outbox--key draft))
        (user-error "Draft changed. Open the Outbox again"))
      (wa4e--show-draft draft))))

(defvar-keymap wa4e-outbox-mode-map
  "RET" #'wa4e-outbox-open "g" #'wa4e-outbox-check "q" #'quit-window)
(define-derived-mode wa4e-outbox-mode special-mode "WA Outbox"
  "Review drafts and unresolved sends."
  (setq-local header-line-format "  Outbox    RET review   g check receipts   q back"
              truncate-lines t bidi-paragraph-direction 'left-to-right)
  (buffer-disable-undo))

(defun wa4e-outbox ()
  "Show recoverable drafts and unresolved sends in a single buffer."
  (interactive)
  (unless wa4e-outbox--root (user-error "Open your wacli inbox first"))
  (wa4e-outbox-flush)
  (setq wa4e-outbox--buffer (get-buffer-create "*wa4e Outbox*"))
  (with-current-buffer wa4e-outbox--buffer (wa4e-outbox-mode))
  (wa4e-outbox--render)
  (switch-to-buffer wa4e-outbox--buffer)
  (wa4e-outbox-check))

(provide 'wa4e-outbox)
;;; wa4e-outbox.el ends here
