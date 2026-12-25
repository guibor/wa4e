;;; wa4e-snooze.el --- Local conversation snoozes -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: MIT

;;; Commentary:
;; Snoozing never changes WhatsApp state. Keep one timer for the nearest
;; wake-up and a small private JSON file beside the current profile's cache.

;;; Code:
(require 'cl-lib)
(require 'json)
(require 'wa4e-bridge)

(declare-function wa4e--at-header "wa4e-headers" ())
(declare-function wa4e--render-headers "wa4e-headers" (&optional reset))
(declare-function org-read-date "org" (&optional with-time to-time from-string
                                                prompt default-time default-input
                                                inactive))

(defcustom wa4e-default-snooze-minutes 180
  "Minutes to hide a conversation with `wa4e-snooze-quick'."
  :type 'natnum :group 'wa4e)

(defvar wa4e-snooze-version 0 "Revision of the current local snooze list.")
(defvar wa4e-snooze--profile nil "Profile file, the symbol demo, or nil when closed.")
(defvar wa4e-snooze--entries (make-hash-table :test #'equal))
(defvar wa4e-snooze--timer nil)

(defun wa4e-snooze-until (jid)
  "Return JID's wake time in Unix seconds, or nil if it is awake."
  (when (and jid (> (hash-table-count wa4e-snooze--entries) 0))
    (let ((until (gethash (secure-hash 'sha256 jid) wa4e-snooze--entries)))
      (and until (> until (float-time)) until))))

(defun wa4e-snoozed-p (jid)
  "Return non-nil if JID has a pending local wake-up."
  (and (wa4e-snooze-until jid) t))

(defun wa4e-snooze--read (file)
  "Read active snoozes from FILE, storing no names or raw chat identifiers."
  (when (and (file-regular-p file) (not (file-symlink-p file)))
    (with-temp-buffer
      (insert-file-contents-literally file)
      (let ((rows (json-parse-buffer)) (now (float-time)))
        (unless (vectorp rows) (error "Invalid snooze list"))
        (cl-loop for row across rows
                 when (and (vectorp row) (= 2 (length row))
                           (stringp (aref row 0))
                           (string-match-p "\\`[a-f0-9]\\{64\\}\\'" (aref row 0))
                           (integerp (aref row 1)) (> (aref row 1) now))
                 do (puthash (aref row 0) (aref row 1) wa4e-snooze--entries))))))

(defun wa4e-snooze--save (entries)
  "Atomically save ENTRIES to this profile's private file."
  (when (stringp wa4e-snooze--profile)
    (let* ((file wa4e-snooze--profile)
           (dir (file-name-directory file))
           (rows (cl-loop for key being the hash-keys of entries using (hash-values until)
                          collect (vector key until)))
           (temp (make-temp-file (expand-file-name ".snooze-" dir))))
      (unwind-protect
          (let ((coding-system-for-write 'utf-8-unix))
            (write-region (json-serialize (vconcat rows)) nil temp nil 'silent)
            (set-file-modes temp #o600)
            (rename-file temp file t))
        (when (file-exists-p temp) (delete-file temp))))))

(defun wa4e-snooze--schedule ()
  "Arm only the earliest wake-up for the current profile."
  (when wa4e-snooze--timer (cancel-timer wa4e-snooze--timer))
  (let ((next (cl-loop for until being the hash-values of wa4e-snooze--entries
                       minimize until)))
    (setq wa4e-snooze--timer
          (and next (run-at-time (seconds-to-time next) nil
                                 #'wa4e-snooze--wake wa4e-snooze-version)))))

(defun wa4e-snooze--wake (version)
  "Expire due conversations if VERSION still refers to this schedule."
  (when (= version wa4e-snooze-version)
    (let ((now (float-time)) changed)
      (maphash (lambda (key until)
                 (when (<= until now)
                   (remhash key wa4e-snooze--entries)
                   (setq changed t)))
               wa4e-snooze--entries)
      ;; The absolute deadlines also expire on disk without any timer writes.
      (when changed (cl-incf wa4e-snooze-version))
      (wa4e-snooze--schedule)
      (when changed (wa4e--render-headers)))))

(defun wa4e-snooze-stop ()
  "Detach the previous profile and cancel its timer."
  (when wa4e-snooze--timer (cancel-timer wa4e-snooze--timer))
  (setq wa4e-snooze--timer nil wa4e-snooze--profile nil
        wa4e-snooze--entries (make-hash-table :test #'equal))
  (cl-incf wa4e-snooze-version))

(defun wa4e-snooze-start ()
  "Load snoozes once per active profile. Keep the demo entirely in memory."
  (when (wa4e-bridge-live-p)
    (let ((profile (if wa4e-bridge-fixture 'demo
                     (expand-file-name "snoozes.json"
                                       (or (wa4e-bridge-wacli-p) wa4e-store-directory)))))
      (unless (equal profile wa4e-snooze--profile)
        (wa4e-snooze-stop)
        (setq wa4e-snooze--profile profile)
        (when (stringp profile)
          (condition-case nil
              (wa4e-snooze--read profile)
            (error (message "WA · Could not read local snoozes"))))
        (wa4e-snooze--schedule)))))

(defun wa4e-snooze--set (jid until)
  "Snooze JID or a list of JIDs until UNTIL, or clear them if nil."
  (when (and until (<= until (float-time))) (user-error "Choose a future time"))
  (let ((entries (copy-hash-table wa4e-snooze--entries)))
    (dolist (id (if (listp jid) jid (list jid)))
      (let ((key (secure-hash 'sha256 id)))
        (if until (puthash key (ceiling until) entries) (remhash key entries))))
    (wa4e-snooze--save entries)
    (setq wa4e-snooze--entries entries)
    (cl-incf wa4e-snooze-version)
    (wa4e-snooze--schedule)
    (wa4e--render-headers)
    (if until
        (message "WA · Snoozed until %s" (format-time-string "%a %d %b %H:%M" until))
      (message "WA · Snooze cleared"))))

(defun wa4e-snooze--choice (key now)
  "Return the wake time selected by KEY relative to NOW, or nil to unsnooze."
  (pcase-let ((`(,_ ,_ ,_ ,day ,month ,year . ,_) (decode-time now)))
    (pcase key
      (?m (+ now 600))
      (?1 (+ now 3600))
      (?3 (+ now 10800))
      (?e (let ((end (float-time (encode-time 0 0 18 day month year))))
            (if (< now end) end (wa4e-snooze--choice ?t now))))
      ((or ?t ?w)
       ;; Use local calendar days, including across daylight saving changes.
       (float-time (encode-time 0 0 7 (+ day (if (eq key ?w) 7 1)) month year)))
      (?d (require 'org)
          (float-time (org-read-date t t nil "Snooze until ")))
      (?u nil)
      (_ (user-error "Unknown snooze choice")))))

(defun wa4e-snooze-quick ()
  "Snooze the selected conversation for `wa4e-default-snooze-minutes'."
  (interactive)
  (wa4e-snooze--set (alist-get 'jid (wa4e--at-header))
                    (+ (float-time) (* 60 (max 1 wa4e-default-snooze-minutes)))))

(defun wa4e-snooze (&optional targets)
  "Choose a local wake time, or press u to unsnooze the selected chat."
  (interactive)
  (let* ((jid (or targets (alist-get 'jid (wa4e--at-header))))
         (profile wa4e-snooze--profile)
         (key (read-char-choice
               (concat "Snooze  [m] 10m  [1] 1h  [3] 3h  [e] workday  "
                       "[t] tomorrow  [w] week  [d] date  [u] unsnooze  ")
               '(?m ?1 ?3 ?e ?t ?w ?d ?u)))
         (until (wa4e-snooze--choice key (float-time))))
    (unless (equal profile wa4e-snooze--profile)
      (user-error "The active profile changed"))
    (wa4e-snooze--set jid until)))

(provide 'wa4e-snooze)
;;; wa4e-snooze.el ends here
