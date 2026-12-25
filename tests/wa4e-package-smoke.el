;;; wa4e-package-smoke.el --- Fresh install test -*- lexical-binding: t; no-byte-compile: t; -*-
;; SPDX-License-Identifier: MIT

;; Run via tests/package_smoke.py with an isolated HOME and a synthetic store.
(require 'ert)

(defmacro wa4e-package--await (condition)
  "Pump the installed helper and timers until CONDITION holds."
  `(let ((until (+ (float-time) 10)))
     (while (and (not ,condition) (< (float-time) until))
       (accept-process-output nil 0.025))
     (should ,condition)))

(ert-deftest wa4e-package-local-inbox ()
  (should (getenv "WA4E_TAR"))
  (should (package-installed-p 'wa4e))
  (should (file-in-directory-p (locate-library "wa4e") package-user-dir))
  (should (autoloadp (symbol-function 'wa4e)))
  (should (commandp 'wa4e))
  (unwind-protect
      (progn
        (call-interactively #'wa4e)
        (should (eq wa4e-backend 'wacli))
        (should (eq wa4e-ssh-host 'local))
        (should (wa4e-bridge-wacli-p))
        (let ((argv (process-command (wa4e-bridge-session))))
          (should (member "--local" argv))
          (should (equal (cadr (member "--store" argv)) (getenv "WACLI_STORE_DIR")))
          (should (equal (cadr (member "--wacli" argv)) (executable-find "wacli"))))
        (should (derived-mode-p 'wa4e-headers-mode))
        (wa4e-package--await (and wa4e--connected (= 2 (length wa4e--chats))))
        (should-not wa4e--can-write)
        (should (string-match-p "Alice" (buffer-string)))
        (wa4e-search "Alice")
        (call-interactively #'wa4e-open)
        (should (derived-mode-p 'wa4e-view-mode))
        (wa4e-package--await (= 2 (length wa4e--messages)))
        (should (string-match-p "same second" (buffer-string)))
        (should (string-match-p "שלום" (buffer-string)))
        ;; Keep the standalone source and demo fixture in the installation.
        (dolist (file '("Makefile" "bridge/go.mod" "bridge/go.sum" "bridge/main.go"
                        "test/fixtures/synthetic.json"))
          (should (file-readable-p (expand-file-name file wa4e-bridge--root)))))
    (when (featurep 'wa4e) (wa4e-stop)))
  (should-not (wa4e-bridge-live-p)))

;;; wa4e-package-smoke.el ends here
