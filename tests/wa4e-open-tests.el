;;; wa4e-open-tests.el --- External WhatsApp commands -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: MIT

(require 'ert)
(require 'wa4e)
(require 'wa4e-open)

(ert-deftest wa4e-open-honors-current-pane-and-never-includes-text ()
  (let* ((wa4e-bridge-fixture nil)
         (wa4e-browser-command nil)
         (wa4e-app-command '("open" "-a" "WhatsApp"))
         (wa4e--active-jid "447700900101@s.whatsapp.net")
         (wa4e--chat `((jid . ,wa4e--active-jid) (last_text . "secret")))
         web app)
    (cl-letf (((symbol-function 'browse-url) (lambda (url) (setq web url)))
              ((symbol-function 'make-process)
               (lambda (&rest options) (setq app (plist-get options :command)))))
      (with-temp-buffer
        (wa4e-headers-mode)
        (let ((inhibit-read-only t))
          (insert (propertize "Row" 'wa4e-chat
                              '((jid . "447700900102@s.whatsapp.net")
                                (name . "Name&text=untrusted")))))
        (wa4e-open-in-browser)
        (should (equal web "https://web.whatsapp.com/send?phone=447700900102"))
        (wa4e-open-in-app)
        (should (equal app '("open" "-a" "WhatsApp" "whatsapp://send?phone=447700900102"))))
      (with-temp-buffer
        (wa4e-view-mode)
        (wa4e-open-in-app)
        (should (equal app '("open" "-a" "WhatsApp" "whatsapp://send?phone=447700900101")))
        (wa4e-open-in-browser)
        (should (equal web "https://web.whatsapp.com/send?phone=447700900101"))))))

(ert-deftest wa4e-open-opaque-ids-open-only-the-client ()
  (with-temp-buffer
    (wa4e-view-mode)
    (let ((wa4e-bridge-fixture nil) (wa4e-app-command nil)
          (wa4e-browser-command nil) urls hint)
      (cl-letf (((symbol-function 'browse-url) (lambda (url) (push url urls)))
                ((symbol-function 'message)
                 (lambda (fmt &rest args) (setq hint (apply #'format fmt args)))))
        (dolist (jid '("447700900101@g.us" "447700900101@lid" "447700900101@newsletter"
                       "447700900101@broadcast" "447700900101&text=foo@s.whatsapp.net"
                       "447700900101@s.whatsapp.net\n" "0447700900101@s.whatsapp.net"
                       "1234567890123456@s.whatsapp.net"))
          (let ((wa4e--active-jid jid)
                (wa4e--chat `((jid . ,jid) (name . "Chess\nClub"))))
            (setq urls nil)
            (wa4e-open-in-app)
            (wa4e-open-in-browser)
            (should (equal urls '("https://web.whatsapp.com/" "whatsapp://")))
            (should (string-match-p "Chess Club" hint)))))))
  (should-not (wa4e-open--phone '((is_group . t) (jid . "447700900101@s.whatsapp.net"))))
  (should-not (wa4e-open--phone '((is_community . t) (jid . "447700900101@s.whatsapp.net")))))

(ert-deftest wa4e-open-rejects-empty-rows-stale-readers-and-demo ()
  (cl-letf (((symbol-function 'wa4e-open--launch) (lambda (&rest _) (ert-fail "Launched"))))
    (with-temp-buffer
      (let ((wa4e-bridge-fixture nil)
            (wa4e--chat '((jid . "447700900102@s.whatsapp.net")))
            (wa4e--active-jid "447700900101@s.whatsapp.net"))
        (wa4e-headers-mode)
        (should-error (wa4e-open-in-app) :type 'user-error)
        (wa4e-view-mode)
        (should-error (wa4e-open-in-browser) :type 'user-error)
        (setq wa4e--active-jid (alist-get 'jid wa4e--chat)
              wa4e-bridge-fixture "demo")
        (should-error (wa4e-open-in-app) :type 'user-error)))))

;;; wa4e-open-tests.el ends here
