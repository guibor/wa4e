;;; wa4e-emoji-tests.el --- Emoji insertion in drafts -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: MIT

(require 'ert)
(require 'cl-lib)
(require 'wa4e)

(ert-deftest wa4e-emoji-inserts-at-point-without-cape ()
  (with-temp-buffer
    (wa4e-compose-mode)
    (insert "שלום world")
    (goto-char 6)
    (cl-letf (((symbol-function 'cape-emoji) nil)
              ((symbol-function 'emoji-search) (lambda () (interactive) (insert "😀"))))
      (dolist (key '("C-c e" "M-s :"))
        (should (eq (key-binding (kbd key)) #'wa4e-compose-emoji))
        (call-interactively (key-binding (kbd key))))
      (should (equal (buffer-string) "שלום 😀😀world"))
      (should (eq (key-binding (kbd "M-s w")) #'wa4e-toggle)))))

(ert-deftest wa4e-emoji-uses-cape-only-for-a-shortcode ()
  (with-temp-buffer
    (wa4e-compose-mode)
    (let (picker)
      (cl-letf (((symbol-function 'cape-emoji)
                 (lambda () (interactive) (setq picker 'cape)))
                ((symbol-function 'emoji-search)
                 (lambda () (interactive) (setq picker 'search))))
        (dolist (entry '(("" . search) ("Meet at 12:30" . search)
                         ("https://example.org" . search) (":smile" . cape)
                         ("שלום :thumbs_up" . cape) ("Ok :+1" . cape)))
          (erase-buffer)
          (insert (car entry))
          (setq picker nil)
          (call-interactively #'wa4e-compose-emoji)
          (should (eq picker (cdr entry))))))))

;;; wa4e-emoji-tests.el ends here
