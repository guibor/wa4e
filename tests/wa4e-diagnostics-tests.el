;;; wa4e-diagnostics-tests.el --- Private, local resource snapshot -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: MIT

(require 'ert)
(require 'wa4e)
(require 'wa4e-diagnostics)

(ert-deftest wa4e-diagnostics-local-only-and-content-free ()
  (let* ((default-directory "/")
         (reader (generate-new-buffer " *private-test-reader*"))
         (input (generate-new-buffer " *private-test-input*"))
         (proc (make-pipe-process :name "private-test-helper" :buffer input
                                  :noquery t :filter #'ignore :sentinel #'ignore))
         (pending (make-hash-table))
         (wa4e-bridge--process proc) (wa4e-bridge-fixture nil)
         (wa4e--headers nil) (wa4e--reader reader)
         (wa4e--chats '(((name . "private-test-contact"))))
         (wa4e--messages '(((text . "private-test-message")) ((text . "private-test-more"))))
         (wa4e--marks '(("private-test-jid" . read)))
         (wa4e--status "private-test-status")
         (sample "private-test-שלום")
         (failure (lambda (&rest _) (ert-fail "Unexpected bridge or GC activity"))))
    (unwind-protect
        (progn
          (puthash 1 "private-test-method" pending)
          (process-put proc 'pending pending)
          (process-put proc 'wa4e-cache "/private-test-cache/store")
          (with-current-buffer input (insert sample) (narrow-to-region 1 4))
          (with-current-buffer reader
            (insert "private-test-conversation")
            (setq major-mode 'wa4e-view-mode
                  wa4e-reader--previews '(("private-test-id" . "/private-test-picture"))))
          (let ((default-directory "/ssh:private-test-server:/"))
            (cl-letf (((symbol-function 'wa4e-bridge-call) failure)
                      ((symbol-function 'wa4e-bridge-start) failure)
                      ((symbol-function 'garbage-collect) failure)
                      ((symbol-function 'process-attributes)
                       (lambda (_pid)
                         (should (equal default-directory "/"))
                         '((rss . 2048) (args . "private-test-secret")))))
              (let ((report (wa4e-diagnostics--snapshot)))
                (should (string-search "Emacs 2.0 MiB" report))
                (should (string-search "Bridge wacli   Pending requests 1" report))
                (should (string-search (format "Buffered input %d bytes" (string-bytes sample))
                                       report))
                (should (string-search "Loaded chats 1   Messages 2   Marks 1" report))
                (should (string-search "Reader previews 1" report))
                (should-not (string-search "private-test" report)))))
          (with-current-buffer input (should (= (point-max) 4)))
          (should (= (hash-table-count pending) 1)))
      (delete-process proc)
      (kill-buffer reader)
      (kill-buffer input))))

(ert-deftest wa4e-diagnostics-stopped-and-rss-unavailable ()
  (let ((wa4e-bridge--process nil) wa4e--headers wa4e--reader)
    (cl-letf (((symbol-function 'process-attributes) (lambda (_) (error "Unsupported"))))
      (let ((report (wa4e-diagnostics--snapshot)))
        (should (string-search "Emacs unavailable" report))
        (should (string-search "Bridge stopped   Pending requests 0" report))
        (should (string-search "Reader closed" report))))
    (should (equal (wa4e-diagnostics--count (make-list 10001 nil)) "10000+"))))

(ert-deftest wa4e-diagnostics-distinguishes-drafts-without-copying-text ()
  (with-temp-buffer
    (let ((draft (current-buffer)))
      (insert "abc")
      (setq major-mode 'wa4e-compose-mode)
      (with-temp-buffer
        (insert "Other")
        (cl-letf (((symbol-function 'buffer-list) (lambda () (list draft (current-buffer)))))
          (let ((report (wa4e-diagnostics--buffers nil)))
            (should (string-search "wa4e 3   Drafts 1" report))
            (should (string-search "Other 5   Largest other buffer 5" report))))))))

(provide 'wa4e-diagnostics-tests)
;;; wa4e-diagnostics-tests.el ends here
