;;; wa4e-bidi.el --- Keep mixed-language fields together -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: MIT

;;; Code:
(require 'cl-lib)
(require 'subr-x)

(defun wa4e-bidi--hint (text)
  "Tag formatting inserted by wa4e so copying keeps only the source."
  (propertize text 'wa4e-layout t 'rear-nonsticky t))

(defun wa4e-bidi--copy (text)
  "Remove generated isolates and line breaks from TEXT, preserving source marks."
  (let ((start 0) parts)
    (while (< start (length text))
      (let ((end (next-single-property-change start 'wa4e-layout text (length text))))
        (unless (get-text-property start 'wa4e-layout text)
          (push (substring text start end) parts))
        (setq start end)))
    (apply #'concat (nreverse parts))))

(defun wa4e-bidi-setup ()
  "Anchor the view on the left while reordering text inside each field."
  (setq-local bidi-display-reordering t
              bidi-inhibit-bpa nil
              bidi-paragraph-direction 'left-to-right)
  (add-function :filter-return (local 'filter-buffer-substring-function)
                #'wa4e-bidi--copy))

(defun wa4e-bidi-field (text &optional direction)
  "Keep TEXT separate from adjacent labels, numbers and punctuation.
DIRECTION may be the symbol rtl or ltr. By default use the first strong
character of this field, independently of anything before it."
  (if (string-empty-p text) ""
    (concat (wa4e-bidi--hint (pcase direction ('rtl "\u2067") ('ltr "\u2066")
                                    (_ "\u2068")))
            text (wa4e-bidi--hint "\u2069"))))

(defun wa4e-bidi-label (text)
  "Isolate a potentially mixed-language label, keeping plain Latin text intact."
  (if (string-match-p "[\u0590-\u08ff]" text) (wa4e-bidi-field text) text))

(defun wa4e-bidi--direction (line)
  "Choose a base direction for LINE without changing the letters.
An English name or a long URL can precede an otherwise Hebrew message."
  (let ((prose (replace-regexp-in-string "https?://[^ \t<>]+\\|`[^`]*`" "" line))
        (rtl 0) (ltr 0) first)
    (cl-loop for char across prose
             for class = (get-char-code-property char 'bidi-class)
             when (memq class '(R AL L)) do
             (unless first (setq first class))
             (if (eq class 'L) (cl-incf ltr) (cl-incf rtl)))
    (if (or (memq first '(R AL)) (> rtl ltr)) 'rtl 'ltr)))

(defun wa4e-bidi--line (line width)
  "Lay out one message LINE within WIDTH columns without reversing wrap order.
Emacs reorders an RTL run inside an LTR paragraph before wrapping it.
Isolate each visual line separately so the first words stay on top.
Keep whitespace and URLs intact for copying and link activation."
  (if (not (string-match-p "[\u0590-\u08ff]" line)) line
    (let* ((direction (wa4e-bidi--direction line))
           (pixels (display-graphic-p))
           ;; Avoid repeating font measurement for every occurrence of a word
           ;; in a long announcement. Do not retain text outside this line.
           (widths (and pixels (make-hash-table :test #'equal)))
           (limit (* width (if pixels (frame-char-width) 1)))
           (start 0) (pos 0) (used 0) parts)
      (while (string-match "[^ \t]+[ \t]*\\|[ \t]+" line pos)
        (let* ((end (match-end 0))
               (word (substring line pos end))
               (size (if widths
                         (or (gethash word widths)
                             (puthash word (string-pixel-width word) widths))
                       (string-width word))))
          (when (and (> pos start) (> (+ used size) limit))
            (push (wa4e-bidi-field (substring line start pos) direction) parts)
            (setq start pos used 0))
          (cl-incf used size)
          (setq pos end)))
      (push (wa4e-bidi-field (substring line start) direction) parts)
      (mapconcat #'identity (nreverse parts) (wa4e-bidi--hint "\n")))))

(defun wa4e-bidi-message (text width)
  "Give each hard line of TEXT its own direction and WIDTH."
  (mapconcat (lambda (line) (wa4e-bidi--line line width))
             (split-string text "\n" nil) "\n"))

(provide 'wa4e-bidi)
;;; wa4e-bidi.el ends here
