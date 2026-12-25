;;; wa4e-attention.el --- Optional local inbox grouping -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: MIT

;;; Commentary:
;; The ordinary inbox does not depend on automatic classification.  Store
;; explicit flags and follow-ups separately from WhatsApp state.  Keep only
;; hashed IDs, a flag, the original timestamp and the local deadline on disk.

;;; Code:
(require 'cl-lib)
(require 'json)
(require 'wa4e-bridge)

(defvar wa4e--chats)
(declare-function wa4e--at-header "wa4e-headers" ())
(declare-function wa4e--kind "wa4e-headers" (chat))
(declare-function wa4e--render-headers "wa4e-headers" (&optional reset))
(declare-function wa4e-reader-message "wa4e-reader" ())
(declare-function org-read-date "org" (&optional with-time to-time from-string
                                                prompt default-time default-input
                                                inactive))

(defcustom wa4e-attention-days 7
  "Look back this many days for incoming messages needing a reply.
The local cache inspects at most 64 recent messages per conversation."
  :type 'natnum :group 'wa4e)

(defvar wa4e-attention-enabled nil "Non-nil while the alternate inbox is active.")
(defvar wa4e-attention-version 0 "Invalidate grouping and displayed deadlines.")
(defvar wa4e-attention--profile nil)
(defvar wa4e-attention--entries (make-hash-table :test #'equal)
  "Hashed JID to [flag digest sent deadline].  Empty digest means no follow-up.")
(defvar wa4e-attention--needs (make-hash-table :test #'equal)
  "Map chat IDs to expiry times for recent unanswered incoming messages.")
(defvar wa4e-attention--ticket 0)
(defvar wa4e-attention--timer nil)
(defvar wa4e-attention--error nil)

(defun wa4e-attention--entry (jid)
  (when (> (hash-table-count wa4e-attention--entries) 0)
    (gethash (secure-hash 'sha256 jid) wa4e-attention--entries)))

(defun wa4e-attention-deadline (jid)
  "Return JID's local follow-up time, or nil."
  (when-let* ((entry (wa4e-attention--entry jid)))
    (and (> (aref entry 3) 0) (aref entry 3))))

(defun wa4e-attention--load (file)
  (when (file-exists-p file)
    (unless (and (file-regular-p file) (not (file-symlink-p file)))
      (error "Invalid attention file"))
    (with-temp-buffer
      (insert-file-contents-literally file)
      (let ((rows (json-parse-buffer)) (hash "\\`[a-f0-9]\\{64\\}\\'"))
        (unless (vectorp rows) (error "Invalid attention data"))
        (cl-loop for row across rows do
                 (pcase row
                   (`[,key ,flag ,digest ,sent ,due]
                    (unless (and (stringp key) (string-match-p hash key)
                                 (memq flag '(0 1)) (natnump sent) (natnump due)
                                 (stringp digest)
                                 (or (and (string-empty-p digest) (= sent due 0))
                                     (and (string-match-p hash digest) (> due 0))))
                      (error "Invalid attention entry"))
                    (puthash key (vector flag digest sent due) wa4e-attention--entries))
                   (_ (error "Invalid attention row"))))))))

(defun wa4e-attention--save (entries)
  "Persist ENTRIES before replacing the in-memory state."
  (unless wa4e-attention--profile (user-error "Local attention storage unavailable"))
  (when (stringp wa4e-attention--profile)
    (let* ((file wa4e-attention--profile)
           (rows (cl-loop for key being the hash-keys of entries using (hash-values value)
                          collect (vconcat (vector key) value)))
           (temp (make-temp-file (expand-file-name ".attention-" (file-name-directory file)))))
      (unwind-protect
          (let ((coding-system-for-write 'utf-8-unix))
            (write-region (json-serialize (vconcat rows)) nil temp nil 'silent)
            (set-file-modes temp #o600)
            (rename-file temp file t))
        (when (file-exists-p temp) (delete-file temp)))))
  (setq wa4e-attention--entries entries))

(defun wa4e-attention--put (entries jid flag &optional digest sent due)
  (let ((key (secure-hash 'sha256 jid)))
    (if (and (zerop flag) (not due))
        (remhash key entries)
      (puthash key (vector flag (or digest "") (or sent 0) (or due 0)) entries))))

(defun wa4e-attention--schedule ()
  "Keep just one timer for the next deadline or reply expiry."
  (when wa4e-attention--timer (cancel-timer wa4e-attention--timer))
  (let ((now (float-time)) next)
    (cl-flet ((consider (ts)
                (when (and (> ts now) (or (not next) (< ts next))) (setq next ts))))
      (maphash (lambda (_ entry) (consider (aref entry 3))) wa4e-attention--entries)
      (when wa4e-attention-enabled
        (maphash (lambda (_ expiry) (consider expiry)) wa4e-attention--needs)))
    (setq wa4e-attention--timer
          (and next (run-at-time (seconds-to-time next) nil #'wa4e-attention--redraw)))))

(defun wa4e-attention--redraw ()
  (cl-incf wa4e-attention-version)
  (wa4e-attention--schedule)
  (when wa4e-attention-enabled (wa4e--render-headers)))

(defun wa4e-attention-stop ()
  "Detach private state and invalidate pending replies."
  (cl-incf wa4e-attention--ticket)
  (when wa4e-attention--timer (cancel-timer wa4e-attention--timer))
  (setq wa4e-attention--profile nil wa4e-attention--timer nil
        wa4e-attention-enabled nil wa4e-attention--error nil
        wa4e-attention--entries (make-hash-table :test #'equal)
        wa4e-attention--needs (make-hash-table :test #'equal)))

(defun wa4e-attention-start ()
  "Load local flags for the current profile.  Keep fixtures in memory."
  (when (wa4e-bridge-live-p)
    (let ((profile (if wa4e-bridge-fixture 'demo
                     (expand-file-name "attention.json"
                                       (or (wa4e-bridge-wacli-p) wa4e-store-directory)))))
      (unless (equal profile wa4e-attention--profile)
        (wa4e-attention-stop)
        (condition-case nil
            (progn
              (when (stringp profile) (wa4e-attention--load profile))
              (setq wa4e-attention--profile profile)
              (wa4e-attention--schedule))
          (error (wa4e-attention-stop)
                 (message "WA · Could not load local attention file")))))))

(defun wa4e-attention--accept (rows span)
  "Apply ROWS of local reply evidence, expiring after SPAN seconds."
  (let ((needs (make-hash-table :test #'equal)) updated)
    (dolist (row rows)
      (let* ((jid (alist-get 'jid row))
             (answer (alist-get 'answered row))
             (entry (and answer (wa4e-attention--entry jid))))
        (when-let* ((ts (alist-get 'needs row))) (puthash jid (+ ts span) needs))
        (when (and entry (equal answer (aref entry 1)))
          (unless updated (setq updated (copy-hash-table wa4e-attention--entries)))
          (wa4e-attention--put updated jid (aref entry 0)))))
    (when updated (wa4e-attention--save updated))
    (setq wa4e-attention--needs needs wa4e-attention--error nil)
    (wa4e-attention--redraw)))

(defun wa4e-attention-refresh ()
  "Read compact evidence only for recent or watched conversations."
  (let ((ticket (cl-incf wa4e-attention--ticket)))
    (when (and (wa4e-bridge-wacli-p)
               (or wa4e-attention-enabled
                   (cl-loop for entry being the hash-values of wa4e-attention--entries
                            thereis (> (aref entry 3) 0))))
      (let* ((span (* 86400 wa4e-attention-days))
             (since (- (floor (float-time)) span))
             (session (wa4e-bridge-session))
             chats)
        (dolist (chat wa4e--chats)
          (let* ((jid (alist-get 'jid chat))
                 (entry (wa4e-attention--entry jid))
                 (wait (and entry (> (aref entry 3) 0))))
            (when (or wait (and wa4e-attention-enabled
                                (>= (or (alist-get 'last_ts chat) 0) since)
                                (member (wa4e--kind chat) '("Direct" "Group"))))
              (push (vector jid (if (alist-get 'is_group chat) t :false)
                            (if wait (aref entry 1) "") (if wait (aref entry 2) 0)) chats))))
        (if (null chats) (wa4e-attention--accept nil span)
          (wa4e-bridge-call
           "attention.list" `((since . ,since) (chats . ,(vconcat chats)))
           (lambda (rows)
             (when (and (= ticket wa4e-attention--ticket) (eq session (wa4e-bridge-session)))
               (wa4e-attention--accept rows span)))
           (lambda (_)
             (when (= ticket wa4e-attention--ticket)
               (setq wa4e-attention--error t)
               (wa4e-attention--redraw)
               (message "WA · Attention data unavailable. Reconnect to refresh")))))))))

(defun wa4e-toggle-attention ()
  "Group the current filtered inbox by attention, or restore its usual order."
  (interactive)
  (setq wa4e-attention-enabled (not wa4e-attention-enabled))
  (wa4e-attention-refresh)
  (wa4e-attention--schedule)
  (wa4e--render-headers)
  (when (and wa4e-attention-enabled (not (wa4e-bridge-wacli-p)))
    (message "WA · Manual flags only. Reply detection requires the wacli cache")))

(defun wa4e-attention-flag ()
  "Toggle the selected conversation's local Today flag."
  (interactive)
  (let* ((jid (alist-get 'jid (wa4e--at-header)))
         (entries (copy-hash-table wa4e-attention--entries))
         (entry (or (wa4e-attention--entry jid) [0 "" 0 0]))
         (flag (- 1 (aref entry 0))))
    (wa4e-attention--put entries jid flag (aref entry 1) (aref entry 2)
                         (wa4e-attention-deadline jid))
    (wa4e-attention--save entries)
    (wa4e-attention--redraw)
    (message "WA · %s" (if (= flag 1) "Flagged for Today" "Today flag cleared"))))

(defun wa4e-attention--date (key now)
  "Return the next local follow-up time for KEY relative to NOW."
  (pcase-let ((`(,_ ,_ ,_ ,day ,month ,year ,weekday . ,_) (decode-time now)))
    (pcase key
      ((or ?t ?f)
       (let ((days (if (eq key ?t) 1 (1+ (mod (- 4 weekday) 7)))))
         (floor (float-time (encode-time 0 0 9 (+ day days) month year)))))
      (?d (require 'org)
          (floor (float-time (org-read-date t t nil "Follow up at "))))
      (?u nil))))

(defun wa4e-waiting-for ()
  "Watch a sent message for a reply.  Use u to remove an existing watch."
  (interactive)
  (unless (wa4e-bridge-wacli-p) (user-error "Waiting For requires the wacli cache"))
  (let* ((profile wa4e-attention--profile)
         (reader (derived-mode-p 'wa4e-view-mode))
         (msg (and reader (wa4e-reader-message)))
         (jid (if reader (alist-get 'chat_jid msg) (alist-get 'jid (wa4e--at-header))))
         (existing (and jid (wa4e-attention-deadline jid)))
         (entry (and jid (wa4e-attention--entry jid)))
         (outgoing (and msg (alist-get 'from_me msg) (not (alist-get 'is_reaction msg))
                        (alist-get 'id msg) (alist-get 'ts msg))))
    (unless (or existing outgoing) (user-error "Choose a sent question in the reader first"))
    (let* ((key (read-char-choice
                 (concat (if existing "Change follow-up" "Follow up")
                         "  [t] tomorrow  [f] Friday  [d] date  " (when existing "[u] clear  "))
                 (if existing '(?t ?f ?d ?u) '(?t ?f ?d))))
           (due (wa4e-attention--date key (float-time)))
           (entries (copy-hash-table wa4e-attention--entries)))
      (unless (and (equal profile wa4e-attention--profile)
                   (equal entry (wa4e-attention--entry jid)))
        (user-error "The conversation or follow-up changed"))
      (when (and due (<= due (float-time))) (user-error "Choose a future time"))
      (wa4e-attention--put entries jid (if entry (aref entry 0) 0)
                           (when due (if outgoing (secure-hash 'sha256 (alist-get 'id msg))
                                       (aref entry 1)))
                           (when due (or outgoing (aref entry 2))) due)
      (wa4e-attention--save entries)
      (wa4e-attention--redraw)
      (wa4e-attention-refresh)
      (if due (message "WA · Follow up %s" (format-time-string "%a %d %b %R" due))
        (message "WA · Follow-up cleared")))))

(defun wa4e-attention-groups (chats)
  "Partition CHATS once, retaining the original order within each section."
  (let ((now (float-time)) needs waiting today rest)
    (dolist (chat chats)
      (let* ((jid (alist-get 'jid chat)) (entry (wa4e-attention--entry jid))
             (due (and entry (aref entry 3))))
        (cond ((and entry (or (= (aref entry 0) 1) (and (> due 0) (<= due now))))
               (push chat today))
              ((> (gethash jid wa4e-attention--needs 0) now) (push chat needs))
              ((and due (> due now)) (push chat waiting))
              (t (push chat rest)))))
    (list (cons "Needs a reply" (nreverse needs))
          (cons "Waiting For" (nreverse waiting))
          (cons "Today" (nreverse today))
          (cons "Caught up" (nreverse rest)))))

(provide 'wa4e-attention)
;;; wa4e-attention.el ends here
