;;; wa4e-open.el --- Open a conversation outside Emacs -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: MIT

;;; Code:
(require 'browse-url)
(require 'wa4e-headers)

(defvar wa4e--chat)

(defcustom wa4e-browser-command nil
  "Program and arguments to open WhatsApp Web, or nil for `browse-url'.
The URL is appended as a single argument."
  :type '(choice (const :tag "Use browse-url" nil) (repeat string))
  :group 'wa4e)

(defcustom wa4e-app-command
  (pcase system-type
    ('darwin '("open"))
    ('gnu/linux '("xdg-open")))
  "Program and arguments to open the WhatsApp app, or nil for `browse-url'.
The whatsapp:// URL is appended as a single argument."
  :type '(choice (const :tag "Use browse-url" nil) (repeat string))
  :group 'wa4e)

(defun wa4e-open--chat ()
  "Return the selected row or the active reader's own conversation."
  (when wa4e-bridge-fixture
    (user-error "Demo chats cannot be opened in WhatsApp"))
  (cond ((derived-mode-p 'wa4e-headers-mode) (wa4e--at-header))
        ((and (derived-mode-p 'wa4e-view-mode) wa4e--active-jid
              (equal wa4e--active-jid (alist-get 'jid wa4e--chat)))
         wa4e--chat)
        (t (user-error "Select a WhatsApp conversation first"))))

(defun wa4e-open--phone (chat)
  "Return international digits only for a phone-addressed direct CHAT.
Never infer a phone number from a name, a sender or a numeric group or LID."
  (let ((jid (alist-get 'jid chat)) (case-fold-search nil))
    (when (and (stringp jid) (equal (wa4e--kind chat) "Direct")
               (string-match "\\`\\([1-9][0-9]\\{6,14\\}\\)@s\\.whatsapp\\.net\\'" jid))
      (match-string-no-properties 1 jid))))

(defun wa4e-open--launch (command url)
  "Start COMMAND with URL as a literal argument, or use `browse-url'."
  (if (null command)
      (browse-url url)
    (unless (and (consp command) (seq-every-p #'stringp command)
                 (not (string-empty-p (car command))))
      (user-error "Invalid WhatsApp launcher command"))
    (make-process
     :name "wa4e-open" :buffer nil :noquery t :connection-type 'pipe
     :command (append command (list url))
     :sentinel (lambda (process _event)
                 (when (and (memq (process-status process) '(exit signal))
                            (not (zerop (process-exit-status process))))
                   (message "Could not open WhatsApp with %s" (car command)))))))

(defun wa4e-open--external (app)
  "Open the selected chat in WhatsApp Web, or the native client when APP."
  (let* ((chat (wa4e-open--chat))
         (phone (wa4e-open--phone chat))
         (base (if app "whatsapp://" "https://web.whatsapp.com/")))
    (wa4e-open--launch (if app wa4e-app-command wa4e-browser-command)
                       (if phone (concat base "send?phone=" phone) base))
    (unless phone
      (let ((name (wa4e--plain (alist-get 'name chat))) (message-log-max nil))
        (if (or (string-empty-p name) (equal name (alist-get 'jid chat)))
            (message "No direct link available. Search for this chat in WhatsApp")
          (message "In WhatsApp, search for %s" (wa4e-bidi-label name)))))))

;;;###autoload
(defun wa4e-open-in-browser ()
  "Open the selected chat in WhatsApp Web, or open Web and suggest a search."
  (interactive)
  (wa4e-open--external nil))

;;;###autoload
(defun wa4e-open-in-app ()
  "Open the selected chat in WhatsApp, or open the app and suggest a search."
  (interactive)
  (wa4e-open--external t))

(provide 'wa4e-open)
;;; wa4e-open.el ends here
