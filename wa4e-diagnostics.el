;;; wa4e-diagnostics.el --- Local resource snapshot -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: MIT

;;; Code:
(require 'wa4e-headers)
(require 'wa4e-reader)

(defun wa4e-diagnostics--rss (pid)
  "Read only the resident memory figure for local PID, if available."
  ;; A remote default-directory would cause process-attributes to use TRAMP.
  (let* ((default-directory "/")
         (kb (and (integerp pid)
                  (ignore-errors (alist-get 'rss (process-attributes pid))))))
    (if (and (numberp kb) (> kb 0)) (format "%.1f MiB" (/ kb 1024.0)) "unavailable")))

(defun wa4e-diagnostics--count (items)
  "Count ITEMS without walking unbounded lists on a struggling client."
  (cond ((hash-table-p items) (hash-table-count items))
        ((length< items 10001) (length items))
        (t "10000+")))

(defun wa4e-diagnostics--buffers (input)
  "Total text characters by ownership, including the bridge INPUT buffer.
Read metadata only.  Indirect buffers share text with their base buffer."
  (let ((wa 0) (others 0) (largest 0) (drafts 0))
    (dolist (buffer (buffer-list))
      (unless (buffer-base-buffer buffer)
        (let ((size (buffer-size buffer))
              (mode (buffer-local-value 'major-mode buffer)))
          (when (eq mode 'wa4e-compose-mode) (cl-incf drafts))
          (if (or (eq buffer input) (eq buffer (bound-and-true-p wa4e--qr))
                  (memq mode '(wa4e-headers-mode wa4e-view-mode wa4e-compose-mode)))
              (cl-incf wa size)
            (cl-incf others size)
            (setq largest (max largest size))))))
    (format "Buffer text in characters\n  wa4e %d   Drafts %d\n  Other %d   Largest other buffer %d\n"
            wa drafts others largest)))

(defun wa4e-diagnostics--pane (label buffer)
  "Describe BUFFER under LABEL with a fixed allowlist of mode names."
  (if (not (buffer-live-p buffer)) (concat label " closed\n")
    (with-current-buffer buffer
      (format "%s %d characters   %s\n  %s\n"
              label (buffer-size) (if (get-buffer-window buffer t) "visible" "hidden")
              (string-join
               (delq nil (list (if (eq buffer-undo-list t) "undo off" "undo on")
                               (and (bound-and-true-p visual-line-mode) "visual-line")
                               (and bidi-display-reordering "bidi")
                               (and (bound-and-true-p hl-line-mode) "hl-line")
                               (and (bound-and-true-p font-lock-mode) "font-lock")
                               (and display-line-numbers "line-numbers")))
               ", ")))))

(defun wa4e-diagnostics--snapshot ()
  "Collect aggregate counters without reading messages or contacting a helper."
  (let* ((proc (wa4e-bridge-session))
         (input (and proc (process-buffer proc)))
         (reader (bound-and-true-p wa4e--reader)))
    (concat
     (format "Emacs %s   %s   %s\n" emacs-version system-type
             (if (display-graphic-p) "graphical" "terminal"))
     (format "Resident memory   Emacs %s   Helper %s\n"
             (wa4e-diagnostics--rss (emacs-pid))
             (if proc (wa4e-diagnostics--rss (process-id proc)) "stopped"))
     (format "Garbage collections %d   %.2f seconds total   Threshold %d bytes\n\n"
             gcs-done gc-elapsed gc-cons-threshold)
     (format "Bridge %s   Pending requests %d   Buffered input %d bytes   Gap %d bytes\n"
             (cond ((not proc) "stopped") (wa4e-bridge-fixture "demo")
                   ((wa4e-bridge-wacli-p) "wacli") (t "standalone"))
             (wa4e-diagnostics--count (and proc (process-get proc 'pending)))
             (if (buffer-live-p input)
                 (with-current-buffer input
                   (save-restriction (widen) (1- (position-bytes (point-max))))) 0)
             (if (buffer-live-p input) (with-current-buffer input (gap-size)) 0))
     (format "Loaded chats %s   Messages %s   Marks %s\n"
             (wa4e-diagnostics--count wa4e--chats)
             (wa4e-diagnostics--count wa4e--messages)
             (wa4e-diagnostics--count wa4e--marks))
     (format "Automatic images %s   Reader previews %s   Displayed %s   Fetch %s\n\n"
             (pcase wa4e-auto-preview-images ('reader "reader") ('nil "off") (_ "on"))
             (wa4e-diagnostics--count
              (and (buffer-live-p reader) (buffer-local-value 'wa4e-reader--previews reader)))
             (wa4e-diagnostics--count (bound-and-true-p wa4e-reader--displayed))
             (cond ((bound-and-true-p wa4e-reader--resizer) "resizing")
                   (wa4e-reader--preview-busy "busy") (t "idle")))
     (wa4e-metrics-report)
     (wa4e-diagnostics--pane "Inbox" wa4e--headers)
     (wa4e-diagnostics--pane "Reader" reader)
     (wa4e-diagnostics--buffers input))))

;;;###autoload
(defun wa4e-diagnostics ()
  "Show a local resource snapshot without syncing or forcing collection."
  (interactive)
  (let ((default-directory "/") (message-log-max nil)
        (report (wa4e-diagnostics--snapshot))
        (buffer (get-buffer-create "*wa4e diagnostics*")))
    (with-current-buffer buffer
      (unless (eq major-mode 'special-mode) (special-mode))
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert report)
        (goto-char (point-min))
        (set-buffer-modified-p nil)))
    (pop-to-buffer buffer)))

(provide 'wa4e-diagnostics)
;;; wa4e-diagnostics.el ends here
