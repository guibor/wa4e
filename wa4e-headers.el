;;; wa4e-headers.el --- WhatsApp conversation headers and marks -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: MIT

;;; Commentary:
;; A row represents a chat.  Marks and the selection use the stable chat
;; identifier, since every incoming message can change the order of the rows.

;;; Code:
(require 'cl-lib)
(require 'subr-x)
(require 'hl-line)
(require 'face-remap)
(require 'wa4e-bridge)
(require 'wa4e-bidi)
(require 'wa4e-compose)
(require 'wa4e-snooze)
(require 'wa4e-attention)

(declare-function wa4e-refresh "wa4e" (&optional sync))
(declare-function wa4e-reader-schedule-previews "wa4e-reader" ())

(defconst wa4e--inbox-query "-is:archived -is:community -is:channel")
(defconst wa4e--default-bookmarks
  `((?i "Inbox" ,wa4e--inbox-query)
    (?a "All" "")
    (?u "Unread" "is:unread")
    (?d "Direct" "-is:archived is:direct")
    (?g "Groups" "-is:archived is:group")
    (?c "Communities" "is:community")
    (?C "Channels" "is:channel")
    (?s "Snoozed" "is:snoozed")
    (?t "Today" ,(concat wa4e--inbox-query " today"))
    ,@(cl-loop for day from 1 to 6
               collect (list (+ ?0 day) (format "Last %d hours" (* day 24))
                             (format "%s after:%dd" wa4e--inbox-query day)))
    (?w "Last 7 days" ,(concat wa4e--inbox-query " after:7d"))
    (?A "Archived" "is:archived")
    (?W "Drafts" "is:draft")
    (?m "Marked" "is:marked")
    (?* "All" "")))

(defcustom wa4e-bookmarks wa4e--default-bookmarks
  "Saved searches as (KEY LABEL QUERY).  See `wa4e-search'."
  :type '(repeat (list character string string)) :group 'wa4e)

(defcustom wa4e-confirm-marks nil
  "Ask for confirmation after `x' before applying staged read/unread marks.
By default `x' applies all marks immediately, including those outside the view."
  :type 'boolean :group 'wa4e)

(defface wa4e-title '((t :inherit font-lock-keyword-face :weight bold))
  "Section titles and current view." :group 'wa4e)
(defface wa4e-unread '((t :inherit default :weight bold))
  "Chats with unread messages." :group 'wa4e)
(defface wa4e-count '((t :inherit success :weight bold))
  "Unread counts." :group 'wa4e)
(defface wa4e-muted '((t :inherit shadow))
  "Previews, times and hints." :group 'wa4e)
(defface wa4e-flag '((t :inherit warning :weight bold))
  "Pending marks and drafts." :group 'wa4e)

(defface wa4e-inbox-bar
  '((((class color) (min-colors 88) (background light))
     :foreground "#28434a" :background "#e8f0ef" :box (:line-width 3 :color "#e8f0ef"))
    (((class color) (min-colors 88) (background dark))
     :foreground "#d0e3e4" :background "#213438" :box (:line-width 3 :color "#213438"))
    (t :inherit mode-line-inactive))
  "Inbox heading." :group 'wa4e)
(defface wa4e-inbox-accent
  '((((class color) (min-colors 88) (background light)) :foreground "#00685f" :weight bold)
    (((class color) (min-colors 88) (background dark)) :foreground "#72deca" :weight bold)
    (t :weight bold))
  "Unread counts and inbox label." :group 'wa4e)
(defface wa4e-inbox-preview
  '((((class color) (min-colors 88) (background light)) :foreground "#52616c")
    (((class color) (min-colors 88) (background dark)) :foreground "#aabac6")
    (t :inherit shadow))
  "Last message and time in the inbox." :group 'wa4e)
(defface wa4e-inbox-selection
  '((((class color) (min-colors 88) (background light)) :background "#dceeea" :extend t)
    (((class color) (min-colors 88) (background dark)) :background "#223e41" :extend t)
    (t :underline t))
  "Current conversation in the inbox." :group 'wa4e)

(defface wa4e-inbox-date
  '((((class color) (min-colors 88) (background light)) :foreground "#63777c")
    (((class color) (min-colors 88) (background dark)) :foreground "#94a8af")
    (t :inherit shadow))
  "Activity date or wake time, separate from the conversation name." :group 'wa4e)

(defcustom wa4e-preview-width 88
  "Maximum width of an inbox preview, in columns.  Zero hides previews."
  :type 'natnum :group 'wa4e)

(defvar wa4e--headers nil)
(defvar wa4e--chats nil)
(defvar wa4e--status "Starting")
(defvar wa4e--query wa4e--inbox-query)
(defvar wa4e--unread-only nil)
(defvar wa4e--marks nil)
(defvar wa4e--selections nil "Chat IDs selected for a bulk action.")
(defvar wa4e--row-flags nil "Index of marks and selections during redisplay.")
(defvar wa4e--executing nil)
(defvar wa4e--active-jid nil)
(defvar wa4e--last-read nil)
(defvar wa4e--messages nil)
(defvar wa4e--list-version 0)
(defvar-local wa4e--headline nil)
(defvar-local wa4e--headers-width nil)
(defvar-local wa4e--header-index nil
  "Map visible JIDs to markers at the beginning of their header lines.")
(defvar-local wa4e--header-day nil)
(defvar-local wa4e--header-preview-width nil)
(defvar-local wa4e--header-inputs nil)
(defvar-local wa4e--header-flags nil "Marks and selections at the last redraw.")
(defvar-local wa4e--header-unread 0)
(defvar-local wa4e--header-indicator nil)
(defvar-local wa4e--header-empty nil)
(defvar-local wa4e--section-overlays nil)
(defvar-local wa4e--section-counts nil)

(defun wa4e--upgrade-bookmarks ()
  "Migrate old built-ins in a running Emacs, preserving user shortcuts."
  (let ((old '((?i "Inbox" "-is:archived")
               (?u "Unread" "-is:archived is:unread")
               (?a "Archived" "is:archived")
               (?w "Drafts" "is:draft"))))
    ;; Migrate the previous inbox and rolling date views by exact match.
    ;; Leave personal queries and any unrelated bookmark overrides alone.
    (dolist (entry wa4e--default-bookmarks)
      (when (string-prefix-p wa4e--inbox-query (caddr entry))
        (let ((prior (string-replace " -is:channel" "" (caddr entry))))
          (push (list (car entry) (cadr entry) prior) old)
          (when (equal wa4e--query prior) (setq wa4e--query (caddr entry))))))
    (when (cl-intersection old wa4e-bookmarks :test #'equal)
      (let ((custom (cl-remove-if
                     (lambda (item) (or (member item old)
                                        (member item wa4e--default-bookmarks)))
                     wa4e-bookmarks)))
        (setq wa4e-bookmarks
              (append custom (cl-remove-if (lambda (b) (assq (car b) custom))
                                           wa4e--default-bookmarks))))))
  (unless (assq ?s wa4e-bookmarks)
    (setq wa4e-bookmarks (append wa4e-bookmarks (list (assq ?s wa4e--default-bookmarks)))))
  (when (member wa4e--query '("-is:archived" "-is:archived is:unread"))
    (when (equal wa4e--query "-is:archived is:unread")
      (setq wa4e--unread-only t))
    (setq wa4e--query wa4e--inbox-query)))

(defun wa4e--plain (value)
  "Make VALUE safe for single-line display, preserving Hebrew letters."
  (string-trim
   (replace-regexp-in-string
    "[[:cntrl:]\u061c\u200e\u200f\u2028-\u202e\u2066-\u2069]+" " "
    (or value ""))))

(defun wa4e--name (chat)
  (let ((name (wa4e--plain (alist-get 'name chat))))
    (if (string-empty-p name) (wa4e--plain (alist-get 'jid chat)) name)))

(defun wa4e--by-jid (jid)
  (cl-find jid wa4e--chats :key (lambda (c) (alist-get 'jid c)) :test #'equal))

(defun wa4e--unread-p (chat)
  (> (or (alist-get 'unread chat) 0) 0))

(defun wa4e--kind (chat)
  "Return the inbox label for CHAT, distinguishing linked groups."
  (cond ((alist-get 'is_community chat) "Community")
        ((alist-get 'is_group chat) "Group")
        ((string-suffix-p "@newsletter" (alist-get 'jid chat)) "Channel")
        ((string-suffix-p "@broadcast" (alist-get 'jid chat)) "Broadcast")
        (t "Direct")))

(defun wa4e--matches-term-p (chat word)
  "Check one positive search WORD against CHAT."
  (pcase word
    ((or "is:direct" "type:direct") (equal (wa4e--kind chat) "Direct"))
    ((or "is:group" "type:group") (equal (wa4e--kind chat) "Group"))
    ((or "is:community" "type:community") (alist-get 'is_community chat))
    ((or "is:channel" "type:channel") (equal (wa4e--kind chat) "Channel"))
    ("today" (let ((ts (or (alist-get 'last_ts chat) 0)))
               (and (> ts 0) (equal (format-time-string "%F" ts)
                                    (format-time-string "%F")))))
    ((pred (string-match "\\`after:\\([0-9]+\\)d\\'"))
     (let ((ts (or (alist-get 'last_ts chat) 0)))
       (and (> ts 0)
            (> ts (- (float-time) (* 86400 (string-to-number (match-string 1 word))))))))
    ("is:unread" (wa4e--unread-p chat))
    ("is:read" (not (wa4e--unread-p chat)))
    ("is:archived" (alist-get 'archived chat))
    ("is:snoozed" (wa4e-snoozed-p (alist-get 'jid chat)))
    ("is:marked" (assoc (alist-get 'jid chat) wa4e--marks))
    ("is:draft" (wa4e-compose-draft-p (alist-get 'jid chat)))
    (_ (string-match-p
        (regexp-quote word)
        (concat (alist-get 'name chat) " " (alist-get 'jid chat) " "
                (alist-get 'community_name chat) " " (alist-get 'last_text chat))))))

(defun wa4e--matches-p (chat terms)
  "Match CHAT against all TERMS and the unread overlay."
  (let ((match (and (or (not wa4e--unread-only) (wa4e--unread-p chat)
                        ;; A watched outgoing message is usually already read.
                        ;; Keep explicit follow-ups visible in Attention.
                        (and wa4e-attention-enabled
                             (wa4e-attention--entry (alist-get 'jid chat))))
                    (or (not (wa4e-snoozed-p (alist-get 'jid chat)))
                        (member "is:snoozed" terms)
                        (member "is:marked" terms) (member "is:draft" terms))))
        (case-fold-search t))
    (while (and match terms)
      (let ((term (pop terms)))
        (setq match
              (if (and (> (length term) 1) (string-prefix-p "-" term))
                  (not (wa4e--matches-term-p chat (substring term 1)))
                (wa4e--matches-term-p chat term)))))
    (and match t)))

(defun wa4e--date (ts)
  (if (and (numberp ts) (> ts 0))
      (let* ((time (seconds-to-time ts))
             (date (format-time-string "%F" time)))
        (format-time-string
         (cond ((equal date (format-time-string "%F")) "%H:%M")
               ((string-prefix-p (format-time-string "%Y-") date) "%e %b")
               (t "%m/%y"))
         time))
    ""))

(defun wa4e--row ()
  (get-text-property (line-beginning-position) 'wa4e-chat))

(defun wa4e--at-header ()
  (or (wa4e--row) (user-error "No conversation here")))

(defun wa4e--goto-chat (jid)
  "Go directly to JID if visible in the current headers buffer."
  (when-let* ((marker (and wa4e--header-index
                           (gethash jid wa4e--header-index))))
    (goto-char marker)
    t))

(defun wa4e--column (text width face)
  "Fit TEXT to WIDTH in FACE, isolating bidirectional text within its field."
  (let* ((styled (propertize text 'face face))
         (pixels (and (display-graphic-p) (string-match-p "[^[:ascii:]]" text)
                      (* width (frame-char-width))))
         (limit (or pixels width))
         (measure (if pixels #'string-pixel-width #'string-width)))
    (when (> (funcall measure styled) limit)
      (if (not pixels)
          (setq styled (truncate-string-to-width styled width nil nil "…"))
        ;; Hebrew fallback fonts and emoji can occupy a different number
        ;; of pixels per cell.  Clip only between complete glyphs.
        (let* ((glyphs (string-glyph-split styled))
               (lo 0) (hi (length glyphs))
               (dots (propertize "…" 'face face)))
          (while (< (1+ lo) hi)
            (let* ((mid (/ (+ lo hi) 2))
                   (trial (concat (mapconcat #'identity (take mid glyphs) "") dots)))
              (if (<= (string-pixel-width trial) limit)
                  (setq lo mid)
                (setq hi mid))))
          (setq styled (concat (mapconcat #'identity (take lo glyphs) "") dots)))))
    (wa4e-bidi-field styled)))

(defun wa4e--row-flag (jid)
  (if wa4e--row-flags (gethash jid wa4e--row-flags)
    (or (and (member jid wa4e--selections) 'selected)
        (cdr (assoc jid wa4e--marks)))))

(defun wa4e--flag-char (mark)
  (pcase mark ('read ?R) ('unread ?U) ('selected ?+) (_ ?\s)))

(defun wa4e--change-flag (jid flag)
  "Change just the flag of JID.  Preserve the row's marker and thumbnail."
  (when-let* ((marker (gethash jid wa4e--header-index)))
    (goto-char marker)
    (subst-char-in-region marker (1+ marker) (char-after marker) (wa4e--flag-char flag) t)
    (put-text-property marker (1+ (line-end-position)) 'wa4e-mark flag)))

(defun wa4e--patch-flags (previous flags)
  "Apply flag-only changes without scanning the whole archive."
  (save-excursion
    (when previous
      (maphash (lambda (jid _)
                 (unless (gethash jid flags) (wa4e--change-flag jid nil)))
               previous))
    (maphash (lambda (jid flag)
               (unless (eq flag (and previous (gethash jid previous)))
                 (wa4e--change-flag jid flag)))
             flags)))

(defun wa4e--insert-row (chat width)
  (let* ((jid (alist-get 'jid chat))
         (unread (wa4e--unread-p chat))
         (title (wa4e--name chat))
         (parent (wa4e--plain (alist-get 'community_name chat)))
         (name (if (or (string-empty-p parent) (equal parent title))
                   title (concat title " · " parent)))
         (draft (wa4e-compose-draft-p jid))
         (mark (wa4e--row-flag jid))
         (kind (wa4e--kind chat))
         (compact (< width 62))
         ;; In a split, reserve space for the name and type. A few
         ;; characters of a clipped message add noise. Keep photos visible.
         (picture (and (> wa4e-preview-width 0) (not draft)
                       (member (alist-get 'last_media_type chat) '("image" "sticker"))))
         (compact-date (min 43 (- width 7)))
         (col (cond (compact (min 26 (- compact-date 8 (length kind))))
                    ((zerop wa4e-preview-width) (min 42 (- width 25)))
                    (t (min 34 (max 26 (/ (- width 26) 2))))))
         (thumbnail (and compact picture (>= col 16)))
         (type-start (+ 7 col))
         (date-start (if compact compact-date (+ type-start 11)))
         (preview-start (+ date-start 8))
         (preview (if compact 0 (min wa4e-preview-width (- width preview-start 1))))
         (snippet (wa4e--plain (alist-get 'last_text chat)))
         (wake (wa4e-snooze-until jid))
         (due (and wa4e-attention-enabled (wa4e-attention-deadline jid)))
         (ts (or due wake (alist-get 'last_ts chat)))
         (time (wa4e--date ts))
         (start (point)))
    (insert (propertize (char-to-string (wa4e--flag-char mark))
                        'face 'wa4e-flag)
            " "
            (propertize (if unread
                            (format "%3s" (if (> (alist-get 'unread chat) 99)
                                              "99+" (alist-get 'unread chat)))
                          "   ") 'face 'wa4e-inbox-accent)
            (if draft (propertize "*" 'face 'wa4e-flag) " ")
            (wa4e--column name (if thumbnail (- col 6) col) (if unread 'bold nil)))
    (when thumbnail
      (insert (propertize " " 'display `(space :align-to ,(- type-start 6)))
              (propertize "Photo" 'face 'wa4e-inbox-preview
                          'wa4e-compact t 'wa4e-preview t)))
    (insert (propertize " " 'display `(space :align-to ,type-start))
            (propertize kind 'face 'wa4e-inbox-preview))
    (unless (string-empty-p time)
      (insert (propertize " " 'display `(space :align-to ,date-start))
              (propertize (format "%6s" (truncate-string-to-width time 6))
                          'wa4e-date ts 'face (if (or due wake) 'wa4e-inbox-accent 'wa4e-inbox-date))))
    (when (and (string-empty-p snippet) (alist-get 'last_media_type chat))
      (setq snippet (concat "[" (wa4e--plain (alist-get 'last_media_type chat)) "]")))
    (when (and (> preview 0) (not (string-empty-p snippet)))
      (insert (propertize " " 'display `(space :align-to ,preview-start))
              (propertize (wa4e--column snippet preview 'wa4e-inbox-preview)
                          'wa4e-preview (not draft))))
    (insert "\n")
    ;; Sharing one mouse-face through every newline highlights the entire
    ;; inbox when the pointer enters any row. Only highlight the current row.
    (add-text-properties start (point)
                         (list 'wa4e-chat chat 'wa4e-jid jid
                               'wa4e-draft draft 'wa4e-mark mark 'wa4e-wake wake 'wa4e-due due
                               'help-echo (string-join
                                           (list name (if (string-empty-p time) ""
                                                        (format-time-string
                                                         (cond (due "Follow up %F %R")
                                                               (wake "Snoozed until %F %R")
                                                               (t "%F %R")) ts))
                                                 (wa4e--plain jid)
                                                 (if (and compact (> wa4e-preview-width 0))
                                                     (truncate-string-to-width snippet 88 nil nil "…")
                                                   "")) "  ")))
    ;; A new conversation inserted just before START moves this marker
    ;; with the existing row.  Row offsets may differ for wide characters.
    (puthash jid (copy-marker start t) wa4e--header-index)))

(defun wa4e--position-indicator ()
  "Move the active chat indicator without modifying header text."
  (if-let* ((marker (gethash wa4e--active-jid wa4e--header-index)))
      (let ((pos (1+ marker)))
        (unless wa4e--header-indicator
          (setq wa4e--header-indicator (make-overlay pos (1+ pos)))
          (overlay-put wa4e--header-indicator 'display
                       (propertize "›" 'face 'wa4e-title)))
        (move-overlay wa4e--header-indicator pos (1+ pos)))
    (when wa4e--header-indicator (delete-overlay wa4e--header-indicator))))

(defun wa4e--empty-text ()
  (cond
   ((equal wa4e--status "Unpaired")
    "Link a phone with L or M-x wa4e-login.\n\n  WhatsApp → Settings → Linked devices → Link a device\n\n  To explore with a simulated account, use M-x wa4e-demo.")
   (wa4e--chats "No matching conversations.  b i  Inbox     s  Search     U  Toggle unread")
   (t (concat wa4e--status "     .  Refresh     ?  Help"))))

(defun wa4e--all-chats ()
  (append (cl-remove-if (lambda (c) (wa4e--by-jid (alist-get 'jid c)))
                        (wa4e-compose-draft-chats))
          wa4e--chats))

(defun wa4e--remove-row (jid marker)
  "Remove JID's line and detach its MARKER."
  (save-excursion
    (goto-char marker)
    (remhash jid wa4e--header-index)
    (set-marker marker nil)
    (delete-region (point) (line-beginning-position 2))))

(defun wa4e--last-key (chat)
  "Identify the latest message, including text-only cache rows without IDs."
  (list (alist-get 'last_id chat) (alist-get 'last_ts chat) (alist-get 'last_text chat)))

(defun wa4e--pending-chat (chat)
  "Show pending state immediately without changing the stored CHAT.
New arrivals supersede the temporary state, even during a large batch."
  (let ((pending (and (cadr wa4e--executing)
                      (gethash (alist-get 'jid chat) (cadr wa4e--executing)))))
    (if (and pending (equal (cdr pending) (wa4e--last-key chat)))
        (let ((updated (copy-alist chat)))
          (setf (alist-get 'unread updated)
                (if (eq (car pending) 'read) 0 (max 1 (or (alist-get 'unread chat) 0))))
          updated)
      chat)))

(defun wa4e--patch-rows (width)
  "Reconcile matching chats at WIDTH, leaving unchanged lines intact."
  (let ((terms (split-string (downcase wa4e--query) nil t))
        (visible (make-hash-table :test #'equal))
        rows)
    (setq wa4e--header-unread 0)
    (dolist (original (wa4e--all-chats))
      (let* ((chat (wa4e--pending-chat original)) (jid (alist-get 'jid chat)))
        (when (and (not (gethash jid visible)) (wa4e--matches-p chat terms))
          (puthash jid chat visible)
          (push chat rows)
          (when (wa4e--unread-p chat) (cl-incf wa4e--header-unread)))))
    (setq rows (nreverse rows))
    (mapc #'delete-overlay wa4e--section-overlays)
    (setq wa4e--section-overlays nil wa4e--section-counts nil)
    (when wa4e-attention-enabled
      (let ((groups (wa4e-attention-groups rows)))
        (setq rows (apply #'append (mapcar #'cdr groups))
              wa4e--section-counts
              (cl-loop for (label . chats) in groups
                       collect (cons (alist-get 'jid (car chats))
                                     (format "%s  %d" label (length chats)))))))
    ;; Remove obsolete or changed lines first.  If one row moves to the
    ;; top, the unaffected lines below it then already have the right order.
    (maphash
     (lambda (jid marker)
       (unless (and (equal (gethash jid visible)
                           (get-text-property marker 'wa4e-chat))
                    (eq (get-text-property marker 'wa4e-mark) (wa4e--row-flag jid))
                    (equal (get-text-property marker 'wa4e-wake) (wa4e-snooze-until jid))
                    (equal (get-text-property marker 'wa4e-due)
                           (and wa4e-attention-enabled (wa4e-attention-deadline jid)))
                    (eq (get-text-property marker 'wa4e-draft)
                        (wa4e-compose-draft-p jid)))
         (wa4e--remove-row jid marker)))
     wa4e--header-index)
    (goto-char (point-min))
    (dolist (chat rows)
      (let* ((jid (alist-get 'jid chat))
             (marker (gethash jid wa4e--header-index)))
        (if (and marker (= marker (point)))
            (forward-line 1)
          ;; A pure reorder is also possible, e.g. a newly pinned chat.
          (when marker (wa4e--remove-row jid marker))
          (wa4e--insert-row chat width))))
    ;; A display-only heading keeps a real conversation on every line for
    ;; navigation, selection, marks, image previews and window restoration.
    (dolist (section wa4e--section-counts)
      (when-let* ((pos (gethash (car section) wa4e--header-index)))
        (let ((overlay (make-overlay pos (1+ pos))))
          (overlay-put overlay 'before-string
                       (propertize (concat "  " (cdr section) "\n") 'face 'wa4e-title))
          (push overlay wa4e--section-overlays))))))

(defun wa4e--update-rows (width reset)
  "Keep selection and visible window starts by JID unless RESET."
  (let* ((day (format-time-string "%F"))
         (wa4e--row-flags (make-hash-table :test #'equal))
         ;; Each bridge response replaces the previous immutable chat list.
         ;; Only a marked-chat query needs to re-evaluate membership on a mark.
         (inputs (list wa4e--chats wa4e--query wa4e--unread-only wa4e-snooze-version
                       (and wa4e-attention-enabled wa4e-attention-version)
                       (when (string-match-p "after:" wa4e--query) (floor (float-time)))
                       (when (string-match-p "is:marked" wa4e--query) (copy-tree wa4e--marks))
                       wa4e--executing (and (cadr wa4e--executing)
                                            (hash-table-count (cadr wa4e--executing)))
                       (wa4e-compose-draft-chats)))
         (rebuild (or (not (equal width wa4e--headers-width))
                      (not (equal wa4e-preview-width wa4e--header-preview-width))
                      (not (equal day wa4e--header-day)))))
    (dolist (mark wa4e--marks) (puthash (car mark) (cdr mark) wa4e--row-flags))
    (dolist (jid wa4e--selections) (puthash jid 'selected wa4e--row-flags))
    (if (and (not rebuild) (equal inputs wa4e--header-inputs))
        (wa4e--patch-flags wa4e--header-flags wa4e--row-flags)
      (let ((jid (alist-get 'jid (wa4e--row)))
            (line (line-number-at-pos))
            (starts (unless reset
                      (mapcar (lambda (win)
                                (cons win (get-text-property (window-start win)
                                                             'wa4e-jid)))
                              (get-buffer-window-list nil nil t)))))
        (when (or rebuild wa4e--header-empty)
          (erase-buffer)
          (setq wa4e--header-index (make-hash-table :test #'equal)
                wa4e--header-empty nil))
        (wa4e--patch-rows width)
        (setq wa4e--headers-width width wa4e--header-day day
              wa4e--header-preview-width wa4e-preview-width)
        (unless (wa4e--goto-chat jid)
          (goto-char (point-min))
          (forward-line (max 0 (1- (min line (hash-table-count wa4e--header-index))))))
        (dolist (entry starts)
          (when-let* ((marker (gethash (cdr entry) wa4e--header-index)))
            (set-window-start (car entry) marker t)))))
    ;; Keep the current list identity even if a refresh returned equal data.
    (setq wa4e--header-inputs inputs wa4e--header-flags wa4e--row-flags)
    (when (zerop (hash-table-count wa4e--header-index))
      (let ((text (wa4e--empty-text)))
        (unless (equal text wa4e--header-empty)
          (erase-buffer)
          (insert "\n  " text "\n")
          (setq wa4e--header-empty text)
          (goto-char (point-min)))))
    (when reset (goto-char (point-min)))
    (wa4e--position-indicator)))

(defun wa4e--inbox-style ()
  "Apply inbox-only spacing and selection colors to the current buffer."
  (wa4e-bidi-setup)
  (setq-local line-spacing 0
              hl-line-face 'wa4e-inbox-selection
              header-line-format '((:eval wa4e--headline)))
  (face-remap-set-base 'header-line 'wa4e-inbox-bar)
  (when (overlayp hl-line-overlay)
    (overlay-put hl-line-overlay 'face hl-line-face)))

(add-hook 'wa4e-headers-mode-hook #'wa4e--inbox-style)

(defun wa4e--refresh-inbox-style ()
  "Repaint an existing inbox without fetching or resetting its selection."
  (when (buffer-live-p wa4e--headers)
    (with-current-buffer wa4e--headers
      (wa4e--inbox-style)
      (setq wa4e--headers-width nil)
      (wa4e--render-headers))))

(defun wa4e--render-headers (&optional reset)
  "Update the inbox, optionally resetting the cursor."
  (wa4e-metrics-time 'inbox (wa4e--draw-headers reset)))

(defun wa4e--draw-headers (&optional reset)
  "Redisplay matching chats.  Preserve the selected JID unless RESET."
  (when (buffer-live-p wa4e--headers)
    (with-current-buffer wa4e--headers
      (let* ((inhibit-read-only t)
             (win (get-buffer-window (current-buffer) t))
             (width (max 30 (if win (window-body-width win) 80)))
             (label (or (cadr (cl-find wa4e--query wa4e-bookmarks
                                       :key #'caddr :test #'equal))
                        (wa4e--plain wa4e--query)))
             (compact (< width 72)))
        (wa4e--update-rows width reset)
        (let ((count (hash-table-count wa4e--header-index))
              (unread wa4e--header-unread))
          (setq wa4e--headline
                (concat (propertize (cond (wa4e-bridge-fixture "  WA DEMO   ")
                                          (compact "  WA  ") (t "  WhatsApp    "))
                                    'face 'wa4e-inbox-accent)
                        (when wa4e-attention-enabled
                          (propertize (if wa4e-attention--error "Attention (stale) · " "Attention · ")
                                      'face 'wa4e-title))
                        (propertize (truncate-string-to-width label (max 8 (/ width 4)) nil nil "…")
                                    'face 'bold)
                        (if wa4e--unread-only " / Unread" "")
                        (cond ((and wa4e-attention-enabled (> width 110))
                               (concat "   " (mapconcat #'cdr wa4e--section-counts " · ")))
                              ((or wa4e--unread-only (equal label "Unread"))
                               (format "   %d %s" count (if (= count 1) "chat" "chats")))
                              ((or compact (= count unread)) (format "   %d unread" unread))
                              (t (format "   %d %s   ·   %d unread" count
                                         (if (= count 1) "chat" "chats") unread)))
                        (when wa4e--selections
                          (format " · %d selected" (length wa4e--selections)))
                        (when wa4e--marks
                          (propertize (format (if wa4e--executing " · %d pending" " · %d marked")
                                              (length wa4e--marks))
                                      'face 'wa4e-flag))
                        "    " wa4e--status))
          (let ((room (- width (string-width wa4e--headline) 2)))
            (setq wa4e--headline
                  (concat wa4e--headline
                          (cl-find-if (lambda (hint) (<= (string-width hint) room))
                                      '("      b Bookmarks    . Refresh    ? Keys"
                                        "    b Bookmarks    ? Keys" "    ? Keys"))))))
        (when win (set-window-point win (point)))
        (when (and win (eq win (selected-window)) hl-line-mode)
          (hl-line-highlight))
        (set-buffer-modified-p nil)
        (force-mode-line-update)
        (when (fboundp 'wa4e-reader-schedule-previews)
          (wa4e-reader-schedule-previews))))))

(defun wa4e-search (query)
  "Filter chat headers by QUERY.  Words match name, ID or last text.
Use today, after:2d, is:unread, is:read, is:direct, is:group, is:community,
is:channel, is:snoozed, is:draft, is:marked or is:archived.
Prefix - to exclude a term."
  (interactive (list (read-string "Chat query: " wa4e--query t)))
  (setq wa4e--query query wa4e--unread-only nil)
  (wa4e--render-headers t))

(defun wa4e-bookmark-jump (&optional edit)
  "Jump to a saved search.  With EDIT, change its query for this use."
  (interactive)
  (let* ((keys (mapcar #'car wa4e-bookmarks))
         (prompt (mapconcat (lambda (b) (format "%c %s" (car b) (cadr b)))
                            wa4e-bookmarks "   ")))
    (unless keys (user-error "No bookmarks configured"))
    (let* ((key (read-char-choice (concat prompt "  ") keys))
           (query (caddr (assq key wa4e-bookmarks))))
      (cond (edit (wa4e-search (read-string "Edit filter: " query)))
            ((and (eq key ?u) (equal query "is:unread")) (wa4e-toggle-unread))
            (t
             (when (member query '("" "is:snoozed")) (setq wa4e--unread-only nil))
             (setq wa4e--query query)
             (wa4e--render-headers t))))))

(defun wa4e-bookmark-edit ()
  "Edit a bookmarked query before applying it."
  (interactive) (wa4e-bookmark-jump t))

(defun wa4e-toggle-unread ()
  "Toggle an unread-only filter on the current search."
  (interactive)
  (setq wa4e--unread-only (not wa4e--unread-only))
  (wa4e--render-headers))

(defun wa4e--mark (action)
  (when wa4e--executing (user-error "Wait for the pending marks to finish"))
  (let ((jid (alist-get 'jid (wa4e--at-header))))
    (when (and action (not (wa4e--by-jid jid)))
      (user-error "No stored messages to mark"))
    (setq wa4e--selections (delete jid wa4e--selections))
    (setf (alist-get jid wa4e--marks nil t #'equal) action)
    (when (and action (not (eobp)) (< (1+ (line-end-position)) (point-max)))
      (forward-line 1))
    (wa4e--render-headers)))

(defun wa4e-mark-read ()
  "Stage a read mark for the conversation at point."
  (interactive) (wa4e--mark 'read))

(defun wa4e-mark-unread ()
  "Stage an unread mark for the conversation at point."
  (interactive) (wa4e--mark 'unread))

(defun wa4e-unmark ()
  "Remove the mark at point."
  (interactive) (wa4e--mark nil))

(defun wa4e-unmark-all ()
  "Remove all marks, including those outside the current search."
  (interactive)
  (when wa4e--executing (user-error "Wait for the pending marks to finish"))
  (setq wa4e--marks nil wa4e--selections nil)
  (wa4e--render-headers))

(defun wa4e--interrupt-marks ()
  "Stop an active batch and preserve unconfirmed marks for review."
  (when wa4e--executing
    (setq wa4e--executing nil)
    (wa4e--render-headers)
    (message "WA · Connection changed. Check unconfirmed marks before retrying")))

(defun wa4e--marks-read-only-p ()
  "Return non-nil if the cache connection currently forbids writes."
  (and (wa4e-bridge-wacli-p) (not wa4e--can-write)))

(defun wa4e--batch-live-p (batch)
  "Check that BATCH still belongs to the same connected session."
  (and (eq batch wa4e--executing)
       (or (and wa4e--connected (wa4e-bridge-live-p)
                (not (wa4e--marks-read-only-p))
                (eq (car batch) (wa4e-bridge-session)))
           (progn (wa4e--interrupt-marks) nil))))

(defun wa4e--ack-mark (mark)
  "Remove a confirmed MARK and protect explicit unread from auto-read."
  (let ((jid (car mark)))
    (setf (alist-get jid wa4e--marks nil t #'equal) nil)
    (when (and (eq (cdr mark) 'unread) (equal jid wa4e--active-jid))
      (setq wa4e--last-read (cons jid (alist-get 'id (car (last wa4e--messages))))))))

(defconst wa4e--mark-limit 12 "Maximum marks per wacli request.")

(defun wa4e--apply-chunk (batch remaining failures)
  "Submit one chunk of REMAINING for BATCH.  Never replay uncertain writes."
  (let* ((chunk (seq-take remaining wa4e--mark-limit))
         (rest (nthcdr (length chunk) remaining))
         (marks (cl-loop for (jid . action) in chunk
                         collect `((jid . ,jid) (read . ,(if (eq action 'read) t :false))))))
    (wa4e-bridge-call
     "chat.mark_batch" `((marks . ,(vconcat marks)))
     (lambda (reply)
       (when (wa4e--batch-live-p batch)
         (let ((results (and (listp reply) (alist-get 'results reply))))
           (if (not (and (proper-list-p results) (= (length results) (length chunk))
                         (cl-every (lambda (mark row)
                                     (and (listp row) (equal (car mark) (alist-get 'jid row))))
                                   chunk results)))
               (wa4e--interrupt-marks)
             (cl-mapc (lambda (mark row)
                        (if (and (eq t (alist-get 'ok row)) (not (alist-get 'error row)))
                            (wa4e--ack-mark mark)
                          (remhash (car mark) (cadr batch))
                          (push (or (alist-get 'error row) "Unconfirmed mark") failures)))
                      chunk results)
             (when rest (wa4e--render-headers))
             (wa4e--apply-marks batch rest failures)))))
     (lambda (reason)
       (when (wa4e--batch-live-p batch)
         (wa4e--interrupt-marks)
         (message "WA · %s. Review remaining marks before retrying" (wa4e--plain reason)))))))

(defun wa4e--apply-marks (batch remaining failures)
  "Apply REMAINING in BATCH.  Keep FAILURES for review."
  (cond
   ((not (wa4e--batch-live-p batch)) nil)
   ((null remaining)
    ;; The cache delta follows the acknowledgement. Keep confirmed changes
    ;; visible until that delta arrives, without masking newer messages.
    (when (and (wa4e-bridge-wacli-p) (cadr batch))
      (setq wa4e--chats (mapcar #'wa4e--pending-chat wa4e--chats)))
    (setq wa4e--executing nil)
    (wa4e--render-headers)
    ;; wacli syncs once per chunk. A second full refresh would reload
    ;; the conversation, even when only inbox counters changed.
    (unless (wa4e-bridge-wacli-p) (wa4e-refresh))
    (if failures
        (message "WA · %d marks failed. First error: %s"
                 (length failures) (wa4e--plain (car (last failures))))
      (message "WA · Marks applied")))
   ((and (wa4e-bridge-wacli-p) (> (or (nth 2 batch) 0) 1))
    (wa4e--apply-chunk batch remaining failures))
   (t
    (pcase-let ((`((,jid . ,action) . ,rest) remaining))
      (wa4e-bridge-call
       (if (eq action 'read) "chat.read" "chat.unread") `((jid . ,jid))
       (lambda (_)
         (when (wa4e--batch-live-p batch)
           (wa4e--ack-mark (car remaining))
           (wa4e--apply-marks batch rest failures)))
       (lambda (err)
         (when (cadr batch) (remhash jid (cadr batch)))
         (wa4e--apply-marks batch rest (cons err failures))))))))

(defun wa4e--confirm-marks (marks)
  "Offer a summary of marks when confirmation has been requested."
  (let* ((read-count (cl-count 'read marks :key #'cdr))
         (count (length marks))
         (terms (split-string (downcase wa4e--query) nil t))
         (hidden (cl-count-if-not
                  (lambda (mark)
                    (let ((chat (wa4e--by-jid (car mark))))
                      (and chat (wa4e--matches-p chat terms))))
                  marks)))
    (yes-or-no-p
     (format "Apply %d read, %d unread (%d hidden)%s? "
             read-count (- count read-count) hidden
             (if wa4e-bridge-fixture " in demo"
               " on WhatsApp (can show you online and send read receipts)")))))

(defun wa4e-execute-marks ()
  "Apply all pending read/unread marks, including hidden marks."
  (interactive)
  (wa4e--execute (copy-tree wa4e--marks)))

(defun wa4e--execute (marks &optional selected)
  "Apply MARKS, replacing only SELECTED targets for an explicit bulk action."
  (unless marks (user-error "No marks to execute"))
  (unless wa4e--connected (user-error "Reconnect before applying marks"))
  (when (wa4e--marks-read-only-p) (user-error "The current connection is read-only"))
  (when wa4e--executing (user-error "Marks are already being applied"))
  (let ((session (wa4e-bridge-session)))
    (when (or (not wa4e-confirm-marks) (wa4e--confirm-marks marks))
      (unless (and wa4e--connected (not (wa4e--marks-read-only-p))
                   (eq session (wa4e-bridge-session)))
        (user-error "Session changed. Review your marks"))
      ;; A fresh token keeps late responses from a previous batch harmless,
      ;; even when the local bridge process survives a remote reconnect.
      (let ((pending (make-hash-table :test #'equal)))
        (dolist (mark marks) (puthash (car mark) (list (cdr mark)) pending))
        (dolist (chat wa4e--chats)
          (when-let* ((item (gethash (alist-get 'jid chat) pending)))
            (setcdr item (wa4e--last-key chat))))
        (when selected
          (setq wa4e--selections nil
                wa4e--marks (append (copy-tree marks)
                                    (cl-remove-if (lambda (m) (gethash (car m) pending))
                                                  wa4e--marks))))
        (setq wa4e--executing (list session pending (length marks)))
        (wa4e--render-headers)
        (wa4e--apply-marks wa4e--executing marks nil)))))

(defun wa4e-toggle-selection ()
  "Toggle the current chat for a bulk action and advance."
  (interactive)
  (when wa4e--executing (user-error "Wait for the pending marks to finish"))
  (let ((jid (alist-get 'jid (wa4e--at-header))))
    (unless (wa4e--by-jid jid) (user-error "No stored messages to mark"))
    (if (member jid wa4e--selections)
        (setq wa4e--selections (delete jid wa4e--selections))
      (push jid wa4e--selections))
    (when (< (1+ (line-end-position)) (point-max)) (forward-line 1))
    (wa4e--render-headers)))

(defun wa4e-toggle-visible-selections ()
  "Select or clear stored chats in the filtered inbox."
  (interactive)
  (when wa4e--executing (user-error "Wait for the pending marks to finish"))
  (let* ((visible (cl-loop for chat in wa4e--chats for jid = (alist-get 'jid chat)
                           when (gethash jid wa4e--header-index) collect jid))
         (other (cl-remove-if (lambda (jid) (gethash jid wa4e--header-index))
                              wa4e--selections)))
    (unless visible (user-error "No chats to select"))
    (setq wa4e--selections
          (if (= (length wa4e--selections) (+ (length visible) (length other)))
              other (append visible other)))
    (wa4e--render-headers)
    (message "WA · %d selected. X for bulk actions" (length wa4e--selections))))

(defun wa4e-bulk-action ()
  "Apply a read, unread or local snooze action to selected chats only."
  (interactive)
  (when wa4e--executing (user-error "Wait for the pending marks to finish"))
  (unless wa4e--selections (user-error "Use m m or T to select chats first"))
  (let* ((targets (copy-sequence wa4e--selections))
         (session (wa4e-bridge-session))
         (key (read-char-choice
               (format "%d selected (%d hidden)  [i] read  [u] unread  [z] snooze  [Z] wake  "
                       (length targets)
                       (cl-count-if-not (lambda (id) (gethash id wa4e--header-index)) targets))
               '(?i ?r ?u ?z ?Z))))
    (unless (eq session (wa4e-bridge-session)) (user-error "Session changed"))
    (if (memq key '(?z ?Z))
        (progn
          (if (eq key ?z) (wa4e-snooze targets) (wa4e-snooze--set targets nil))
          (setq wa4e--selections nil)
          (wa4e--render-headers))
      (wa4e--execute (mapcar (lambda (id) (cons id (if (eq key ?u) 'unread 'read)))
                             targets) t))))

(provide 'wa4e-headers)
;;; wa4e-headers.el ends here
