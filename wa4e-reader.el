;;; wa4e-reader.el --- WhatsApp conversations and attachments  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:

;; Render chronological messages as searchable text.  Use the wire IDs
;; rather than line numbers to keep one's place as history arrives.

;;; Code:

(require 'browse-url)
(require 'button)
(require 'cl-lib)
(require 'image)
(require 'face-remap)
(require 'subr-x)
(require 'wa4e-bridge)
(require 'wa4e-bidi)
(require 'wa4e-threads)
(require 'wa4e-metrics)

;; A source reload keeps the previous defcustom value. Migrate the original
;; fixed margin once, leaving saved and customized widths alone.
(when (and (featurep 'wa4e-reader)
           (not (boundp 'wa4e-reader--full-width-default))
           (equal (bound-and-true-p wa4e-reader-width) 94)
           (not (get 'wa4e-reader-width 'saved-value))
           (not (get 'wa4e-reader-width 'customized-value))
           (not (get 'wa4e-reader-width 'theme-value)))
  (set-default 'wa4e-reader-width nil))
(defvar wa4e-reader--full-width-default t)

(defcustom wa4e-reader-width nil
  "Maximum conversation width, or nil to use the whole window."
  :type '(choice (const :tag "Full width" nil) natnum) :group 'wa4e)

(defvar-local wa4e-reader--width 90)
(defvar-local wa4e-reader--layouts nil
  "Mixed-language line layouts for the current page only.")
(defvar-local wa4e-reader--layout-key nil)
(defvar wa4e-reader--prior-layouts nil)

(defcustom wa4e-auto-preview-images t
  "Display visible images in graphical frames.
With t, also display small inbox thumbnails.  With `reader', fetch only
images in the open chat.  With nil, fetch only on explicit request.
This saves attachments in the same private local cache as manual downloads."
  :type '(choice (const :tag "Inbox and reader" t)
                 (const :tag "Reader only" reader)
                 (const :tag "Manual only" nil))
  :group 'wa4e)

(defvar wa4e--reader)
(defvar wa4e--headers)
(defvar wa4e--history-id)
(declare-function wa4e--fetch-page "wa4e" (&optional how))
(declare-function wa4e-follow-quote "wa4e" ())
(defvar wa4e-reader--preview-timer nil)
(defvar wa4e-reader--preview-busy nil)
(defvar wa4e-reader--preview-misses nil)
(defvar wa4e-reader--preview-context nil)
(defvar wa4e-reader--resizer nil "The single active thumbnail process, if any.")
(defconst wa4e-reader--sips
  (and (eq system-type 'darwin) (file-executable-p "/usr/bin/sips") "/usr/bin/sips"))
(defvar wa4e-reader--displayed nil "Image specs previously visible in wa4e windows.")
(declare-function image-flush "image.c" (spec &optional frame))

(defface wa4e-reader-day
  '((t (:inherit font-lock-comment-face :weight bold)))
  "A change of date in a conversation."
  :group 'wa4e)

(defface wa4e-reader-sender
  '((t (:inherit font-lock-function-name-face :weight bold)))
  "The author of an incoming message."
  :group 'wa4e)

(defface wa4e-reader-self
  '((t (:inherit success :weight bold)))
  "The author of an outgoing message."
  :group 'wa4e)

(defface wa4e-reader-quote
  '((t (:inherit shadow :slant italic)))
  "A short preview of the message being answered."
  :group 'wa4e)

(defvar-local wa4e-reader--rows nil
  "Newest first list of (ID POSITION MESSAGE) for the rendered chat.")

(defvar-local wa4e-reader--previews nil
  "Alist of previewed message IDs and image specs in this chat.")

(defvar-local wa4e-reader--hidden nil
  "Message IDs the user has explicitly hidden in this chat.")

(defun wa4e-reader--label (text)
  "Keep TEXT on one line and remove direction overrides in labels."
  (string-trim
   (replace-regexp-in-string
    "[[:cntrl:]\u061c\u200e\u200f\u2028-\u202e\u2066-\u2069]+"
    " " (substring-no-properties (or text "")))))

(defun wa4e-reader--sender (msg)
  "Return the sender label for MSG."
  (if (alist-get 'from_me msg) "You"
    (cl-find-if-not #'string-empty-p
                    (list (wa4e-reader--label (alist-get 'sender_name msg))
                          (wa4e-reader--label (alist-get 'sender msg))
                          "Unknown"))))

(defun wa4e-reader--quote (msg)
  "Give a one-line preview of the message quoted by MSG."
  (let* ((who (wa4e-reader--label (alist-get 'quoted_sender msg)))
         (text (wa4e-reader--label (alist-get 'quoted_text msg)))
         (kind (alist-get 'quoted_media_type msg))
         (file (wa4e-reader--label (alist-get 'quoted_filename msg)))
         (name (truncate-string-to-width (if (equal who "me") "You" who)
                                         (min 28 (/ wa4e-reader--width 3)) nil nil "…"))
         (excerpt (cond ((not (string-empty-p text)) text)
                        (kind (format "[%s]" (string-trim (concat kind " " file))))
                        (t "Original message unavailable")))
         (room (max 4 (- wa4e-reader--width 6 (string-width name)))))
    (concat (unless (string-empty-p name) (concat (wa4e-bidi-label name) " · "))
            (wa4e-bidi-label (truncate-string-to-width excerpt room nil nil "…")))))

(defun wa4e-reader--waveform (levels)
  "Show peak voice LEVELS in at most 12 columns, including quiet notes."
  (when levels
    (let* ((n (length levels))
           (width (min 12 n))
           (peaks (make-vector width 0)))
      (cl-loop for level in levels for i from 0
               for bucket = (/ (* i width) n)
               do (aset peaks bucket (max (aref peaks bucket) level)))
      (let ((top (max 1 (apply #'max (append peaks nil)))))
        (concat " " (mapcar (lambda (p) (+ ?▁ (/ (* p 7) top))) peaks))))))

(defun wa4e-reader--tag (msg)
  "Describe MSG's attachment without reading any file."
  (let ((seconds (or (alist-get 'seconds msg) 0))
        (kind (alist-get 'media_type msg))
        (name (wa4e-reader--label (alist-get 'filename msg))))
    (concat "[" kind
            (unless (or (string-empty-p name) (equal kind "voice"))
              (concat " " (truncate-string-to-width name 72 nil nil "…")))
            (when (> seconds 0) (format " %d:%02d" (/ seconds 60) (% seconds 60)))
            (when (equal kind "voice") (wa4e-reader--waveform (alist-get 'waveform msg)))
            (if (alist-get 'cached msg) " ✓]" " ↓]"))))

(defun wa4e-reader--layout-text (text)
  "Reuse mixed-script wrapping across redraws at the same width."
  (if (not (string-match-p "[\u0590-\u08ff]" text))
      (substring-no-properties text)
    (or (and wa4e-reader--layouts (gethash text wa4e-reader--layouts))
        (let ((laid-out (or (and wa4e-reader--prior-layouts
                                 (gethash text wa4e-reader--prior-layouts))
                            (wa4e-bidi-message (substring-no-properties text)
                                               wa4e-reader--width))))
          (when wa4e-reader--layouts (puthash text laid-out wa4e-reader--layouts))
          laid-out))))

(defun wa4e-reader--body (text)
  "Insert TEXT with independent line directions and highlight complete links."
  (let ((start (point)))
    (insert (wa4e-reader--layout-text text) "\n")
    (save-excursion
      (goto-char start)
      (while (re-search-forward "https?://[^[:space:][:cntrl:]<>\"\u202a-\u202e\u2066-\u2069]+" nil t)
        (let* ((beg (match-beginning 0))
               (url (string-trim-right (match-string-no-properties 0) "[.,!?;:']+")))
          (when (and (string-suffix-p ")" url)
                     (> (cl-count ?\) url) (cl-count ?\( url)))
            (setq url (substring url 0 -1)))
          (make-text-button beg (+ beg (length url))
                            'face 'link 'wa4e-url url 'follow-link t
                            'action #'wa4e-reader--button
                            'help-echo url))))))

(defun wa4e-reader--button (button)
  "Open BUTTON using the same action as the keyboard command."
  (goto-char (button-start button))
  (wa4e-reader-open))

(defun wa4e-reader--insert (msg)
  "Insert MSG at the end of the buffer."
  (let* ((start (point))
         (id (alist-get 'id msg))
         (depth (and wa4e-threads--depths (gethash id wa4e-threads--depths)))
         (indent (and depth (make-string (* 2 (min depth 5)) ?\s)))
         (prefix (if indent (concat indent "  ") "  "))
         (sender (wa4e-bidi-label (wa4e-reader--sender msg)))
         (body (or (alist-get 'text msg) ""))
         (preview (cdr (assoc id wa4e-reader--previews))))
    ;; Motion lands on the name itself, past any opening direction marker.
    (push (list id (if (get-text-property 0 'wa4e-layout sender) (1+ start) start)
                msg) wa4e-reader--rows)
    (insert (propertize sender
                        'face (if (alist-get 'from_me msg)
                                  'wa4e-reader-self 'wa4e-reader-sender))
            (propertize (concat (format-time-string "   %H:%M" (alist-get 'ts msg))
                                (when (alist-get 'edited msg) "   edited"))
                        'face 'shadow)
            "\n")
    (when indent (put-text-property start (point) 'line-prefix indent))
    (let ((content (point)))
      (when (alist-get 'quoted_id msg)
        (insert "│ " (wa4e-reader--quote msg))
        (make-text-button content (point)
                          'face 'wa4e-reader-quote 'follow-link t
                          'wa4e-quoted-id (alist-get 'quoted_id msg)
                          'action #'wa4e-reader--button
                          'help-echo "Jump to the original message")
        (insert "\n"))
      (when (alist-get 'media_type msg)
        (let ((beg (point)))
          (insert (wa4e-reader--tag msg))
          (make-text-button beg (point)
                            'face 'link 'display preview 'follow-link t
                            'wa4e-preview t
                            'action #'wa4e-reader--button
                            'help-echo "Open this attachment")
          (insert "\n")))
      (unless (string-empty-p body) (wa4e-reader--body body))
      (add-text-properties content (point) (list 'line-prefix prefix 'wrap-prefix prefix)))
    (insert (propertize "\n" 'face '(:height 0.5)))
    (put-text-property start (point) 'wa4e-message msg)))

(defun wa4e-reader-message ()
  "Return the bridge message at point, or nil on a date separator."
  (get-text-property (if (and (eobp) (not (bobp))) (1- (point)) (point))
                     'wa4e-message))

(defun wa4e-reader-goto-message (id)
  "Go to the header of message ID, returning nil if it is absent."
  (when-let* ((row (assoc id wa4e-reader--rows)))
    (goto-char (cadr row))))

(defun wa4e-reader--range ()
  "Return the complete message at point, excluding its trailing spacer."
  (when-let* ((msg (wa4e-reader-message))
              (pos (min (point) (1- (point-max)))))
    (cons (or (previous-single-property-change (1+ pos) 'wa4e-message) (point-min))
          (1- (next-single-property-change pos 'wa4e-message nil (point-max))))))

(defun wa4e-reader-heading-range ()
  "Highlight just the sender and time of the current message."
  (when-let* ((range (wa4e-reader--range)))
    (save-excursion
      (goto-char (car range))
      (cons (point) (1+ (line-end-position))))))

(defun wa4e-reader-mark-message ()
  "Select the current message for copying."
  (interactive)
  (let ((range (or (wa4e-reader--range) (user-error "Select a message first"))))
    (goto-char (car range))
    (push-mark (cdr range) t t)))

(defun wa4e-reader-copy-message ()
  "Copy the original message text without visual wrapping or sender labels."
  (interactive)
  (let* ((msg (wa4e-reader-message))
         (body (or (alist-get 'text msg) "")))
    (when (string-empty-p body) (user-error "This message has no text"))
    (kill-new (substring-no-properties body))
    (message "WA · Message copied")))

(defun wa4e-reader-reveal ()
  "Make space for the body if moving near the bottom of the reader."
  (when (eq (current-buffer) (window-buffer (selected-window)))
    (when-let* ((range (wa4e-reader--range)))
      (unless (and (pos-visible-in-window-p (car range))
                   (pos-visible-in-window-p (1- (cdr range))))
        (recenter (min 3 (/ (window-body-height) 5)))))))

(defun wa4e-reader-first ()
  "Go to the oldest loaded message, skipping the date separator."
  (interactive)
  (unless wa4e-reader--rows (user-error "No messages loaded"))
  (goto-char (cadr (car (last wa4e-reader--rows))))
  (wa4e-reader-reveal))

(defun wa4e-reader--anchor (pos)
  "Return the message ID and relative offset of POS."
  (when-let* ((row (or (assoc (alist-get 'id (get-text-property pos 'wa4e-message))
                             wa4e-reader--rows)
                      (cl-find-if (lambda (r) (<= (cadr r) pos)) wa4e-reader--rows)
                      (car (last wa4e-reader--rows)))))
    (cons (car row) (- pos (cadr row)))))

(defun wa4e-reader--resolve (anchor &optional followed-id)
  "Restore ANCHOR, following arrivals if it was on FOLLOWED-ID."
  (when-let* ((row (assoc (car anchor) wa4e-reader--rows))
              (pos (cadr row)))
    (if (and (equal followed-id (car anchor))
             (>= (cdr anchor) 0)
             (not (equal followed-id (caar wa4e-reader--rows))))
        (cadar wa4e-reader--rows)
      ;; An edit may have shortened the message.  Do not land on a
      ;; different message before the next reply command.
      (max (point-min)
           (min (+ pos (cdr anchor))
                (1- (next-single-property-change pos 'wa4e-message nil (point-max))))))))

(defun wa4e-reader--layout (win)
  "Limit the line length in WIN and return the usable body width."
  (let* ((margins (window-margins win))
         (available (+ (window-body-width win) (or (cdr margins) 0)))
         (width (if wa4e-reader-width (min available (max 28 wa4e-reader-width))
                  available))
         (right (- available width)))
    (unless (= right (or (cdr margins) 0))
      (set-window-margins win (car margins) right))
    (max 8 (- width 4))))

(defun wa4e-reader--resize (win)
  "Reflow locally when WIN's text width changes, retaining the selected message."
  (when (window-live-p win)
    (with-current-buffer (window-buffer win)
      ;; The same reader may appear on multiple frames. Render uses the
      ;; narrowest width, so comparing just the wider one can redraw forever.
      (when (and (derived-mode-p 'wa4e-view-mode) wa4e-reader--rows
                 (/= (apply #'min (mapcar #'wa4e-reader--layout
                                         (get-buffer-window-list nil nil t)))
                     wa4e-reader--width))
        (wa4e-reader--redraw)))))

(defun wa4e-reader--patch (messages reuse)
  "Splice changes into the reader, reusing rows in order when REUSE is set.
Old positions include the date heading.  Track offsets as text changes,
without retaining markers, strings or images from evicted messages."
  (let ((old (make-hash-table :test #'equal))
        (start (point-min)) (delta 0) day pending)
    (when reuse
      (dolist (row (reverse wa4e-reader--rows))
        (let* ((msg (nth 2 row))
               (date (format-time-string "%a, %d %b %Y" (alist-get 'ts msg)))
               (end (next-single-property-change (cadr row) 'wa4e-message nil (point-max))))
          (puthash (car row) (list msg start (- (cadr row) start) end
                                   (unless (equal day date) date)) old)
          (setq start end day date))))
    (setq wa4e-reader--rows nil day nil start (point-min))
    (goto-char (point-min))
    (cl-labels
        ((replace-gap
          (stop)
          (let ((end (+ stop delta)))
            (unless (= (point) end) (delete-region (point) end))
            ;; A link scan or a prefix property must never reach the next row.
            (when pending
              (save-restriction
                (narrow-to-region (point) (point))
                (dolist (entry (nreverse pending))
                  (when (car entry)
                    (insert (propertize (car entry) 'face 'wa4e-reader-day) "\n\n"))
                  (cl-incf wa4e-metrics--drawn)
                  (wa4e-reader--insert (cdr entry))))
              (setq pending nil))
            (setq delta (- (point) stop)))))
      (when wa4e-threads--anchor
        (erase-buffer)
        (insert (propertize (format "Thread · %d loaded · TAB for all\n\n" (length messages))
                            'face 'wa4e-reader-day)))
      (dolist (msg messages)
        (let* ((date (format-time-string "%a, %d %b %Y" (alist-get 'ts msg)))
               (heading (unless (equal day date) date))
               (id (alist-get 'id msg))
               (row (gethash id old)))
          (setq day date)
          (if (not (and row (>= (nth 1 row) start) (equal (car row) msg)
                        (equal heading (nth 4 row))))
              (push (cons heading msg) pending)
            (replace-gap (nth 1 row))
            (cl-incf wa4e-metrics--reused)
            (push (list id (+ (point) (nth 2 row)) (car row)) wa4e-reader--rows)
            (when-let* ((body (alist-get 'text msg))
                        (layout (gethash body wa4e-reader--prior-layouts)))
              (puthash body layout wa4e-reader--layouts))
            (setq start (nth 3 row))
            (goto-char (+ start delta)))))
      (replace-gap (- (point-max) delta))
      (unless messages (insert (propertize "No messages yet.\n" 'face 'shadow))))))

(defun wa4e-reader-render (messages &optional keep-position)
  "Display MESSAGES, optionally keeping the current position by message ID."
  (wa4e-metrics-time 'reader
    (wa4e-reader--render messages keep-position)))

(defun wa4e-reader--render (messages keep-position)
  "Render MESSAGES, oldest first, placing point on the newest header.
With KEEP-POSITION, preserve point and scroll by message ID.  Follow
arrivals only when point was already on the newest message."
  (let* ((inhibit-read-only t)
         (wa4e-reader--prior-layouts nil)
         (same-chat (equal (alist-get 'chat_jid (caddar wa4e-reader--rows))
                           (alist-get 'chat_jid (car messages))))
         (keep (and keep-position same-chat))
         (focused wa4e-threads--anchor)
         (messages (wa4e-threads--filter messages keep))
         (anchor (and keep (wa4e-reader--anchor (point))))
         (newest (caar wa4e-reader--rows))
         (windows (mapcar (lambda (w)
                            (list w (and keep (wa4e-reader--anchor (window-point w)))
                                  (and keep (wa4e-reader--anchor (window-start w)))))
                          (get-buffer-window-list nil nil t))))
    (wa4e-bidi-setup)
    (when (derived-mode-p 'wa4e-view-mode)
      (add-hook 'window-size-change-functions #'wa4e-reader--resize nil t)
      (when windows
        (setq wa4e-reader--width (apply #'min
                                       (mapcar (lambda (entry)
                                                 (wa4e-reader--layout (car entry)))
                                               windows)))))
    (let ((key (list wa4e-reader--width (frame-char-width)
                     (frame-parameter nil 'font) (bound-and-true-p text-scale-mode-amount))))
      (when (and same-chat (equal key wa4e-reader--layout-key))
        (setq wa4e-reader--prior-layouts wa4e-reader--layouts))
      (setq wa4e-reader--layout-key key
            wa4e-reader--layouts (and messages (make-hash-table :test #'equal))))
    (wa4e-reader--prune-previews (and same-chat messages))
    (wa4e-reader--patch messages
                        (and keep (not focused) wa4e-reader--prior-layouts
                             (memq keep-position '(refresh older previous next))
                             (not wa4e-threads--anchor)))
    (let ((latest (or (cadar wa4e-reader--rows) (point-min))))
      (when (or wa4e-threads--anchor (memq keep-position '(next thread))) (setq newest nil))
      (goto-char (or (wa4e-reader--resolve anchor newest) latest))
      (pcase-dolist (`(,window ,cursor ,start) windows)
        (set-window-point window (or (wa4e-reader--resolve cursor newest) latest))
        (if-let* ((pos (wa4e-reader--resolve start)))
            (set-window-start window pos t)
          ;; Use the available height for recent context on first open.
          (with-selected-window window
            (save-excursion
              (goto-char (point-max))
              (vertical-motion (- 1 (window-body-height window)) window)
              (set-window-start window (min latest (point)) t))))))
    (set-buffer-modified-p nil)
    (wa4e-reader-schedule-previews)))

(defun wa4e-reader--move (forward media)
  "Move to an adjacent message, going FORWARD if non-nil.
Consider only attachments if MEDIA is non-nil."
  (let ((pos (or (cadr (assoc (alist-get 'id (wa4e-reader-message))
                              wa4e-reader--rows))
                 (point)))
        target)
    (catch 'found
      (dolist (row wa4e-reader--rows)
        (when (or (not media) (alist-get 'media_type (caddr row)))
          (cond ((and forward (> (cadr row) pos)) (setq target (cadr row)))
                ((and (not forward) (< (cadr row) pos))
                 (setq target (cadr row))
                 (throw 'found nil))))))
    (cond (target (goto-char target) (wa4e-reader-reveal))
          (wa4e-threads--anchor (user-error "Thread boundary. TAB for all messages"))
          ((and forward (not media) wa4e-reader--rows
                (eq (current-buffer) wa4e--reader)
                wa4e--history-id (wa4e-bridge-wacli-p))
           (wa4e--fetch-page 'next))
          ((and (not forward) (not media) wa4e-reader--rows
                (eq (current-buffer) wa4e--reader))
           (wa4e--fetch-page 'previous))
          (t (user-error "No %s %s" (if forward "next" "previous")
                         (if media "attachment" "message"))))))

(defun wa4e-reader-next ()
  "Move to the next message."
  (interactive)
  (wa4e-reader--move t nil))

(defun wa4e-reader-previous ()
  "Move to the previous message."
  (interactive)
  (wa4e-reader--move nil nil))

(defun wa4e-reader-next-media ()
  "Move to the next message with an attachment."
  (interactive)
  (wa4e-reader--move t t))

(defun wa4e-reader-previous-media ()
  "Move to the previous message with an attachment."
  (interactive)
  (wa4e-reader--move nil t))

(defun wa4e-reader--cache-file-p (path root)
  "Accept only regular files in the bridge's local media cache ROOT.
Do not hand untrusted names to TRAMP or other file name handlers."
  (let ((file-name-handler-alist nil))
    (and (stringp path)
         (string-prefix-p root path)
         (string-match-p "\\`[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+\\.[a-z0-9]+\\'"
                         (substring path (length root)))
         (equal (expand-file-name path) path)
         (not (file-symlink-p (directory-file-name root)))
         (not (file-symlink-p (directory-file-name (file-name-directory path))))
         (not (file-symlink-p path))
         (file-regular-p path))))

(defun wa4e-reader--external-open (path)
  "Open a checked local PATH using an explicit argument vector."
  (let ((default-directory "/")
        (program (if (eq system-type 'darwin) "open" "xdg-open")))
    (unless (member (file-name-extension path)
                    '("jpg" "jpeg" "png" "gif" "webp" "heic" "mp4" "mov" "webm"
                      "mkv" "3gp" "mp3" "ogg" "opus" "m4a" "aac" "wav" "pdf"
                      "txt" "md" "csv" "json" "doc" "docx" "xls" "xlsx" "ppt"
                      "pptx" "odt" "ods" "odp" "zip" "vcf" "ics"))
      (user-error "Unrecognized attachment format. Use the download command"))
    (unless (executable-find program) (user-error "Could not find %s" program))
    (make-process :name "wa4e-open" :noquery t :connection-type 'pipe
                  :command (list program path)
                  :sentinel (lambda (proc _event)
                              (when (and (memq (process-status proc) '(signal exit))
                                         (/= (process-exit-status proc) 0))
                                (message "Could not open attachment"))))))

(defun wa4e-reader--prune-previews (messages)
  "Forget previews and hidden entries that have left MESSAGES."
  (when (or wa4e-reader--previews wa4e-reader--hidden)
    (let ((seen (make-hash-table :test #'equal)))
      (dolist (msg messages)
        (when (alist-get 'media_type msg) (puthash (alist-get 'id msg) t seen)))
      (setq wa4e-reader--previews
            (cl-delete-if-not (lambda (row) (gethash (car row) seen)) wa4e-reader--previews)
            wa4e-reader--hidden
            (cl-delete-if-not (lambda (id) (gethash id seen)) wa4e-reader--hidden)))))

(defun wa4e-reader--release-images (&optional visible)
  "Evict only wa4e's decoded images that have left VISIBLE windows."
  (when (fboundp 'image-flush)
    (dolist (image wa4e-reader--displayed)
      (unless (member image visible)
        (ignore-errors (image-flush image t)))))
  (setq wa4e-reader--displayed visible))

(defun wa4e-reader--update-images ()
  "Track visible specs, including images restored after a scroll or redraw."
  (let (visible)
    (dolist (buffer (list (bound-and-true-p wa4e--reader) (bound-and-true-p wa4e--headers)))
      (when (buffer-live-p buffer)
        (with-current-buffer buffer
          (dolist (win (get-buffer-window-list buffer nil 'visible))
            (when (display-images-p (window-frame win))
              (let ((pos (window-start win)) (end (window-end win t)))
                (while (< pos end)
                  (when-let* (((get-text-property pos 'wa4e-preview))
                              (image (or (get-char-property pos 'wa4e-image)
                                         (get-text-property pos 'display)))
                              ((eq (car-safe image) 'image)))
                    (push image visible))
                  (setq pos (next-single-property-change pos 'wa4e-preview nil end)))))))))
    (wa4e-reader--release-images visible)))

(defun wa4e-reader--safe-size-p (path type &optional pixel-limit)
  "Check image dimensions before asking Emacs to decode PATH as TYPE.
Read only a bounded header.  Display limits alone do not bound allocation."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally path nil 0 (if (eq type 'jpeg) 65536 32))
    (let ((s (buffer-string)))
      (cl-labels
          ((word (p) (+ (ash (aref s p) 8) (aref s (1+ p))))
           (little (p) (+ (aref s p) (ash (aref s (1+ p)) 8)))
           (fits (w h) (and (<= 1 w 8192) (<= 1 h 8192) (<= (* w h) (or pixel-limit 4194304)))))
        (and (>= (length s) 24)
             (pcase type
               ('png (and (string-prefix-p "\211PNG\r\n\032\n\0\0\0\rIHDR" s)
                          (zerop (word 16)) (zerop (word 20))
                          (fits (word 18) (word 22))))
               ('gif (and (string-prefix-p "GIF8" s) (fits (little 6) (little 8))))
               ('webp
                (and (>= (length s) 30) (string-prefix-p "RIFF" s)
                     (pcase (substring s 8 16)
                       ("WEBPVP8 " (fits (logand 16383 (little 26)) (logand 16383 (little 28))))
                       ("WEBPVP8L" (fits (1+ (logand 16383 (little 21)))
                                         (1+ (logior (ash (little 21) -14)
                                                     (ash (logand 4095 (little 23)) 2)))))
                       ("WEBPVP8X" (and (zerop (aref s 26)) (zerop (aref s 29))
                                        (fits (1+ (little 24)) (1+ (little 27))))))))
               ('jpeg
                ;; Skip length-delimited APP and metadata segments before SOF.
                (and (= (word 0) #xffd8)
                     (cl-loop with p = 2
                              while (and (<= (+ p 9) (length s)) (= (aref s p) 255))
                              for marker = (aref s (1+ p))
                              if (memq marker '(192 193 194 195 197 198 199 201 202 203 205 206 207))
                              return (fits (word (+ p 7)) (word (+ p 5)))
                              else do (cl-incf p (if (= marker 255) 1 (+ 2 (word (+ p 2))))))))))))))

(defun wa4e-reader--image-type (path)
  (pcase (file-name-extension path)
    ((or "jpeg" "jpg") 'jpeg)
    ("png" 'png) ("gif" 'gif) ("webp" 'webp)))

(defun wa4e-reader--image (path &optional thumbnail)
  "Make a bounded preview from PATH, or a small inbox THUMBNAIL."
  (let ((type (wa4e-reader--image-type path)))
    (when (and type (not (wa4e-reader--safe-size-p path type)))
      (user-error "Image too large or unsupported for inline display. Use RET to open it"))
    (or (and type (image-type-available-p type)
             (create-image path type nil :max-width (if thumbnail 32 420)
                           :max-height (if thumbnail 24 240) :ascent 'center))
        (user-error "Image format unavailable in this Emacs"))))

(defun wa4e-reader--resize-photo (path callback)
  "Pass a local preview of PATH to CALLBACK, or nil on failure.
On macOS, decode and shrink the original in a separate, time-limited
process.  Cache a single small PNG next to the private source file."
  (if (not wa4e-reader--sips)
      (funcall callback path)
    (let* ((default-directory (file-name-directory path))
           (dest (concat path ".wa4e-420.png")))
      (cond
       ((and (not (file-symlink-p dest)) (file-regular-p dest)
             (not (file-newer-than-file-p path dest)))
        (funcall callback dest))
       ((or wa4e-reader--resizer (file-symlink-p dest)
            (not (wa4e-reader--safe-size-p path (wa4e-reader--image-type path) 25165824)))
        (funcall callback nil))
       (t
        (let ((tmp (make-temp-file (expand-file-name ".wa4e-" default-directory) nil ".png"))
              timer)
          (condition-case nil
              (setq wa4e-reader--resizer
                    (make-process
                     :name "wa4e-thumbnail" :noquery t :connection-type 'pipe :buffer nil
                     :command (list wa4e-reader--sips "-Z" "420" "-s" "format" "png"
                                    path "--out" tmp)
                     :sentinel
                     (lambda (proc _event)
                       (when (memq (process-status proc) '(exit signal failed))
                         (when timer (cancel-timer timer))
                         (setq wa4e-reader--resizer nil)
                         (let ((output
                                (ignore-errors
                                  (when (and (zerop (process-exit-status proc))
                                             (file-regular-p tmp) (not (file-symlink-p tmp))
                                             (not (file-symlink-p dest))
                                             (wa4e-reader--safe-size-p tmp 'png (* 420 420)))
                                    (set-file-modes tmp #o600)
                                    (rename-file tmp dest t)
                                    dest))))
                           (unless output (ignore-errors (delete-file tmp)))
                           (funcall callback output)))))
                    timer (run-at-time 10 nil
                                       (lambda (proc)
                                         (when (process-live-p proc) (delete-process proc)))
                                       wa4e-reader--resizer))
            (error (ignore-errors (delete-file tmp))
                   (funcall callback nil)))))))))

(defun wa4e-reader--media-root ()
  "Return the local media directory of the current account."
  (expand-file-name "media/" (or (wa4e-bridge-wacli-p)
                                 (expand-file-name wa4e-store-directory "/"))))

(defun wa4e-reader--picture-key (pos)
  "Return (JID . ID) for a picture eligible for automatic preview at POS."
  (let* ((chat (get-text-property pos 'wa4e-chat))
         (row (or chat (get-text-property pos 'wa4e-message)))
         (jid (alist-get (if chat 'jid 'chat_jid) row))
         (id (alist-get (if chat 'last_id 'id) row)))
    (when (and jid id wa4e-auto-preview-images
               (if chat (and (eq wa4e-auto-preview-images t)
                             (not (get-text-property pos 'wa4e-draft)))
                 (not (member id wa4e-reader--hidden)))
               (member (alist-get (if chat 'last_media_type 'media_type) row)
                       '("image" "sticker"))
               (not (get-text-property pos 'display))
               (not (get-char-property pos 'wa4e-thumbnail)))
      (cons jid id))))

(defun wa4e-reader--find-picture (window &optional wanted)
  "Find a visible unrendered picture in WINDOW, optionally matching WANTED.
Return (POSITION JID . ID).  Skip recent failures until the next retry."
  (let ((pos (window-start window))
        (end (window-end window t)))
    (catch 'found
      (while (< pos end)
        (when-let* (((get-text-property pos 'wa4e-preview))
                    (key (wa4e-reader--picture-key pos))
                    ((if wanted (equal key wanted)
                       (not (assoc key wa4e-reader--preview-misses)))))
          (throw 'found (cons pos key)))
        (setq pos (next-single-property-change pos 'wa4e-preview nil end))))))

(defun wa4e-reader--show-picture (pos id path)
  "Show a verified picture at POS from message ID and local PATH."
  (let* ((chat (get-text-property pos 'wa4e-chat))
         (end (next-single-property-change pos 'wa4e-preview nil (point-max)))
         (image (wa4e-reader--image path chat)))
    (cl-pushnew image wa4e-reader--displayed :test #'equal)
    (if chat
        (let ((overlay (make-overlay pos end nil t)))
          ;; Keep captions searchable and replace only bare attachment tags.
          (overlay-put overlay 'evaporate t)
          (overlay-put overlay 'wa4e-thumbnail t)
          (overlay-put overlay 'wa4e-image image)
          (if (or (get-text-property pos 'wa4e-compact)
                  (member (alist-get 'last_text chat) '("[image]" "[sticker]")))
              (overlay-put overlay 'display image)
            (overlay-put overlay 'before-string
                         (concat (propertize " " 'display image) " "))))
      (setf (alist-get id wa4e-reader--previews nil nil #'equal) image)
      (with-silent-modifications (put-text-property pos end 'display image)))))

(defun wa4e-reader--request-picture (window key session)
  "Request one visible picture KEY for WINDOW in SESSION."
  (let ((root (wa4e-reader--media-root))
        (buffer (current-buffer)))
    (setq wa4e-reader--preview-busy t)
    (cl-labels
        ((current ()
           (and (eq session (wa4e-bridge-session))
                (window-live-p window) (eq buffer (window-buffer window))
                (with-current-buffer buffer (car (wa4e-reader--find-picture window key)))))
         (finish (path)
           (setq wa4e-reader--preview-busy nil)
           ;; Recheck after both asynchronous operations. Scrolling, session
           ;; changes and cross-chat navigation can invalidate the target.
           (when-let* ((pos (current)))
             (with-current-buffer buffer
               (unless (ignore-errors
                         (and (wa4e-reader--cache-file-p path root)
                              (progn (wa4e-reader--show-picture pos (cdr key) path) t)))
                 (push (cons key (+ 120 (float-time))) wa4e-reader--preview-misses))))
           (wa4e-reader--schedule))
         (downloaded (result)
           (let ((path (alist-get 'path result)))
             (if (and (current) (wa4e-reader--cache-file-p path root)
                      (<= (or (file-attribute-size (file-attributes path)) most-positive-fixnum)
                          (* 4 1024 1024)))
                 (condition-case nil (wa4e-reader--resize-photo path #'finish)
                   (file-error (finish nil)))
               (finish nil)))))
      (wa4e-bridge-call
       "media.download" `((jid . ,(car key)) (id . ,(cdr key))
                          ,@(when (wa4e-bridge-wacli-p) '((preview . t))))
       #'downloaded (lambda (_err) (finish nil))))))

(defun wa4e-reader--scan ()
  "Prefer the open conversation and fetch at most one visible picture."
  (setq wa4e-reader--preview-timer nil)
  (wa4e-reader--update-images)
  (when-let* ((session (wa4e-bridge-session))
              ((and wa4e-auto-preview-images (not wa4e-bridge-fixture)
                    (not wa4e-reader--preview-busy))))
    ;; A miss while offline should be retried as soon as the link is up.
    (unless (equal wa4e-reader--preview-context (cons session wa4e--connected))
      (setq wa4e-reader--preview-context (cons session wa4e--connected)
            wa4e-reader--preview-misses nil))
    (setq wa4e-reader--preview-misses
          (cl-delete-if (lambda (item) (< (cdr item) (float-time)))
                        wa4e-reader--preview-misses))
    (catch 'requested
      (dolist (buffer (list (bound-and-true-p wa4e--reader)
                            (bound-and-true-p wa4e--headers)))
        (when (buffer-live-p buffer)
          (with-current-buffer buffer
            (dolist (window (get-buffer-window-list buffer nil 'visible))
              (when-let* (((display-images-p (window-frame window)))
                          (item (wa4e-reader--find-picture window)))
                ;; Preserve the single worker slot for writes and manual requests.
                (if (and (processp session)
                         (> (hash-table-count (process-get session 'pending)) 0))
                    (wa4e-reader--schedule)
                  (wa4e-reader--request-picture window (cdr item) session))
                (throw 'requested t)))))))))

(defun wa4e-reader--schedule (&rest _args)
  "Coalesce scroll and render events, leaving room for interactive actions."
  (when (and (or wa4e-auto-preview-images wa4e-reader--displayed wa4e-reader--previews)
             (not wa4e-bridge-fixture)
             (not wa4e-reader--preview-busy) (not wa4e-reader--preview-timer)
             (wa4e-bridge-live-p))
    (setq wa4e-reader--preview-timer (run-at-time 0.3 nil #'wa4e-reader--scan))))

(defun wa4e-reader--window-change (&rest _args)
  "Release decoded photos when the last wa4e pane disappears."
  (when wa4e-reader--displayed (wa4e-reader--schedule)))

(add-hook 'window-state-change-functions #'wa4e-reader--window-change)

(defun wa4e-reader-schedule-previews ()
  "Check visible images after rendering the current reader or inbox."
  (add-hook 'window-scroll-functions #'wa4e-reader--schedule nil t)
  (wa4e-reader--schedule))

(defun wa4e-reader--redraw ()
  "Refresh attachment tags without reloading history."
  (wa4e-reader-render (or wa4e-threads--page (reverse (mapcar #'caddr wa4e-reader--rows))) t))

(defun wa4e-reader--downloaded (buffer msg action path)
  "Handle a checked local PATH for MSG, updating BUFFER if still relevant.
ACTION is one of `download', `open' or `preview'."
  (let ((id (alist-get 'id msg)))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (when-let* ((row (assoc id wa4e-reader--rows))
                    ((equal (alist-get 'chat_jid msg)
                            (alist-get 'chat_jid (caddr row)))))
          ;; Adding a previously absent key can replace the row's alist.
          ;; Keep the complete page current, including hidden thread siblings.
          (let ((source (caddr row)))
            (setf (alist-get 'cached (caddr row)) t)
            (unless (eq source (caddr row))
              (setq wa4e-threads--page
                    (cl-substitute (caddr row) source wa4e-threads--page :test #'equal))))
          (when (eq action 'preview)
            (setq wa4e-reader--hidden (delete id wa4e-reader--hidden))
            (setf (alist-get id wa4e-reader--previews nil nil #'equal)
                  (wa4e-reader--image path)))
          (wa4e-reader--redraw))))
    (pcase action
      ('open (wa4e-reader--external-open path))
      ('download (let ((message-log-max nil)) (message "Saved to %s" path))))))

(defun wa4e-reader--fetch (action)
  "Request ACTION on the selected attachment asynchronously."
  (let* ((buffer (current-buffer))
         (session (wa4e-bridge-session))
         (msg (wa4e-reader-message))
         (id (alist-get 'id msg))
         (root (wa4e-reader--media-root)))
    (unless (alist-get 'media_type msg) (user-error "No attachment at point"))
    (when wa4e-bridge-fixture (user-error "Demo attachments have no file content"))
    (wa4e-bridge-call
     "media.download" (list (cons 'jid (alist-get 'chat_jid msg)) (cons 'id id))
     (lambda (result)
       (when (eq session (wa4e-bridge-session))
         (let ((path (alist-get 'path result)))
           (if (wa4e-reader--cache-file-p path root)
               (condition-case err
                   (if (eq action 'preview)
                       (wa4e-reader--resize-photo
                        path
                        (lambda (preview)
                          (when (eq session (wa4e-bridge-session))
                            (if (wa4e-reader--cache-file-p preview root)
                                (condition-case err
                                    (wa4e-reader--downloaded buffer msg action preview)
                                  (user-error (message "%s" (error-message-string err))))
                              (message "Preview unavailable. Try again or use RET to open")))))
                     (wa4e-reader--downloaded buffer msg action path))
                 (user-error (message "%s" (error-message-string err))))
             (message "Rejected an unsafe attachment path")))))
     (lambda (err)
       (let ((message-log-max nil))
         (message "Attachment failed. %s" (wa4e-reader--label err)))))))

(defun wa4e-reader-download ()
  "Download the selected attachment into the cache without opening it."
  (interactive)
  (wa4e-reader--fetch 'download))

(defun wa4e-reader-open ()
  "Follow a quote or open a web link or attachment."
  (interactive)
  (let* ((msg (wa4e-reader-message))
         (range (wa4e-reader--range))
         (heading (and range (= (line-beginning-position) (car range))))
         (quote-id (or (get-text-property (point) 'wa4e-quoted-id)
                       (and heading (not (alist-get 'media_type msg))
                            (alist-get 'quoted_id msg))))
         (url (or (get-text-property (point) 'wa4e-url)
                  (and heading (not (alist-get 'media_type msg))
                       (when-let* ((pos (text-property-not-all
                                        (car range) (cdr range) 'wa4e-url nil)))
                         (get-text-property pos 'wa4e-url))))))
    (cond
     (quote-id
      (if (eq (current-buffer) wa4e--reader) (wa4e-follow-quote)
        (unless (wa4e-reader-goto-message quote-id)
          (user-error "Original message unavailable. Try loading older messages"))))
     (url
      (unless (string-match-p "\\`https?://[^[:space:][:cntrl:]]+\\'" url)
        (user-error "Invalid web link"))
      (browse-url url))
     ((alist-get 'media_type msg) (wa4e-reader--fetch 'open))
     (t (user-error "No attachment, quote or link here")))))

(defun wa4e-reader-preview ()
  "Toggle the selected image preview in a graphical Emacs frame."
  (interactive)
  (let* ((msg (wa4e-reader-message))
         (id (alist-get 'id msg)))
    (cond
     ((assoc id wa4e-reader--previews)
      (push id wa4e-reader--hidden)
      (setq wa4e-reader--previews (assoc-delete-all id wa4e-reader--previews))
      (wa4e-reader--redraw))
     ((not (member (alist-get 'media_type msg) '("image" "sticker")))
      (user-error "No image at point"))
     ((not (display-images-p)) (user-error "This frame cannot display images"))
     (t (wa4e-reader--fetch 'preview)))))

(provide 'wa4e-reader)
;;; wa4e-reader.el ends here
