;;; wa4e-receipts-tests.el --- Draft recovery without sending -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: MIT

(require 'ert)
(require 'wa4e)

(defconst wa4e-receipts--tests (file-name-directory load-file-name))

(defmacro wa4e-receipts--await (condition)
  `(let ((deadline (+ (float-time) 6)))
     (while (and (not ,condition) (< (float-time) deadline))
       (accept-process-output nil 0.03))
     (should ,condition)))

(ert-deftest wa4e-receipt-round-trip-through-local-worker-with-lost-reply ()
  "Exercise real Emacs and Python pipes. The only peer is test_client.py."
  (should-not (wa4e-bridge-live-p))
  (save-window-excursion
    (let* ((wa4e-cache-directory (make-temp-file "wa4e-copy-" t))
           (log (expand-file-name "synthetic.jsonl" wa4e-cache-directory))
           (wa4e-backend 'wacli) (wa4e-ssh-host 'local)
           (wa4e-compose--buffers (make-hash-table :test #'equal))
           (wa4e--chat '((jid . "A") (name . "Synthetic")))
           (wa4e--active-jid "A") wa4e--connected wa4e--can-write wa4e--chats
           wa4e--headers wa4e--reader wa4e--draft-window wa4e--pending-headers
           wa4e--history-id wa4e-notify draft
           (args (list "-B" "-u" "-c"
                       (concat "import sys; sys.path.insert(0, sys.argv[1]); "
                               "import wa4e_client as c; peer,log=sys.argv[2:4]; "
                               "del sys.argv[1:4]; c.command=lambda *_: "
                               "[sys.executable,'-B',peer,'--peer',log,'dropped-copy']; "
                               "sys.exit(c.main())")
                       (expand-file-name "../python" wa4e-receipts--tests)
                       (expand-file-name "test_client.py" wa4e-receipts--tests)
                       log "--cache" (wa4e-bridge--cache-path) "--local"
                       "--interval" "600" "--allow-writes")))
      (unwind-protect
          (cl-letf (((symbol-function 'wa4e-bridge--cache-args) (lambda (_) args)))
            (wa4e-bridge-start)
            (wa4e-receipts--await wa4e--can-write)
            (setq draft (wa4e-compose-buffer wa4e--chat '((chat_jid . "A") (id . "one"))))
            (with-current-buffer draft
              (insert "שלום\nAll set 👍")
              (wa4e-compose-send))
            (wa4e-receipts--await (buffer-local-value 'wa4e-compose--uncertain draft))
            (wa4e-bridge-call "cache.sync" nil nil)
            (wa4e-receipts--await (not (buffer-live-p draft)))
            (should-not (wa4e-compose-draft-p "A"))
            ;; A draft from a prior version has no dispatch ID. Verify the
            ;; digest across both languages and require explicit review.
            (setq draft (wa4e-compose-buffer wa4e--chat '((chat_jid . "A") (id . "one"))))
            (with-current-buffer draft (insert "שלום\nAll set 👍"))
            (wa4e-cleanup-drafts)
            (wa4e-receipts--await (get-buffer-window "*wa4e sent drafts*"))
            (should (buffer-live-p draft))
            (with-selected-window (get-buffer-window "*wa4e sent drafts*")
              (wa4e-draft-review-close))
            (should-not (buffer-live-p draft))
            (with-temp-buffer
              (insert-file-contents log)
              (should (= 1 (how-many "message.send" (point-min) (point-max))))
              (should-not (search-forward "drafts.check" nil t))))
        (wa4e-bridge-stop)
        (when (buffer-live-p draft) (kill-buffer draft))
        (when (get-buffer "*wa4e sent drafts*") (kill-buffer "*wa4e sent drafts*"))
        (delete-directory wa4e-cache-directory t)))))

(defmacro wa4e-receipts--sandbox (&rest body)
  (declare (indent 0))
  `(save-window-excursion
     (let ((wa4e-compose--buffers (make-hash-table :test #'equal))
           (wa4e--chat '((jid . "A") (name . "Test")))
           (wa4e--active-jid "A") (wa4e--connected t) (wa4e--can-write t)
           (wa4e--chats nil) wa4e--headers wa4e--reader wa4e--draft-window
           wa4e-bridge-fixture wa4e--history-id (wa4e-compose-confirm-send nil)
           (session 'test) (calls 0) failure)
       (cl-letf (((symbol-function 'wa4e-bridge-session) (lambda () session))
                 ((symbol-function 'wa4e-bridge-wacli-p) (lambda () t))
                 ((symbol-function 'wa4e-refresh) #'ignore)
                 ((symbol-function 'wa4e-bridge-call)
                  (lambda (method _params _success fail)
                    (should (equal method "message.send"))
                    (setq failure fail)
                    (cl-incf calls))))
         (unwind-protect (progn ,@body)
           (let ((wa4e-compose--closing t))
             (dolist (buf (hash-table-values wa4e-compose--buffers))
               (when (buffer-live-p buf) (kill-buffer buf)))
             (when (get-buffer "*wa4e sent drafts*") (kill-buffer "*wa4e sent drafts*"))))))))

(ert-deftest wa4e-receipt-closes-only-the-original-hidden-draft ()
  (wa4e-receipts--sandbox
    (let ((draft (wa4e-compose-buffer wa4e--chat)))
      (with-current-buffer draft
        (insert "שלום 👍")
        (wa4e-compose-send)
        (funcall failure "Interrupted. Check WhatsApp before retrying")
        (should wa4e-compose--uncertain)
        (should-error (wa4e-compose-send) :type 'user-error)
        (wa4e-compose-cancel))
      (wa4e--event "message.confirmed" '((jid . "B") (request_id . 1) (id . "sent")))
      (wa4e--event "message.confirmed" '((jid . "A") (request_id . 2) (id . "sent")))
      (should (buffer-live-p draft))
      (setq session 'other)
      (should (eq (wa4e-bridge-session) 'other))
      (wa4e--event "message.confirmed" '((jid . "A") (request_id . 1) (id . "sent")))
      (should (buffer-live-p draft))
      (setq session 'test)
      (wa4e--event "message.confirmed" '((jid . "A") (request_id . 1) (id . "sent")))
      (should-not (buffer-live-p draft))
      (should-not (gethash "A" wa4e-compose--buffers))
      (should (= calls 1)))))

(ert-deftest wa4e-receipt-preserves-newer-edits-and-ignores-earlier-attempts ()
  (wa4e-receipts--sandbox
    (with-current-buffer (wa4e-compose-buffer wa4e--chat)
      (insert "Hello")
      (wa4e-compose-send)
      (funcall failure "Operation unconfirmed")
      (wa4e-compose-send t)
      (wa4e--event "message.confirmed" '((jid . "A") (request_id . 1) (id . "old")))
      (should wa4e-compose--pending)
      (funcall failure "Operation unconfirmed")
      (insert " again")
      (wa4e--event "message.confirmed" '((jid . "A") (request_id . 2) (id . "new")))
      (should (equal (buffer-string) "Hello again"))
      (should-not wa4e-compose--pending)
      (should-not wa4e-compose--uncertain)
      (should (= calls 2)))))

(ert-deftest wa4e-receipt-clear-refusal-allows-retry-and-discard-retires-buffer ()
  (wa4e-receipts--sandbox
    (let ((draft (wa4e-compose-buffer wa4e--chat)))
      (with-current-buffer draft
        (insert "Hello")
        (dolist (reason '("Server busy. Action not submitted" "Disconnected before dispatch"
                          "Not sent. Unknown chat"))
          (wa4e-compose-send)
          (funcall failure reason)
          (should-not wa4e-compose--uncertain)
          (should (equal (buffer-string) "Hello")))
        (wa4e-compose-discard))
      (should-not (buffer-live-p draft))
      (let ((blank (wa4e-compose-buffer wa4e--chat)))
        (with-current-buffer blank (wa4e-compose-cancel))
        (should-not (buffer-live-p blank))))))

(ert-deftest wa4e-legacy-cleanup-only-closes-reviewed-unchanged-copies ()
  (wa4e-receipts--sandbox
    (dolist (map (list wa4e-headers-mode-map wa4e-view-mode-map))
      (should (eq (lookup-key map (kbd "g d")) #'wa4e-cleanup-drafts)))
    (dolist (jid '("A" "B" "C" "D"))
      (with-current-buffer (wa4e-compose-buffer (list (cons 'jid jid)))
        (insert "שלום\nAll set 👍")))
    (cl-letf (((symbol-function 'wa4e-bridge-call)
               (lambda (method params ok &rest _)
                 (should (equal "drafts.check" method))
                 (should (= 4 (length (alist-get 'drafts params))))
                 (should-not (string-match-p "All set" (json-serialize params)))
                 (funcall ok '(((jid . "A") (ts . 100)) ((jid . "B") (ts . 120))
                               ((jid . "C") (ts . 140)))))))
      (wa4e-cleanup-drafts))
    (should (derived-mode-p 'wa4e-draft-review-mode))
    (should (= 3 (count-lines (point-min) (point-max))))
    (wa4e-draft-review-keep)
    (with-current-buffer (gethash "B" wa4e-compose--buffers) (insert " new"))
    (wa4e-draft-review-close)
    (should-not (gethash "C" wa4e-compose--buffers))
    (dolist (jid '("A" "B" "D")) (should (wa4e-compose-draft-p jid)))
    (should (zerop calls))))

;;; wa4e-receipts-tests.el ends here
