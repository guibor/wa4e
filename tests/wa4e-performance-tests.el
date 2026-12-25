;;; wa4e-performance-tests.el --- Bounds on recurring work -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: MIT

(require 'ert)
(require 'wa4e)

(defun wa4e-perf--rows (start end)
  (cl-loop for i from start to end collect
           (list (cons 'id (number-to-string i)) '(chat_jid . "a")
                 '(sender_name . "A") (cons 'ts (+ 1700000000 i))
                 (cons 'text (format "Message %d שלום" i)))))

(defmacro wa4e-perf--with-reader (&rest body)
  (declare (indent 0))
  `(save-window-excursion
     (with-temp-buffer
       (switch-to-buffer (current-buffer))
       (wa4e-view-mode)
       (let ((wa4e--reader (current-buffer)) wa4e--headers wa4e--pending-page
             (wa4e--chat '((jid . "a") (name . "A"))) (wa4e--active-jid "a")
             (wa4e--page-version 0) wa4e--history-id wa4e-mark-read-on-view
             (wa4e-page-size 2) (wa4e-history-limit 4) wa4e-auto-preview-images
             (wa4e--messages (wa4e-perf--rows 5 8)))
         (wa4e-reader-render wa4e--messages)
         (cl-letf (((symbol-function 'wa4e-bridge-session) (lambda () 'test))
                   ((symbol-function 'wa4e-bridge-wacli-p) (lambda () t)))
           ,@body)))))

(ert-deftest wa4e-history-bounded-in-both-directions ()
  (wa4e-perf--with-reader
    (cl-letf (((symbol-function 'wa4e-bridge-call)
               (lambda (method params success &rest _)
                 (should (equal method "messages.list"))
                 (should (= 2 (alist-get 'limit params)))
                 (cond ((equal "5" (alist-get 'before_id params))
                        (funcall success (wa4e-perf--rows 3 4)))
                       ((equal "6" (alist-get 'after_id params))
                        (funcall success (wa4e-perf--rows 7 8)))
                       (t (ert-fail "Wrong page cursor"))))))
      (wa4e-reader-first)
      (wa4e-reader-previous)
      (should (equal "4" (alist-get 'id (wa4e-reader-message))))
      (should (equal "6" wa4e--history-id))
      (should (equal wa4e--messages (wa4e-perf--rows 3 6)))
      (should-not (gethash "Message 8 שלום" wa4e-reader--layouts))
      (wa4e-reader-goto-message "6")
      (wa4e-reader-next)
      (should (equal "7" (alist-get 'id (wa4e-reader-message))))
      (should (equal wa4e--messages (wa4e-perf--rows 5 8)))
      (should (= 4 (hash-table-count wa4e-reader--layouts)))
      (should-not (gethash "Message 3 שלום" wa4e-reader--layouts)))))

(ert-deftest wa4e-unchanged-refresh-is-coalesced-and-does-not-redraw ()
  (wa4e-perf--with-reader
    (let ((tick (buffer-modified-tick)) calls)
      (cl-letf (((symbol-function 'wa4e-bridge-call)
                 (lambda (_method _args ok &rest _) (push ok calls))))
        (dotimes (_ 50) (wa4e--fetch-page 'refresh))
        (should (= 1 (length calls)))
        (funcall (pop calls) (wa4e-perf--rows 5 8))
        (should (= tick (buffer-modified-tick)))
        (should (= 1 (length calls)))
        (let ((edited (wa4e-perf--rows 5 8)))
          (setf (alist-get 'text (car edited)) "Changed שלום")
          (funcall (pop calls) edited))
        (should (string-match-p "Changed" (buffer-string)))
        (should-not calls)
        (should-not wa4e--pending-page)))))

(ert-deftest wa4e-close-releases-the-message-page ()
  (wa4e-perf--with-reader
    (let ((wa4e--headers (get-buffer-create "*scratch*")))
      (cl-letf (((symbol-function 'wa4e--render-headers) #'ignore))
        (wa4e-close-view))
      (with-current-buffer wa4e--reader
        (should-not wa4e--messages)
        (should-not wa4e-reader--rows)
        (should-not wa4e-reader--layouts)
        (should-not (text-property-not-all (point-min) (point-max) 'wa4e-message nil))))))

(ert-deftest wa4e-reader-resize-uses-one-width-across-windows ()
  (wa4e-perf--with-reader
    (let* ((wide (selected-window))
           (narrow (split-window wide -25 'right)))
      (set-window-buffer narrow wa4e--reader)
      (wa4e-reader-render wa4e--messages)
      (cl-letf (((symbol-function 'wa4e-reader--redraw)
                 (lambda () (ert-fail "Redundant redraw on unchanged width"))))
        (wa4e-reader--resize wide)
        (wa4e-reader--resize narrow)))))

(ert-deftest wa4e-inbox-event-bursts-queue-one-followup-per-session ()
  (let (wa4e--headers wa4e--reader wa4e--chats wa4e--pending-headers
        (wa4e--list-version 0) (session 'one) calls changes)
    (cl-letf (((symbol-function 'wa4e-bridge-session) (lambda () session))
              ((symbol-function 'wa4e--notify-unread)
               (lambda (_ ids) (setq changes ids)))
              ((symbol-function 'wa4e-bridge-call)
               (lambda (_method _args ok &rest _) (push ok calls))))
      (wa4e--fetch-headers '("a"))
      (dotimes (_ 50) (wa4e--fetch-headers '("b")))
      (should (= 1 (length calls)))
      (funcall (pop calls) nil)
      (should (equal changes '("a" "b")))
      (should (= 1 (length calls)))
      (wa4e--fetch-headers '("c"))
      (setq session 'two)
      (funcall (pop calls) nil)
      (should-not calls)
      (should-not wa4e--pending-headers))))

(ert-deftest wa4e-mark-updates-flag-without-rebuilding-the-inbox ()
  (with-temp-buffer
    (wa4e-headers-mode)
    (let ((wa4e--headers (current-buffer)) (wa4e--query "")
          wa4e--marks wa4e--selections wa4e--executing wa4e--unread-only
          (wa4e--chats '(((jid . "a") (name . "A") (unread . 1)))))
      (wa4e--render-headers)
      (let ((marker (gethash "a" wa4e--header-index)))
        (cl-letf (((symbol-function 'wa4e--patch-rows)
                   (lambda (&rest _) (ert-fail "Mark scanned the inbox"))))
          (wa4e-mark-read)
          (should (eq marker (gethash "a" wa4e--header-index)))
          (should (eq ?R (char-after marker)))
          (should (eq 'read (get-text-property marker 'wa4e-mark)))
          (wa4e-unmark)
          (should (eq ?\s (char-after marker))))))))

;;; wa4e-performance-tests.el ends here
