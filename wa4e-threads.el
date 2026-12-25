;;; wa4e-threads.el --- Focus one loaded group discussion -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: MIT

;;; Code:
(require 'cl-lib)

(defvar wa4e--chat)
(declare-function wa4e-switch-pane "wa4e" ())
(declare-function wa4e-reader-message "wa4e-reader" ())
(declare-function wa4e-reader-render "wa4e-reader" (messages &optional keep-position))

(defvar-local wa4e-threads--anchor nil "Focused (chat . message), or nil.")
(defvar-local wa4e-threads--page nil "Original chronological page, including hidden messages.")
(defvar-local wa4e-threads--depths nil "Indentation of replies on the focused page.")

(defun wa4e-threads--discussion (messages jid id)
  "Return the loaded discussion of ID in JID and set the indentation depths.
Use only explicit quote IDs.  A missing parent still connects siblings.
Accept a parent edge only once, guarding against malformed cycles."
  (let ((parents (make-hash-table :test #'equal))
        (children (make-hash-table :test #'equal))
        (seen (make-hash-table :test #'equal))
        (root id)
        stack)
    (dolist (msg messages)
      (when (equal jid (alist-get 'chat_jid msg))
        (let ((mid (alist-get 'id msg))
              (qid (alist-get 'quoted_id msg)))
          (when (and qid (not (equal mid qid)) (not (alist-get 'is_reaction msg)))
            (puthash mid qid parents)
            (push mid (gethash qid children))))))
    (when (or (gethash id parents) (gethash id children))
      (while (and (gethash root parents) (not (gethash root seen)))
        (puthash root t seen)
        (setq root (gethash root parents)))
      (setq wa4e-threads--depths (make-hash-table :test #'equal)
            stack (list (cons root 0)))
      (while stack
        (pcase-let ((`(,mid . ,depth) (pop stack)))
          (unless (gethash mid wa4e-threads--depths)
            (puthash mid depth wa4e-threads--depths)
            (dolist (child (gethash mid children))
              (push (cons child (1+ depth)) stack)))))
      (cl-loop for msg in messages
               when (and (equal jid (alist-get 'chat_jid msg))
                         (gethash (alist-get 'id msg) wa4e-threads--depths))
               collect msg))))

(defun wa4e-threads--filter (messages keep)
  "Save MESSAGES and keep the discussion while KEEP preserves this page."
  (setq wa4e-threads--page messages wa4e-threads--depths nil)
  (or (and keep wa4e-threads--anchor
           (wa4e-threads--discussion messages (car wa4e-threads--anchor)
                                     (cdr wa4e-threads--anchor)))
      (progn (setq wa4e-threads--anchor nil) messages)))

(defun wa4e-toggle-thread ()
  "Focus a loaded group discussion, or restore the chronological page.
On unrelated messages, keep TAB's usual pane switch.  No history is fetched."
  (interactive)
  (let* ((msg (wa4e-reader-message))
         (jid (alist-get 'chat_jid msg))
         (id (alist-get 'id msg)))
    (cond (wa4e-threads--anchor
           (setq wa4e-threads--anchor nil)
           (wa4e-reader-render wa4e-threads--page 'thread))
          ((and id jid (alist-get 'is_group wa4e--chat)
                (equal jid (alist-get 'jid wa4e--chat))
                (not (alist-get 'is_reaction msg))
                (or (alist-get 'quoted_id msg)
                    (cl-some (lambda (child)
                               (and (not (alist-get 'is_reaction child))
                                    (equal id (alist-get 'quoted_id child))))
                             wa4e-threads--page)))
           (setq wa4e-threads--anchor (cons jid id))
           (wa4e-reader-render wa4e-threads--page 'thread))
          (t (wa4e-switch-pane)))))

(provide 'wa4e-threads)
;;; wa4e-threads.el ends here
