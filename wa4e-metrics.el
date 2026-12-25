;;; wa4e-metrics.el --- Bounded, local timing counters -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: MIT

;;; Code:
(require 'cl-lib)
(require 'ring)
(require 'subr-x)

(defvar wa4e-metrics--samples (make-ring 128))
(defvar wa4e-metrics--hit 0)
(defvar wa4e-metrics--miss 0)
(defvar wa4e-metrics--reused 0)
(defvar wa4e-metrics--drawn 0)

(defun wa4e-metrics-record (kind start &optional gcs)
  "Record one elapsed time for KIND since START. Never retain request data."
  (when (memq kind '(headers page reader inbox decode))
    (ring-insert wa4e-metrics--samples
                 (list kind (max 0 (* 1000 (- (float-time) start)))
                       (if gcs (- gcs-done gcs) 0)))))

(defmacro wa4e-metrics-time (kind &rest forms)
  (declare (indent 1))
  (let ((start (make-symbol "start")) (gcs (make-symbol "gcs")))
    (list 'let (list (list start '(float-time)) (list gcs 'gcs-done))
          (list 'unwind-protect (cons 'progn forms)
                (list 'wa4e-metrics-record kind start gcs)))))

(defun wa4e-metrics-report ()
  "Describe recent work. Durations of 100 ms or more count as slow."
  (let ((samples (ring-elements wa4e-metrics--samples)))
    (concat
     (format "Recent timings in ms   %d of 128 samples   Slow >= 100 ms\n" (length samples))
     (mapconcat
      (lambda (kind)
        (let* ((rows (cl-remove-if-not (lambda (row) (eq (car row) kind)) samples))
               (n (length rows))
               (times (sort (mapcar #'cadr rows) #'<)))
          (if (zerop n) ""
            (format "  %-8s %3d   median %6.1f   p95 %6.1f   max %6.1f   slow %d   GC %d\n"
                    kind n (nth (/ n 2) times) (nth (1- (ceiling (* 0.95 n))) times)
                    (car (last times)) (cl-count-if (lambda (ms) (>= ms 100)) times)
                    (cl-loop for row in rows sum (nth 2 row))))))
      '(headers page reader inbox decode) "")
     (format "Warm pages   hit %d   miss %d     Reader rows   reused %d   drawn %d\n\n"
             wa4e-metrics--hit wa4e-metrics--miss wa4e-metrics--reused wa4e-metrics--drawn))))

(provide 'wa4e-metrics)
;;; wa4e-metrics.el ends here
