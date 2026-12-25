;;; wa4e-bridge-tests.el --- RPC and lifecycle checks -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Code:

(require 'ert)
(require 'wa4e-bridge)

(defmacro wa4e-bridge-test--with-child (script &rest body)
  "Start a local shell stub running SCRIPT for BODY, with no account."
  (declare (indent 1))
  `(let ((wa4e-bridge--process nil)
         (wa4e-bridge-fixture nil)
         (wa4e-bridge--next-id 0)
         (wa4e-bridge-event-functions nil)
         (wa4e-store-directory nil)
         (wa4e-bridge-program
          (make-temp-file "wa4e stub " nil ".sh" (concat "#!/bin/sh\n" ,script "\n"))))
     (unwind-protect
         (progn
           (set-file-modes wa4e-bridge-program #o700)
           (wa4e-bridge-start wa4e-bridge-program)
           ,@body)
       (wa4e-bridge-stop)
       (delete-file wa4e-bridge-program))))

(defmacro wa4e-bridge-test--await (condition)
  "Wait up to two seconds for CONDITION."
  `(let ((end (+ (float-time) 2)))
     (while (and (not ,condition) (< (float-time) end))
       (accept-process-output nil 0.02))
     (should ,condition)))

(ert-deftest wa4e-bridge-local-store-scopes-cache-and-ignores-ssh ()
  (let* ((process-environment (copy-sequence process-environment))
         (wa4e-wacli-store-directory nil)
         (wa4e-wacli-program (executable-find "sh"))
         (wa4e-ssh-host 'local)
         (wa4e-ssh-host-key "pin")
         (wa4e-ssh-identities-only t)
         (wa4e-ssh-identity-file "/ssh:example:/other")
         (wa4e-wacli-read-only t))
    (setenv "WACLI_STORE_DIR" "/tmp/test account")
    (let* ((path (wa4e-bridge--cache-path))
           (args (wa4e-bridge--cache-args path)))
      (should (member "--local" args))
      (should (equal (cadr (member "--store" args)) "/tmp/test account"))
      (should (equal (cadr (member "--wacli" args)) wa4e-wacli-program))
      (dolist (arg '("--host" "--host-key" "--identity" "--identities-only"
                     "--fallback-hostname" "--allow-writes"))
        (should-not (member arg args)))
      (let ((wa4e-wacli-store-directory "/tmp/test account/"))
        (should (equal path (wa4e-bridge--cache-path))))
      (let ((wa4e-wacli-store-directory "/tmp/other"))
        (should-not (equal path (wa4e-bridge--cache-path)))
        (should (equal (wa4e-bridge--wacli-store) "/tmp/other")))
      (let ((wa4e-wacli-store-directory "relative"))
        (should-error (wa4e-bridge--cache-path) :type 'user-error))
      (let ((wa4e-wacli-program "/no/such/executable"))
        (should-error (wa4e-bridge--cache-args path) :type 'user-error)))))

(ert-deftest wa4e-bridge-local-store-platform-defaults ()
  (let ((process-environment (copy-sequence process-environment))
        (wa4e-wacli-store-directory nil)
        (legacy (expand-file-name "~/.wacli"))
        (state (expand-file-name "~/.local/state/wacli")))
    (setenv "WACLI_STORE_DIR" nil)
    (setenv "XDG_STATE_HOME" "/tmp/state")
    (let ((system-type 'darwin))
      (should (equal legacy (wa4e-bridge--wacli-store))))
    (let ((system-type 'gnu/linux))
      (should (equal "/tmp/state/wacli" (wa4e-bridge--wacli-store)))
      (setenv "XDG_STATE_HOME" nil)
      (dolist (files (list nil (list legacy) (list legacy state)))
        (cl-letf (((symbol-function 'file-exists-p) (lambda (f) (member f files))))
          (should (equal (if (= 1 (length files)) legacy state)
                         (wa4e-bridge--wacli-store))))))))

(ert-deftest wa4e-bridge-test-dns-fallback-retains-cache-and-requires-matching-profile ()
  (let* ((wa4e-ssh-fallback '("user@main.example" "pinned" "backup.example"))
         (wa4e-ssh-host "user@main.example")
         (wa4e-ssh-host-key "pinned")
         (wa4e-ssh-dns-fallback t)
         (cache (wa4e-bridge--cache-path)))
    (should (equal (cadr (member "--fallback-hostname" (wa4e-bridge--cache-args cache)))
                   "backup.example"))
    (let ((wa4e-ssh-dns-fallback nil))
      (should (equal cache (wa4e-bridge--cache-path)))
      (should-not (member "--fallback-hostname" (wa4e-bridge--cache-args cache))))
    (let ((wa4e-ssh-host "other.example"))
      (should-not (member "--fallback-hostname" (wa4e-bridge--cache-args cache))))
    (let ((wa4e-ssh-host-key "different"))
      (should-not (member "--fallback-hostname" (wa4e-bridge--cache-args cache))))))

(ert-deftest wa4e-bridge-test-stdio-utf8-and-fixture-isolation ()
  (wa4e-bridge-test--with-child
      "IFS= read -r line
       echo '{\"id\":1,\"error\":\"noise\"}' >&2
       printf '{\"id\":1,\"result\":%s}\\n' \"$line\"
       exec cat >/dev/null"
    (let ((proc (wa4e-bridge-session))
          result)
      (should (eq proc (wa4e-bridge-start)))
      (should (equal (cdr (process-command proc))
                     (list "-fixture" wa4e-bridge-program)))
      (should-error (wa4e-bridge-start "/another/fixture") :type 'user-error)
      (should (= 1 (wa4e-bridge-call "echo" '((text . "שלום 🐈\nline two")
                                             (available . :false))
                                    (lambda (data) (setq result data)))))
      (wa4e-bridge-test--await result)
      (should (equal result '((id . 1) (method . "echo")
                              (params (text . "שלום 🐈\nline two") (available))))))
    (wa4e-bridge-stop)
    (should-not wa4e-bridge-fixture)
    (let (reason)
      (should-not (wa4e-bridge-call "status" nil nil (lambda (e) (setq reason e))))
      (should (stringp reason))
      (should-not (wa4e-bridge-live-p)))))

(ert-deftest wa4e-bridge-test-fragments-events-and-interleaved-replies ()
  (wa4e-bridge-test--with-child "exec cat >/dev/null"
    (let* ((proc (wa4e-bridge-session))
           received
           (wa4e-bridge-event-functions
            (list (lambda (name data)
                    (push (list name data) received)
                    ;; Reentrant filters must not overtake earlier frames.
                    (wa4e-bridge--filter proc "{\"id\":1,\"error\":\"oops\"}\n")))))
      (wa4e-bridge-call "one" nil #'ignore (lambda (e) (push e received)))
      (wa4e-bridge-call "two" nil (lambda (r) (push r received)))
      (wa4e-bridge-call "three" nil (lambda (r) (push r received)))
      (wa4e-bridge--filter proc "{\"event\":\"ready\",\"data\":{\"connected\":fa")
      (should-not received)
      (wa4e-bridge--filter proc "lse}}\n{\"id\":2,\"result\":[true,false,null]}\n")
      (wa4e-bridge--filter proc "{\"id\":1,\"error\":\"duplicate\"}\n{\"id\":3}\n")
      (should (equal (nreverse received)
                     '(("ready" ((connected))) (t nil nil) "oops" nil)))
      (should (zerop (hash-table-count (process-get proc 'pending)))))))

(ert-deftest wa4e-bridge-test-no-whole-line-copy-and-releases-input-spikes ()
  (wa4e-bridge-test--with-child "exec cat >/dev/null"
    (let* ((proc (wa4e-bridge-session))
           (old (process-buffer proc))
           (wa4e-bridge--input-retain-bytes 8192)
           (data (make-string 16000 ?א))
           (frame (concat "{\"id\":1,\"result\":\"" data "\"}\n"))
           (seen nil))
      (wa4e-bridge-call "first" nil (lambda (r) (push r seen)))
      (wa4e-bridge-call "second" nil (lambda (r) (push r seen)))
      (cl-letf (((symbol-function 'delete-and-extract-region)
                 (lambda (&rest _) (ert-fail "Unexpected full frame copy"))))
        (wa4e-bridge--filter proc (substring frame 0 8000))
        (wa4e-bridge--filter proc (concat (substring frame 8000) "{\"id\":2,"))
        (should (eq old (process-buffer proc)))
        (should (equal seen (list data)))
        (wa4e-bridge--filter proc "\"result\":2}\n"))
      (should (equal seen (list 2 data)))
      (should-not (buffer-live-p old))
      (should (zerop (buffer-size (process-buffer proc))))
      (wa4e-bridge-call "third" nil (lambda (r) (push r seen)))
      (wa4e-bridge--filter proc "{\"id\":3,\"result\":3}\n")
      (should (equal (car seen) 3)))))

(ert-deftest wa4e-bridge-test-bad-frame-does-not-consume-following-json ()
  (wa4e-bridge-test--with-child "exec cat >/dev/null"
    (let ((proc (wa4e-bridge-session)) received)
      (wa4e-bridge-call "valid" nil (lambda (r) (setq received r)))
      (wa4e-bridge--filter proc (concat "{\"id\":1,\"result\":1} extra\n{\"id\":\n"
                                       "{\"id\":1,\"result\":2}\r\n"))
      (should (equal received 2)))))

(ert-deftest wa4e-bridge-test-byte-limit-is-per-line-and-includes-fragments ()
  (dolist (suffix '("" "\n"))
    (wa4e-bridge-test--with-child "exec cat >/dev/null"
      (let* ((proc (wa4e-bridge-session))
             (input (process-buffer proc))
             (stderr (process-get proc 'wa4e-stderr))
             (wa4e-bridge-max-reply-bytes 32)
             failures events
             (wa4e-bridge-event-functions
              (list (lambda (event _data) (push event events)))))
        (wa4e-bridge-call "pending" nil #'ignore (lambda (e) (push e failures)))
        (wa4e-bridge--filter proc "{\"event\":\"one\"}\n{\"event\":\"two\"}\n{\"event\":\"three\"}\n")
        (should (equal (reverse events) '("one" "two" "three")))
        (wa4e-bridge--filter proc (make-string 15 ?א))
        (should (wa4e-bridge-live-p))
        (wa4e-bridge--filter proc (concat (make-string 3 ?א) suffix))
        (should-not (wa4e-bridge-session))
        (should-not (buffer-live-p input))
        (should-not (process-live-p stderr))
        (should (equal "bridge.exit" (car events)))
        (should (= 1 (length failures)))
        (should (string-match-p "too large" (car failures)))))))

(ert-deftest wa4e-bridge-test-timeout-and-stop-fail-once ()
  (wa4e-bridge-test--with-child "exec cat >/dev/null"
    (let ((wa4e-bridge-timeout 0.02)
          failed succeeded)
      (wa4e-bridge-call "status" nil (lambda (_) (setq succeeded t))
                        (lambda (e) (push e failed)))
      (wa4e-bridge-test--await failed)
      (wa4e-bridge--filter (wa4e-bridge-session) "{\"id\":1,\"result\":1}\n")
      (should-not succeeded)
      (should (string-match-p "timed out" (car failed)))
      (dotimes (_ 4)
        (wa4e-bridge-call "status" nil nil (lambda (e) (push e failed))))
      (wa4e-bridge-stop)
      (should (= (length failed) 5))
      (should-not (wa4e-bridge-session)))))

(ert-deftest wa4e-bridge-test-child-exit ()
  (wa4e-bridge-test--with-child
      "read -r line
       echo '{\"event\":\"fatal\",\"data\":{\"error\":\"locked\"}}'
       exit 1"
    (let* (events failure
           (wa4e-bridge-event-functions
            (list (lambda (name data) (push (cons name data) events)))))
      (wa4e-bridge-call "status" nil nil (lambda (e) (setq failure e)))
      (wa4e-bridge-test--await (assoc "bridge.exit" events))
      (should (equal failure "locked"))
      (should (equal (mapcar #'car events) '("bridge.exit" "fatal")))
      (should-not wa4e-bridge--process))))

;;; wa4e-bridge-tests.el ends here
