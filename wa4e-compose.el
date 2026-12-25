;;; wa4e-compose.el --- WhatsApp drafts and replies -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:

;; Each chat has one text buffer.  The recipient and reply target stay out
;; of the editable text, and the buffer belongs to one bridge session.

;;; Code:

(require 'subr-x)
(require 'wa4e-bridge)
(require 'wa4e-media)
(require 'wa4e-outbox)
(declare-function wa4e--hide-draft "wa4e" (&optional draft retire))

(declare-function wa4e--compose-finished "wa4e" (jid sent-p))
(declare-function wa4e-refresh "wa4e" (&optional sync))
(declare-function wa4e--by-jid "wa4e-headers" (jid))

;; A defcustom retains the old default in a running daemon. Migrate once
;; when upgrading the pre-group-policy version. Respect Customize settings.
(when (and (featurep 'wa4e-compose)
           (not (fboundp 'wa4e-compose--group-size))
           (bound-and-true-p wa4e-compose-confirm-send)
           (not (get 'wa4e-compose-confirm-send 'customized-value))
           (not (get 'wa4e-compose-confirm-send 'saved-value))
           (not (get 'wa4e-compose-confirm-send 'theme-value)))
  (set-default 'wa4e-compose-confirm-send nil))

(defcustom wa4e-compose-confirm-send nil
  "Ask before every live message or reaction, independently of group settings.
The offline demo skips all send confirmations."
  :type 'boolean
  :group 'wa4e)

(defcustom wa4e-compose-confirm-large-groups t
  "Ask before sending to groups over `wa4e-compose-large-group-threshold'.
Also ask when a group's member count is unknown."
  :type 'boolean
  :group 'wa4e)

(defcustom wa4e-compose-large-group-threshold 10
  "Largest group eligible for sending without the large-group prompt."
  :type 'natnum
  :group 'wa4e)

(defcustom wa4e-compose-restore-english nil
  "On macOS, return to the last English keyboard after sending Hebrew.
Only switch if the unchanged draft still has focus when the send is
confirmed and the active macOS keyboard is still Hebrew."
  :type 'boolean
  :group 'wa4e)

(defcustom wa4e-compose-discard-word-threshold 20
  "Ask before discarding a draft with more than this many words.
Count only the typed body, independently for each draft.  Set to nil
to skip discard prompts regardless of length.  A pending send still
needs attention when exiting the session."
  :type '(choice (natnum :tag "Words") (const :tag "Never ask" nil))
  :group 'wa4e)

(defvar wa4e-compose--buffers (make-hash-table :test #'equal))
(defvar-local wa4e-compose-jid nil "Recipient of this WhatsApp draft.")
(defvar-local wa4e-compose--name nil)
(defvar-local wa4e-compose--recipient nil)
(defvar-local wa4e-compose--reply nil)
(defvar-local wa4e-compose--session nil)
(defvar-local wa4e-compose--pending nil)
(defvar-local wa4e-compose--attempt nil)
(defvar-local wa4e-compose--snapshot-image nil)
(defvar-local wa4e-compose--uncertain nil
  "Pair of bridge request ID and draft snapshot awaiting an outgoing copy.")
(defvar-local wa4e-compose--header nil)
(defvar wa4e-compose--closing nil)

(defun wa4e-compose-rebind-session (old new)
  "Move idle drafts from OLD to NEW on an explicit same-cache reconnect."
  (when (and old new (eq new (wa4e-bridge-session))
             (process-get old 'wa4e-cache)
             (equal (process-get old 'wa4e-cache) (process-get new 'wa4e-cache)))
    (dolist (buf (hash-table-values wa4e-compose--buffers))
      (when (buffer-live-p buf)
        (with-current-buffer buf
          (when (and (eq wa4e-compose--session old) (not wa4e-compose--pending))
            (setq wa4e-compose--session new)))))))

(defun wa4e-compose--label (text width)
  "Keep TEXT on one line within WIDTH columns of a left-to-right label."
  (bidi-string-mark-left-to-right
   (truncate-string-to-width
    (string-trim
     (replace-regexp-in-string
      "[[:cntrl:]\u061c\u200e\u200f\u2028-\u202e\u2066-\u2069]+" " "
      (substring-no-properties (or text ""))))
    width nil nil "…")))

(defun wa4e-compose--update-header ()
  "Display the recipient, current reply and send state outside the draft."
  (let* ((reply wa4e-compose--reply)
         (text (alist-get 'text reply)))
    (setq wa4e-compose--header
          (concat
           (when wa4e-bridge-fixture "DEMO   ")
           (cond (wa4e-compose--pending "Sending to ")
                 (wa4e-compose--uncertain "Check sent copy · ")
                 (t "To "))
           wa4e-compose--name
           (when wa4e-compose-image "   [image] C-c C-x remove")
           (if reply
               (concat "   ↪ " (wa4e-compose--label
                                (if (alist-get 'from_me reply) "You"
                                  (or (alist-get 'sender_name reply)
                                      (alist-get 'sender reply))) 18)
                       "  " (wa4e-compose--label
                             (if (string-blank-p (or text ""))
                                 (or (alist-get 'media_type reply) "Message")
                               text) 60))
             "   C-c C-c send   C-c e emoji   C-c C-k keep draft"))))
  (force-mode-line-update))

(defun wa4e-compose--check ()
  "Require a draft created for a chat."
  (unless (and wa4e-compose-jid
               (eq (current-buffer) (gethash wa4e-compose-jid wa4e-compose--buffers)))
    (user-error "Open a WhatsApp draft first")))

(defun wa4e-compose-draft-p (jid)
  "Return non-nil if JID has unsent text or a reply target."
  (let ((buf (gethash jid wa4e-compose--buffers)))
    (if (buffer-live-p buf)
        (with-current-buffer buf
          (or (> (buffer-size) 0) (and (or wa4e-compose-image wa4e-compose--reply) t)))
      (and (gethash jid wa4e-outbox--by-jid) t))))

(defun wa4e-compose-draft-chats ()
  "Return chat records for drafts, including contacts without history."
  (let (chats)
    (maphash (lambda (jid buf)
               (when (wa4e-compose-draft-p jid)
                 (push (list (cons 'jid jid)
                             (cons 'name (buffer-local-value 'wa4e-compose--name buf)))
                       chats)))
             wa4e-compose--buffers)
    (dolist (row (wa4e-outbox--entries))
      (let ((jid (alist-get 'jid (cdr row))))
        (unless (cl-find jid chats :key (lambda (chat) (alist-get 'jid chat)) :test #'equal)
          (push (cdr row) chats))))
    chats))

(defun wa4e-compose--forget ()
  "Remove this buffer from the chat index."
  (when (eq (current-buffer) (gethash wa4e-compose-jid wa4e-compose--buffers))
    (wa4e-outbox--forget)
    (remhash wa4e-compose-jid wa4e-compose--buffers)))

(defun wa4e-compose--long-draft-p ()
  "Check the entire editable body, even if the draft is narrowed."
  (and wa4e-compose-discard-word-threshold
       (save-restriction
         (widen)
         (> (count-words (point-min) (point-max))
            wa4e-compose-discard-word-threshold))))

(defun wa4e-compose--allow-kill ()
  "Check for unsent messages before an ordinary buffer kill."
  (or wa4e-compose--closing
      (and (not wa4e-compose--pending)
           (or (not (wa4e-compose--long-draft-p))
               (y-or-n-p "Discard this WhatsApp draft? ")))))

(defun wa4e-compose--allow-close ()
  "Ask once on exit if a draft is long or a send is still pending."
  (let ((drafts 0) (pending 0) long)
    (maphash (lambda (jid buf)
               (when (buffer-live-p buf)
                 (with-current-buffer buf
                   (when wa4e-compose--pending (setq pending (1+ pending)))
                   (when (wa4e-compose-draft-p jid)
                     (setq drafts (1+ drafts)
                           long (or long (wa4e-compose--long-draft-p)))))))
             wa4e-compose--buffers)
    (cond ((and wa4e-outbox--root
                (cl-every (lambda (buf) (or (not (buffer-live-p buf))
                                             (with-current-buffer buf (wa4e-outbox--ours))))
                          (hash-table-values wa4e-compose--buffers)))
           (wa4e-outbox-flush))
          ((> pending 0)
           (y-or-n-p (format "Still waiting for %d WhatsApp send%s. Close all drafts anyway? "
                             pending (if (= pending 1) "" "s"))))
          (long (y-or-n-p (format "Discard %d unsent WhatsApp draft%s? "
                                  drafts (if (= drafts 1) "" "s"))))
          (t t))))

(add-hook 'kill-emacs-query-functions #'wa4e-compose--allow-close)

(defun wa4e-compose-close-all ()
  "Close this session's drafts, checking length and pending sends once.
Signal a user error on cancellation so the caller leaves the session intact."
  (unless (wa4e-compose--allow-close) (user-error "WhatsApp drafts kept"))
  (let ((wa4e-compose--closing t) (wa4e-outbox--preserve t))
    (dolist (buf (hash-table-values wa4e-compose--buffers))
      (when (and (buffer-live-p buf) (not (kill-buffer buf)))
        (user-error "Could not close a WhatsApp draft"))))
  t)

(defun wa4e-compose--clear ()
  "Clear draft text, undo history and the reply target."
  (widen)
  (let ((inhibit-read-only t) (wa4e-outbox--restoring t))
    (when (wa4e-outbox--ours) (wa4e-outbox--delete wa4e-outbox--key))
    (setq wa4e-outbox--key nil wa4e-compose--attempt nil wa4e-compose--snapshot-image nil
          wa4e-outbox--saved nil wa4e-outbox--image nil wa4e-outbox--image-key nil)
    (when wa4e-compose-image (wa4e-compose-remove-image t))
    (erase-buffer))
  (buffer-disable-undo)
  (buffer-enable-undo)
  (setq wa4e-compose--reply nil wa4e-compose--uncertain nil)
  (set-buffer-modified-p nil)
  (wa4e-compose--update-header))

(defun wa4e-compose-cancel ()
  "Hide the composer and save the draft locally when using wacli."
  (interactive)
  (wa4e-compose--check)
  (wa4e-outbox--checkpoint)
  (wa4e--compose-finished wa4e-compose-jid nil))

(defun wa4e-compose-discard ()
  "Discard this draft and its reply target, then leave the composer."
  (interactive)
  (wa4e-compose--check)
  (when wa4e-compose--pending (user-error "A send is still in progress"))
  (when (wa4e-compose--allow-kill)
    (wa4e-compose--clear)
    (wa4e-compose-cancel)))

(defun wa4e-compose-unquote ()
  "Remove the reply target without changing the text."
  (interactive)
  (wa4e-compose--check)
  (setq wa4e-compose--reply nil)
  (wa4e-outbox-schedule)
  (wa4e-compose--update-header))

(defun wa4e-compose--unchanged-p (request)
  "Is the current text and quote still the one in REQUEST?"
  (and (= (car request) (buffer-chars-modified-tick))
       (eq wa4e-compose--snapshot-image wa4e-compose-image)
       (eq (cdr request) wa4e-compose--reply)))

(defun wa4e-compose--not-submitted-p (failure)
  "Return non-nil for a definite refusal before dispatch."
  (string-match-p
   (rx (or "not submitted" "before dispatch"
           (seq string-start (or "Not sent." "Read-only session" "Bridge is not running"
                                 "Cannot encode bridge request" "Bridge request exceeds"))))
   failure))

(defun wa4e-compose--restore-keyboard ()
  "Restore the Mac keyboard for a confirmed, foreground Hebrew draft.
Run locally and asynchronously.  Never pass draft text to the helper."
  (when (and wa4e-compose-restore-english (eq system-type 'darwin)
             (display-graphic-p) (eq t (frame-focus-state))
             (eq (current-buffer) (window-buffer (selected-window)))
             (save-restriction
               (widen)
               (save-excursion
                 (goto-char (point-min))
                 (re-search-forward "[\u0590-\u05ff\ufb1d-\ufb4f]" nil t))))
    (let ((default-directory wa4e-bridge--root))
      (make-process
       :name "wa4e-keyboard" :buffer nil :noquery t :connection-type 'pipe
       :command (list wa4e-python-program "-I" "-S"
                      (expand-file-name "python/wa4e_keyboard.py" default-directory))
       :sentinel (lambda (proc _event)
                   (when (or (eq (process-status proc) 'signal)
                             (and (eq (process-status proc) 'exit)
                                  (/= (process-exit-status proc) 0)))
                     (message "WA · Sent. Could not restore the Mac keyboard.")))))))

(defun wa4e-compose--sent (buf request &optional failure request-id)
  "Finish REQUEST in BUF, preserving any newer edits or handling FAILURE."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (when (eq request wa4e-compose--pending)
        (when (and wa4e-compose--attempt (not (wa4e-compose--unchanged-p request)))
          (condition-case nil (wa4e-outbox--checkpoint)
            (error
             (setq wa4e-outbox--key nil)
             (display-warning 'wa4e "Could not save newer edits. Keep this draft open."))))
        (setq wa4e-compose--pending nil wa4e-compose--uncertain nil)
        (cond
         ((and failure (wa4e-compose--not-submitted-p failure))
          (setq wa4e-compose--attempt nil)
          (wa4e-compose--update-header)
          (message "%s" (if (string-prefix-p "Not sent." failure) failure
                          (concat "Not sent. " failure))))
         (failure
          (when (and (or wa4e-compose--attempt (integerp request-id)) (wa4e-compose--unchanged-p request))
            (setq wa4e-compose--uncertain (cons request-id request)))
          (wa4e-compose--update-header)
          (if (and wa4e-compose--uncertain (wa4e-bridge-wacli-p))
              (message "WA · Checking sent history. Draft kept. No automatic retry.")
            (message "WA · Check the chat before retrying. %s" failure)))
         ((wa4e-compose--unchanged-p request)
          ;; A missing local helper must never leave a sent draft open.
          (condition-case nil
              (wa4e-compose--restore-keyboard)
            (error (message "WA · Sent. Could not start the Mac keyboard helper.")))
          (wa4e-compose--clear)
          (wa4e--compose-finished wa4e-compose-jid t))
         (t
          (wa4e-compose--update-header)
          (wa4e-refresh)
          (message "Original sent. Your newer edits are still in the draft.")))))))

(defun wa4e-compose-confirm-copy (data)
  "Resolve a lost acknowledgement from a verified outgoing copy in DATA."
  (let* ((jid (alist-get 'jid data))
         (buf (gethash jid wa4e-compose--buffers)))
    (when (and (buffer-live-p buf) (alist-get 'id data))
      (with-current-buffer buf
        (when (and wa4e-compose--uncertain (not wa4e-compose--pending)
                   (eq wa4e-compose--session (wa4e-bridge-session))
                   (equal jid wa4e-compose-jid)
                   (not wa4e-compose--attempt)
                   (integerp (car wa4e-compose--uncertain))
                   (eql (car wa4e-compose--uncertain) (alist-get 'request_id data)))
          (setq wa4e-compose--pending (cdr wa4e-compose--uncertain))
          (wa4e-compose--sent buf wa4e-compose--pending))))))

(defun wa4e-compose--group-size (jid recipient)
  "Return the latest group size for JID, falling back to RECIPIENT.
Return `unknown' for groups lacking a roster, or nil for a direct recipient."
  (let* ((chat (or (and (fboundp 'wa4e--by-jid) (wa4e--by-jid jid)) recipient))
         (size (alist-get 'group_size chat)))
    (when (or (alist-get 'is_group chat)
              (alist-get 'is_community chat)
              (string-suffix-p "@g.us" jid))
      (if (and (integerp size) (> size 0)) size 'unknown))))

(defun wa4e-compose--send-prompt (size name jid &optional emoji)
  "Return a prompt for sending text or EMOJI to NAME at JID given SIZE."
  (when (and (not wa4e-bridge-fixture)
             (or wa4e-compose-confirm-send
                 (and wa4e-compose-confirm-large-groups size
                      (or (eq size 'unknown) (> size wa4e-compose-large-group-threshold)))))
    (format "%s %s <%s>%s? "
            (if emoji (format "React %s in" emoji) "Send WhatsApp message to")
            name jid
            (cond ((eq size 'unknown) " (group size unknown)")
                  (size (format " (%d members)" size))
                  (t "")))))

(defun wa4e-compose--guard-group (params size prompt)
  "Have wacli recheck SIZE before dispatch when no PROMPT was needed."
  (if (and (not prompt) (integerp size) wa4e-compose-confirm-large-groups
           (not wa4e-bridge-fixture) (wa4e-bridge-wacli-p))
      (cons (cons 'max_unconfirmed_group_size wa4e-compose-large-group-threshold) params)
    params))

(defun wa4e-compose-send (&optional retry)
  "Send the draft once.  With prefix RETRY, deliberately repeat an uncertain send."
  (interactive "P")
  (wa4e-compose--check)
  (when wa4e-compose--pending (user-error "A send is still in progress"))
  (when (and (not retry) wa4e-compose--uncertain
             (wa4e-compose--unchanged-p (cdr wa4e-compose--uncertain)))
    (user-error "Check WhatsApp first. Use C-u C-c C-c only if the message is missing"))
  (when (buffer-narrowed-p) (user-error "Widen the draft before sending"))
  (unless (eq wa4e-compose--session (wa4e-bridge-session))
    (user-error "Draft belongs to a previous session.  Copy it to a new draft"))
  (wa4e-bridge-require-write)
  (wa4e-compose-validate-image)
  (let* ((buf (current-buffer))
         (image wa4e-compose-image)
         (session wa4e-compose--session)
         (jid wa4e-compose-jid)
         (size (wa4e-compose--group-size jid wa4e-compose--recipient))
         (prompt (wa4e-compose--send-prompt size wa4e-compose--name jid))
         (request (cons (buffer-chars-modified-tick) wa4e-compose--reply))
         request-id
         (text (buffer-substring-no-properties (point-min) (point-max)))
         (params `((jid . ,jid) (text . ,text))))
    (when image
      (setq params (list (cons 'jid jid) (cons 'image_png image) (cons 'caption text))))
    (when (and (not image) (string-blank-p text)) (user-error "The message is empty"))
    (when wa4e-compose--reply
      (push (cons 'reply_to (alist-get 'id wa4e-compose--reply)) params))
    (when (or (not prompt) (y-or-n-p prompt))
      ;; A confirmation prompt can run process filters and timers.
      (unless (and (eq buf (current-buffer))
                   (eq session wa4e-compose--session)
                   (eq session (wa4e-bridge-session))
                   (equal jid wa4e-compose-jid)
                   (eq buf (gethash jid wa4e-compose--buffers))
                   (or (not prompt)
                       (equal size (wa4e-compose--group-size jid wa4e-compose--recipient)))
                   (= (car request) (buffer-chars-modified-tick))
                   (eq image wa4e-compose-image)
                   (eq (cdr request) wa4e-compose--reply)
                   (not wa4e-compose--pending))
        (user-error "The draft, recipient or session changed. Review before sending"))
      (wa4e-bridge-require-write)
      (setq wa4e-compose--attempt (wa4e-outbox--checkpoint t)
            wa4e-compose--snapshot-image image
            wa4e-compose--pending request wa4e-compose--uncertain nil)
      (when wa4e-compose--attempt (push (cons 'attempt_id wa4e-compose--attempt) params))
      (wa4e-compose--update-header)
      (let* ((attempt wa4e-compose--attempt)
             (root wa4e-outbox--root)
             (finish (lambda (reason)
                       (unwind-protect
                           (wa4e-compose--sent buf request reason request-id)
                         (when (and attempt (equal root wa4e-outbox--root))
                           (wa4e-outbox-result
                            jid attempt
                            (cond ((not reason) "sent")
                                  ((wa4e-compose--not-submitted-p reason) "failed")
                                  (t "unknown"))))))))
        (condition-case err
            (setq request-id
                  (wa4e-bridge-call "message.send" (wa4e-compose--guard-group params size prompt)
                                    (lambda (_) (funcall finish nil)) finish))
          (error
           (funcall finish (error-message-string err))
           (signal (car err) (cdr err))))
        ;; Only leave a composer backed by a durable, exact snapshot.
        (when (and attempt request-id (buffer-live-p buf)
                   (buffer-local-value 'wa4e-compose--pending buf)
                   (get-buffer-window buf (selected-frame))
                   ;; Keep the original foreground until the macOS keyboard
                   ;; helper can safely restore English after acknowledgement.
                   (not (and wa4e-compose-restore-english (eq system-type 'darwin)
                             (string-match-p "[\u0590-\u05ff\ufb1d-\ufb4f]" text))))
          (wa4e--hide-draft buf)
          (message "WA · Sending · g o for Outbox"))))))


(defun wa4e-compose-emoji ()
  "Insert an emoji by name, or complete a typed :shortcode with Cape."
  (interactive "*")
  (call-interactively
   (if (and (commandp 'cape-emoji)
            (save-match-data
              (looking-back "\\(?:^\\|[ \t]\\):[[:alnum:]_+-]*" (line-beginning-position))))
       'cape-emoji
     #'emoji-search)))

(defvar-keymap wa4e-compose-mode-map
  "C-c C-c" #'wa4e-compose-send
  "C-c C-k" #'wa4e-compose-cancel
  "C-c C-d" #'wa4e-compose-discard
  "C-c C-q" #'wa4e-compose-unquote)

;; Update the existing map when reloading with an open draft.
;; The physical C key produces bet on a Hebrew keyboard.  macOS can
;; deliver either spelling of each Control event in the prefix sequence.
(dolist (key '("C-ב C-ב" "C-c C-ב" "C-ב C-c"))
  (keymap-set wa4e-compose-mode-map key #'wa4e-compose-send))
(keymap-set wa4e-compose-mode-map "C-c C-y" #'wa4e-compose-paste-image)
(keymap-set wa4e-compose-mode-map "C-c C-x" #'wa4e-compose-remove-image)
(keymap-set wa4e-compose-mode-map "s-v" #'wa4e-compose-paste)
(keymap-set wa4e-compose-mode-map "C-c e" #'wa4e-compose-emoji)
(keymap-set wa4e-compose-mode-map "M-s :" #'wa4e-compose-emoji)

(define-derived-mode wa4e-compose-mode text-mode "WA Compose"
  "Write a message, optionally with one attached clipboard image."
  (auto-save-mode -1)
  (setq-local bidi-paragraph-direction nil
              bidi-display-reordering t
              header-line-format '(" " wa4e-compose--header))
  (visual-line-mode 1)
  (add-hook 'kill-buffer-query-functions #'wa4e-compose--allow-kill nil t)
  (add-hook 'kill-buffer-hook #'wa4e-compose--forget nil t)
  (add-hook 'change-major-mode-hook #'wa4e-compose--forget nil t))

(defun wa4e-compose-buffer (chat &optional reply-message)
  "Return the draft buffer for CHAT, optionally quoting REPLY-MESSAGE.
Reopening a draft without a new target preserves its existing quote."
  (let* ((jid (alist-get 'jid chat))
         (name (wa4e-compose--label (alist-get 'name chat) 36))
         (session (wa4e-bridge-session))
         (buf (gethash jid wa4e-compose--buffers)))
    (unless session (user-error "Start WhatsApp first"))
    (unless (and (stringp jid) (not (string-blank-p jid))
                 (equal jid (wa4e-compose--label jid 256)))
      (user-error "Missing or invalid recipient"))
    (when (string-empty-p name) (setq name jid))
    (when (and reply-message
               (or (not (equal jid (alist-get 'chat_jid reply-message)))
                   (string-blank-p (or (alist-get 'id reply-message) ""))))
      (user-error "Pick a message in this chat to quote"))
    (unless (buffer-live-p buf)
      (setq buf (generate-new-buffer (format "*WA Draft · %s*" name)))
      (with-current-buffer buf
        (wa4e-compose-mode)
        (setq wa4e-compose-jid jid wa4e-compose--session session)
        (puthash jid buf wa4e-compose--buffers)
        (condition-case err
            (wa4e-outbox-attach t)
          (error
           (let ((wa4e-outbox--preserve t) (wa4e-compose--closing t)) (kill-buffer buf))
           (signal (car err) (cdr err))))))
    (with-current-buffer buf
      (unless (eq session wa4e-compose--session)
        (user-error "Close the draft from the previous WhatsApp session first"))
      (setq wa4e-compose--name name wa4e-compose--recipient chat)
      (when reply-message
        (setq wa4e-compose--reply reply-message)
        (wa4e-outbox-schedule))
      (wa4e-compose--update-header))
    buf))

(provide 'wa4e-compose)
;;; wa4e-compose.el ends here
