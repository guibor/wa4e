;;; wa4e.el --- WhatsApp in Emacs with mu4e-style triage -*- lexical-binding: t; -*-

;; Author: MDF, OpenAI Codex (GPT-6)
;; URL: https://github.com/guibor/wa4e
;; Version: 0.4.0
;; Package-Requires: ((emacs "29.1"))
;; Keywords: comm, convenience
;; SPDX-License-Identifier: MIT

;;; Commentary:
;; M-x wa4e opens the configured backend.  With wacli, a local Python
;; process reads the SQLite cache while its worker syncs locally or over SSH.
;; The standalone Go bridge also supports an offline M-x wa4e-demo.

;;; Code:
(require 'wa4e-headers)
(require 'wa4e-reader)
(require 'wa4e-open)
(require 'wa4e-diagnostics)
(require 'wa4e-attention)
(require 'wa4e-threads)
(require 'wa4e-ai)

(defcustom wa4e-page-size 60
  "Number of messages fetched at a time."
  :type 'natnum :group 'wa4e)
(defcustom wa4e-history-limit 180
  "Maximum messages to keep in the reader at once.
The reader discards the far end when paging.  History stays in the
archive.  Use k and j to cross page boundaries or G to go live."
  :type 'natnum :group 'wa4e)
(defcustom wa4e-split 'auto
  "Place the reader below or beside headers, or use just one window.
Auto chooses a side-by-side view for wide windows."
  :type '(choice (const auto) (const below) (const right) (const single))
  :group 'wa4e)
(defcustom wa4e-index-width 48
  "Initial width in columns of the chat list beside a conversation."
  :type 'natnum :group 'wa4e)
(defcustom wa4e-notify t
  "Echo the chat name for incoming messages outside the visible chat."
  :type 'boolean :group 'wa4e)
(defcustom wa4e-mark-read-on-view nil
  "If enabled, opening a chat or following live messages sends read receipts."
  :type 'boolean :group 'wa4e)
(defcustom wa4e-share-presence nil
  "Show as online to receive typing events while using the reader."
  :type 'boolean :group 'wa4e)

(defconst wa4e--fixture
  (expand-file-name "test/fixtures/synthetic.json"
                    (file-name-directory (or load-file-name buffer-file-name
                                             default-directory))))
(defvar wa4e--reader nil)
(defvar wa4e--qr nil)
(defvar wa4e--chat nil)
(defvar wa4e--history-id nil)
(defvar-local wa4e--quote-trail nil)
(defvar wa4e--page-version 0)
(defvar wa4e--recent-pages nil
  "Five bounded local pages, keyed by chat within the current session.")

(defun wa4e--remember-page (jid rows)
  "Retain only short, recent pages without media data or buffer strings."
  (setq wa4e--recent-pages (assoc-delete-all jid wa4e--recent-pages))
  (when rows
    (let ((page (last rows (wa4e--page-size))))
      (when (<= (cl-loop for row in page sum
                         (cl-loop for (_ . value) in row when (stringp value)
                                  sum (string-bytes value))) 262144)
        (setq wa4e--recent-pages
              (cons (cons jid page) (seq-take wa4e--recent-pages 4)))))))
(defvar wa4e--refresh-timer nil)
(defvar wa4e--preview-chat-timer nil)
(defvar wa4e--pending-headers nil)
(defvar wa4e--pending-page nil)
(defvar wa4e--typing-timer nil)
(defvar wa4e--typing nil)
(defvar wa4e--available nil)
(defvar wa4e--waiting nil)
(defvar wa4e--logout-pending nil)
(defvar wa4e--draft-window nil)
(defvar wa4e-headers-mode-map)
(defvar wa4e-toggle-function nil
  "Optional no-argument function managing WhatsApp in a shared workspace.")

(declare-function compile "compile" (command &optional comint))

(defcustom wa4e-build-command "make build"
  "Shell command used by `wa4e-build' for the optional Go bridge."
  :type 'string :group 'wa4e)

;;;###autoload
(defun wa4e-build ()
  "Compile the bundled Go bridge in the installed package directory."
  (interactive)
  (require 'compile)
  (let ((default-directory (file-name-directory (locate-library "wa4e"))))
    (compile wa4e-build-command)))

(defun wa4e--window (buffer)
  (and (buffer-live-p buffer) (get-buffer-window buffer)))

(defun wa4e--error (reason)
  (message "WA · %s" (wa4e--plain reason)))

(defun wa4e--reader-title ()
  (when (buffer-live-p wa4e--reader)
    (with-current-buffer wa4e--reader
      (setq wa4e--headline
            (concat (if wa4e-bridge-fixture " DEMO  " " ")
                    (propertize (wa4e-bidi-label (wa4e--name wa4e--chat))
                                'face 'wa4e-inbox-accent)
                    "   "
                    (cond (wa4e--history-id "History · g b Back   G Latest")
                          (wa4e--typing (propertize wa4e--typing 'face 'wa4e-count))
                          ((not wa4e--connected) wa4e--status)
                          (t "j/k Messages   n/p Chats   c Write   R Quote   ? Keys"))))
      (force-mode-line-update))))

(defun wa4e--set-status (status)
  (setq wa4e--status status)
  (wa4e--render-headers)
  (wa4e--reader-title))

(defun wa4e--resize (win)
  (when (and (window-live-p win) (eq wa4e--headers (window-buffer win))
             (/= (max 30 (window-body-width win))
                 (or (buffer-local-value 'wa4e--headers-width wa4e--headers) 0)))
    (wa4e--render-headers)))

(defun wa4e--focused-p ()
  (and (memq (window-buffer (selected-window))
             (list wa4e--headers wa4e--reader))
       (not (eq (frame-focus-state) nil))
       (wa4e--window wa4e--reader)))

(defun wa4e--update-presence (&rest _)
  (when (and wa4e--connected (wa4e-bridge-live-p) (not (wa4e-bridge-wacli-p)))
    (let ((online (and wa4e-share-presence wa4e--active-jid
                       (or (wa4e--focused-p)
                           (and (buffer-local-value 'wa4e-compose-jid
                                                    (window-buffer (selected-window)))
                                (frame-focus-state)
                                (wa4e--window wa4e--reader)))
                       t)))
      (unless (eq wa4e--available online)
        (setq wa4e--available online)
        (wa4e-bridge-call "presence" `((available . ,(or online :false)))
                          nil #'wa4e--error)))))

(defun wa4e--read-visible ()
  (let* ((msg (car (last wa4e--messages)))
         (key (cons wa4e--active-jid (alist-get 'id msg))))
    (when (and wa4e-mark-read-on-view wa4e--connected msg
               (or (not (wa4e-bridge-wacli-p)) wa4e--can-write)
               (not wa4e--history-id) (wa4e--focused-p)
               (not (and (buffer-live-p wa4e--reader)
                         (buffer-local-value 'wa4e-threads--anchor wa4e--reader)))
               (not (equal key wa4e--last-read))
               (wa4e--unread-p wa4e--chat)
               (not (assoc wa4e--active-jid wa4e--marks))
               (equal (cdr key)
                      (with-current-buffer wa4e--reader
                        (alist-get 'id (wa4e-reader-message)))))
      (setq wa4e--last-read key)
      (wa4e-bridge-call "chat.read" `((jid . ,wa4e--active-jid))
                        (lambda (_) (wa4e--fetch-headers)) #'wa4e--error))))

(defun wa4e--notify-unread (rows changed)
  "Echo new unread activity in CHANGED chats after a live update to ROWS."
  (when (and wa4e-notify changed)
    (let (names)
      (dolist (row rows)
        (let ((jid (alist-get 'jid row)))
          (when (and (member jid changed) (wa4e--unread-p row)
                     (not (wa4e-snoozed-p jid))
                     (not (and (equal jid wa4e--active-jid)
                               (wa4e--window wa4e--reader) (not wa4e--history-id))))
            (let ((old (wa4e--by-jid jid)))
              (when (and (> (alist-get 'unread row) (or (alist-get 'unread old) 0))
                         (or (> (or (alist-get 'last_ts row) 0)
                                (or (alist-get 'last_ts old) 0))
                             (not (equal (alist-get 'last_text row)
                                         (alist-get 'last_text old)))))
                (push (wa4e--name row) names))))))
      (let ((message-log-max nil))
        (cond ((cdr names) (message "WA · New messages in %d chats" (length names)))
              (names (message "WA · New message in %s" (car names))))))))

(defun wa4e--finish-headers (ticket)
  "Request one fresh snapshot if more events arrived during TICKET."
  (when (eq ticket wa4e--pending-headers)
    (setq wa4e--pending-headers nil)
    (when (and (cdr ticket) (eq (car ticket) (wa4e-bridge-session)))
      (wa4e--fetch-headers (cddr ticket)))))

(defun wa4e--fetch-headers (&optional notify-jids)
  "Coalesce overlapping local inbox reads, retaining notification IDs."
  (let ((session (wa4e-bridge-session)))
    (if (and session (eq (car wa4e--pending-headers) session))
        (setcdr wa4e--pending-headers
                (cons t (delete-dups (append notify-jids (cddr wa4e--pending-headers)))))
      (wa4e--request-headers session notify-jids))))

(defun wa4e--request-headers (session notify-jids)
  (let ((started (float-time))
        (version (cl-incf wa4e--list-version))
        (ticket (list session)))
    (setq wa4e--pending-headers ticket)
    (wa4e-bridge-call
     "chats.list" nil
     (lambda (rows)
       (unwind-protect
           (when (= version wa4e--list-version)
             (wa4e-metrics-record 'headers started)
             ;; This reply might already include events from the queued read.
             (wa4e--notify-unread rows (append notify-jids (cddr ticket)))
             (unless (equal rows wa4e--chats) (setq wa4e--chats rows))
             (wa4e-attention-refresh)
             (when-let* ((current (wa4e--by-jid wa4e--active-jid)))
               (setq wa4e--chat current)
               (wa4e--reader-title))
             (when (or (and (buffer-live-p wa4e--headers) (get-buffer-window wa4e--headers t))
                       (and (buffer-live-p wa4e--reader) (get-buffer-window wa4e--reader t)))
               (wa4e--render-headers)))
         (wa4e--finish-headers ticket)))
     (lambda (reason)
       (wa4e--finish-headers ticket)
       (when (and (= version wa4e--list-version) (wa4e-bridge-live-p))
         (wa4e--error reason))))))

(defun wa4e--page-size ()
  "Keep room for neighbors when paging across the active message."
  (max 1 (min wa4e-page-size (/ wa4e-history-limit 2))))

(defun wa4e--bound-history (rows &optional from-start anchor)
  "Keep a sliding window of ROWS near ANCHOR or the requested edge.
FROM-START keeps the oldest messages when moving backwards.  A
through-ID lets the next forward motion recover the evicted end."
  (let* ((limit (max 2 wa4e-history-limit))
         (extra (- (length rows) limit)))
    (if (<= extra 0) rows
      (let* ((pos (and anchor
                       (cl-position anchor rows :test #'equal
                                    :key (lambda (msg) (alist-get 'id msg)))))
             (skip (cond (from-start 0)
                         ((and pos (< pos extra)) (max 0 (- pos (/ limit 3))))
                         (t extra)))
             (kept (nthcdr skip rows)))
        (when (< skip extra)
          (setq kept (seq-take kept limit)
                wa4e--history-id (alist-get 'id (car (last kept))))
          (wa4e--reader-title))
        kept))))

(defun wa4e--finish-page (ticket)
  "Run at most one queued refresh after TICKET completes."
  (when (eq ticket wa4e--pending-page)
    (setq wa4e--pending-page nil)
    (when (and (nth 2 ticket) (eq (car ticket) (wa4e-bridge-session))
               (equal (nth 1 ticket) wa4e--active-jid) (wa4e--window wa4e--reader))
      (wa4e--fetch-page 'refresh))))

(defun wa4e--fetch-page (&optional how)
  "Fetch a page.  HOW can be older, previous, next, unread or refresh."
  (when (and (buffer-live-p wa4e--reader) wa4e--active-jid)
    (let ((session (wa4e-bridge-session)))
      (if (and session (eq session (car wa4e--pending-page))
               (equal wa4e--active-jid (nth 1 wa4e--pending-page))
               (or (eq how 'refresh)
                   (and (memq how '(next previous older))
                        (eq how (nth 3 wa4e--pending-page)))))
          (when (eq how 'refresh) (setf (nth 2 wa4e--pending-page) t))
        (wa4e--request-page session how)))))

(defun wa4e--request-page (session how)
  (let* ((started (float-time))
         (version (cl-incf wa4e--page-version))
         (jid wa4e--active-jid)
         (ticket (list session jid nil how))
         (older (memq how '(older previous)))
         (first (and older (alist-get 'id (car wa4e--messages))))
         (after (and (eq how 'next) wa4e--history-id))
         ;; Allow for arrivals pushing the selected message past the page
         ;; boundary. Only keep the extra rows needed for the current view.
         (anchor (and (eq how 'refresh) (not wa4e--history-id)
                      (with-current-buffer wa4e--reader
                        (let ((id (alist-get 'id (wa4e-reader-message))))
                          (and (not (equal id (caar wa4e-reader--rows))) id)))))
         (limit (max (wa4e--page-size)
                     (pcase how
                       ('refresh (min (max 2 wa4e-history-limit) (length wa4e--messages)))
                       ('unread (min 500 (+ (wa4e--page-size) (alist-get 'unread wa4e--chat))))
                       (_ 0)))))
    (setq wa4e--pending-page ticket)
    (wa4e-bridge-call
     "messages.list"
     `((jid . ,jid) (limit . ,(if anchor (+ limit (wa4e--page-size)) limit))
       ,@(cond (first `((before_id . ,first)))
               (after `((after_id . ,after)))
               (wa4e--history-id `((through_id . ,wa4e--history-id)))))
     (lambda (rows)
       (unwind-protect
           (progn
             (wa4e-metrics-record 'page started)
             (wa4e--receive-page version jid how first after anchor limit rows))
         (wa4e--finish-page ticket)))
     (lambda (err)
       (when (= version wa4e--page-version) (wa4e--error err))
       (wa4e--finish-page ticket)))))

(defun wa4e--receive-page (version jid how first after anchor limit rows)
  (let ((older (memq how '(older previous))))
    ;; A slow response must never overwrite a newer request or chat.
    (when (and (= version wa4e--page-version)
               (equal jid wa4e--active-jid)
               (buffer-live-p wa4e--reader))
      (with-current-buffer wa4e--reader
        (cond
         ((and older (null rows)) (message "No older messages stored"))
         (after
          (let ((step (equal after (alist-get 'id (wa4e-reader-message)))))
            (setq wa4e--history-id (and (>= (length rows) limit)
                                        (alist-get 'id (car (last rows))))
                  wa4e--messages (wa4e--bound-history (append wa4e--messages rows)))
            (wa4e--reader-title)
            (if (null rows) (message "WA · Latest message")
              (wa4e-reader-render wa4e--messages 'next)
              (when step
                (wa4e-reader-goto-message (alist-get 'id (car rows)))
                (wa4e-reader-reveal)))))
         (t
          (when (and anchor (> (length rows) limit))
            (let ((skip (- (length rows) limit)))
              (while (and (> skip 0) (not (equal anchor (alist-get 'id (car rows)))))
                (pop rows)
                (cl-decf skip))))
          (let ((step (and (eq how 'previous)
                           (equal first (alist-get 'id (wa4e-reader-message))))))
            (when (eq how 'unread)
              (setq anchor (wa4e--unread-id rows)))
            (let ((page (wa4e--bound-history
                         (if older (append rows wa4e--messages) rows) older anchor)))
              (unless (or older wa4e--history-id)
                (wa4e-ai-visit jid page)
                (wa4e--remember-page jid page))
              (unless (and (memq how '(nil refresh)) (equal page wa4e--messages))
                (setq wa4e--messages page)
                (wa4e-reader-render page (or how (and wa4e-reader--rows 'refresh)))))
            (cond
             (step (wa4e-reader-goto-message (alist-get 'id (car (last rows))))
                   (wa4e-reader-reveal))
             ((eq how 'unread)
              (if (and anchor (wa4e-reader-goto-message anchor))
                  (wa4e-reader-reveal)
                (wa4e--goto-unread)))
             ((and wa4e--history-id (not how))
              (wa4e-reader-goto-message wa4e--history-id))))
          (unless older (wa4e--read-visible))))))))

(defun wa4e-refresh (&optional sync)
  "Refresh both panes.  With SYNC (interactive), also check the archive."
  (interactive (list t))
  (unless (wa4e-bridge-live-p) (user-error "Start wa4e or wa4e-demo first"))
  (when (and sync (wa4e-bridge-wacli-p))
    (wa4e-bridge-call "cache.sync" nil nil #'wa4e--error))
  (wa4e--fetch-headers)
  (when (wa4e--window wa4e--reader) (wa4e--fetch-page 'refresh)))

(defun wa4e-reconnect ()
  "Restart only the current wacli helper, retaining drafts, marks and view."
  (interactive)
  (let ((proc (wa4e-bridge-session)))
    (unless (and (wa4e-bridge-wacli-p) (eq wa4e-backend 'wacli)
                 (equal (wa4e-bridge-wacli-p) (wa4e-bridge--cache-path)))
      (user-error "Open the same wacli profile first"))
    (when (or wa4e--executing (and proc (> (hash-table-count (process-get proc 'pending)) 0)))
      (user-error "Wait for active requests to finish, then run M-x wa4e-reconnect"))
    (setq wa4e--connected nil wa4e--can-write nil)
    (wa4e-bridge-stop)
    ;; The previous Python process owns sync.lock until cleanup finishes.
    (let ((deadline (+ (float-time) 4)))
      (while (and proc (process-live-p proc) (< (float-time) deadline))
        (accept-process-output proc 0.05)))
    (wa4e--set-status "Reconnecting")
    (let ((new (wa4e-bridge-start)))
      (wa4e-compose-rebind-session proc new)
      new)))

(defun wa4e--queue-refresh ()
  ;; A history sync can deliver hundreds of events before redisplay.
  (unless wa4e--refresh-timer
    (setq wa4e--refresh-timer
          (run-at-time 0.12 nil
                       (lambda ()
                         (setq wa4e--refresh-timer nil)
                         (when (and (wa4e-bridge-live-p) wa4e--connected)
                           (wa4e-refresh)))))))

(defun wa4e-older ()
  "Prepend one page of older messages, keeping point on the same message."
  (interactive)
  (wa4e--fetch-page 'older))

(defun wa4e-latest ()
  "Return to the newest messages, leaving any historical search result."
  (interactive)
  (if (and (not wa4e--history-id) wa4e-reader--rows)
      (progn (goto-char (cadar wa4e-reader--rows)) (wa4e-reader-reveal))
    (setq wa4e--history-id nil)
    (wa4e--reader-title)
    (wa4e--fetch-page)))

(defun wa4e--unread-id (rows)
  "Estimate the first unread message in chronological ROWS."
  (let ((count (or (alist-get 'unread wa4e--chat) 0)))
    (and (> count 0)
         (alist-get 'id (nth (1- count)
                             (cl-remove-if (lambda (msg) (alist-get 'from_me msg))
                                           (reverse rows)))))))

(defun wa4e--goto-unread ()
  "Locate the oldest unread incoming message using the chat's count."
  (let* ((count (alist-get 'unread wa4e--chat))
         (incoming (cl-remove-if (lambda (row) (alist-get 'from_me (caddr row)))
                                 wa4e-reader--rows))
         (row (and count (> count 0) (nth (1- count) incoming))))
    (if row
        (progn (goto-char (cadr row)) (wa4e-reader-reveal))
      (when wa4e-reader--rows (wa4e-reader-first))
      (message "WA · Unread boundary unavailable. Showing oldest loaded message"))))

(defun wa4e-first-unread ()
  "Jump to the estimated unread boundary, loading recent history if needed."
  (interactive)
  (let ((count (or (alist-get 'unread wa4e--chat) 0)))
    (when (zerop count) (user-error "This chat has no unread messages"))
    (if (or wa4e--history-id
            (< (cl-count-if-not (lambda (row) (alist-get 'from_me (caddr row)))
                                wa4e-reader--rows) count))
        (progn (setq wa4e--history-id nil)
               (wa4e--reader-title)
               (wa4e--fetch-page 'unread))
      (wa4e--goto-unread))))

(defun wa4e--visit-message (id back)
  "Jump to ID by stable message ID.  BACK restores the previous quote context."
  (let* ((origin (alist-get 'id (wa4e-reader-message)))
         (jid wa4e--active-jid)
         (version (cl-incf wa4e--page-version))
         (return (car wa4e--quote-trail))
         (context (list origin wa4e--history-id (length wa4e--messages)))
         (through (if back (nth 1 return) id))
         (move (lambda ()
                 (if back (pop wa4e--quote-trail)
                   (setq wa4e--quote-trail (cons context (seq-take wa4e--quote-trail 31))))
                 (wa4e-reader-goto-message id)
                 (wa4e-reader-reveal))))
    (if (and (assoc id wa4e-reader--rows)
             (or (not back) (equal wa4e--history-id through)))
        (funcall move)
      (wa4e-bridge-call
       "messages.list"
       `((jid . ,jid) (limit . ,(if back (min (max 2 wa4e-history-limit) (nth 2 return))
                                   (wa4e--page-size)))
         ,@(when through `((through_id . ,through))))
       (lambda (rows)
         (when (and (= version wa4e--page-version) (equal jid wa4e--active-jid)
                    (buffer-live-p wa4e--reader))
           (with-current-buffer wa4e--reader
             (when (equal origin (alist-get 'id (wa4e-reader-message)))
               (if (not (cl-find id rows :key (lambda (m) (alist-get 'id m)) :test #'equal))
                   (message "WA · Message unavailable in the local archive")
                 (setq wa4e--history-id through wa4e--messages rows)
                 (wa4e-reader-render rows)
                 (wa4e--reader-title)
                 (funcall move))))))
       #'wa4e--error))))

(defun wa4e-follow-quote ()
  "Jump to the quoted message, including earlier cached pages."
  (interactive)
  (wa4e--visit-message (or (alist-get 'quoted_id (wa4e-reader-message))
                           (user-error "This message has no quote")) nil))

(defun wa4e-quote-back ()
  "Return to the message that quoted the original."
  (interactive)
  (wa4e--visit-message (or (caar wa4e--quote-trail)
                           (user-error "No previous quote")) t))

(defun wa4e--draft-pane ()
  "Return the selected frame's draft pane for the active conversation."
  (wa4e--window (gethash wa4e--active-jid wa4e-compose--buffers)))

(defun wa4e--hide-draft (&optional draft retire)
  "Hide DRAFT or the active conversation's draft on this frame.
When RETIRE is non-nil, remove all views of a draft about to be killed."
  (let* ((tracked wa4e--draft-window)
         (windows (if draft (get-buffer-window-list draft nil retire)
                    (list (wa4e--draft-pane)))))
    (when (or (not (window-live-p tracked)) (memq tracked windows))
      (setq wa4e--draft-window nil))
    (dolist (win windows)
      (when (and (window-live-p win)
                 (or (not draft) (eq (window-buffer win) draft))
                 (buffer-local-value 'wa4e-compose-jid (window-buffer win)))
        (cond
         ((and (window-parameter win 'wa4e-draft-split)
               (eq t (window-deletable-p win)))
          (delete-window win))
         ((and (or (eq win tracked) (window-parameter win 'wa4e-draft-single))
               (buffer-live-p wa4e--reader)
               (not (window-dedicated-p win)))
          (set-window-buffer win wa4e--reader))
         (t (switch-to-prev-buffer win t)))))))

(defun wa4e--side-by-side-p (head reader)
  "Return non-nil for the managed horizontal split of HEAD and READER."
  (and head reader (window-parameter reader 'wa4e-reader-split)
       (eq (window-right head) reader)))

(defun wa4e--resize-index (delta)
  "Adjust the inbox by DELTA columns, leaving other layouts alone."
  (let ((head (wa4e--window wa4e--headers)))
    (unless (wa4e--side-by-side-p head (wa4e--window wa4e--reader))
      (user-error "Open a conversation beside the inbox first"))
    (window-resize head (max (- 32 (window-total-width head)) delta) t)
    (wa4e--render-headers)))

(defun wa4e-index-grow ()
  "Give the inbox five more columns."
  (interactive) (wa4e--resize-index 5))

(defun wa4e-index-shrink ()
  "Give the inbox five fewer columns."
  (interactive) (wa4e--resize-index -5))

(defun wa4e--reader-style ()
  "Match the reader's heading and names to the restrained inbox palette."
  (setq-local hl-line-range-function #'wa4e-reader-heading-range
              hl-line-face 'wa4e-inbox-selection)
  (face-remap-set-base 'hl-line 'wa4e-inbox-selection)
  (hl-line-mode 1)
  (face-remap-set-base 'header-line 'wa4e-inbox-bar)
  (face-remap-set-base 'wa4e-reader-sender 'wa4e-inbox-accent)
  (face-remap-set-base 'wa4e-reader-self 'wa4e-unread)
  (face-remap-set-base 'wa4e-reader-day 'wa4e-inbox-preview)
  (face-remap-set-base 'wa4e-reader-quote 'wa4e-inbox-preview))

(add-hook 'wa4e-view-mode-hook #'wa4e--reader-style)

(defun wa4e--show-reader ()
  (unless (buffer-live-p wa4e--reader)
    (setq wa4e--reader (generate-new-buffer "*wa4e conversation*"))
    (with-current-buffer wa4e--reader (wa4e-view-mode)))
  (or (wa4e--window wa4e--reader)
      (let* ((head (or (wa4e--window wa4e--headers) (selected-window)))
             (width (window-total-width head))
             (side (if (eq wa4e-split 'auto)
                       (if (>= width 126) 'right 'below) wa4e-split))
             (split (unless (eq side 'single)
                      (ignore-errors
                        (split-window head (if (eq side 'right)
                                               (min (max 32 wa4e-index-width) (/ width 2))
                                             (min 13 (/ (window-total-height head) 3)))
                                      side))))
             (win (or split head)))
        (set-window-buffer win wa4e--reader)
        (set-window-parameter win 'wa4e-reader-split (and split t))
        (set-window-parameter win 'wa4e-reader-single (not split))
        win)))

(defun wa4e--open (chat &optional keep-focus through-id)
  (wa4e--hide-draft)
  (when wa4e--preview-chat-timer
    (cancel-timer wa4e--preview-chat-timer)
    (setq wa4e--preview-chat-timer nil))
  (setq wa4e--chat chat wa4e--active-jid (alist-get 'jid chat)
        wa4e--history-id through-id wa4e--messages nil wa4e--typing nil
        wa4e--last-read nil)
  (let ((win (wa4e--show-reader)))
    (unless keep-focus (select-window win))
    (with-current-buffer wa4e--reader
      (setq wa4e--quote-trail nil)
      (when (and (not through-id) (not keep-focus))
        (setq wa4e--messages (cdr (assoc wa4e--active-jid wa4e--recent-pages)))
        (if wa4e--messages (cl-incf wa4e-metrics--hit) (cl-incf wa4e-metrics--miss)))
      (wa4e-reader-render wa4e--messages)
      (wa4e--reader-title))
    (when (buffer-live-p wa4e--headers)
      (with-current-buffer wa4e--headers
        (let ((pos (point)))
          (goto-char (point-min))
          (unless (wa4e--goto-chat wa4e--active-jid) (goto-char pos)))))
    (wa4e--render-headers)
    ;; When holding j/k in the index, render only the chat we settle on.
    ;; Explicitly opening a chat or following a search result stays immediate.
    (if (and keep-focus (wa4e-bridge-live-p))
        (let ((version (cl-incf wa4e--page-version)))
          (setq wa4e--preview-chat-timer
                (run-at-time
                 0.045 nil
                 (lambda ()
                   (setq wa4e--preview-chat-timer nil)
                   (when (and (= version wa4e--page-version) (wa4e-bridge-live-p)
                              (wa4e--window wa4e--reader))
                     (wa4e--fetch-page))))))
      (wa4e--fetch-page))
    (wa4e--update-presence)
    win))

(defun wa4e-open ()
  "Read the conversation at point."
  (interactive)
  (wa4e--open (wa4e--at-header)))

(defun wa4e--step (step &optional unread)
  (let ((view (eq (current-buffer) wa4e--reader))
        (preview (wa4e--window wa4e--reader)))
    (unless (buffer-live-p wa4e--headers) (user-error "Open the inbox first"))
    (let ((target
           (with-current-buffer wa4e--headers
             (let ((pos (point)) found)
               (when view
                 (goto-char (point-min))
                 (unless (wa4e--goto-chat wa4e--active-jid) (goto-char pos)))
               (while (and (not found) (= 0 (forward-line step)) (wa4e--row))
                 (when (or (not unread) (wa4e--unread-p (wa4e--row)))
                   (setq found (wa4e--row))))
               (unless found
                 (goto-char pos)
                 (user-error "No more matching conversations"))
               found))))
      (when preview (wa4e--open target (not view))))))

(defun wa4e-next () "Move to the next chat." (interactive) (wa4e--step 1))
(defun wa4e-previous () "Move to the previous chat." (interactive) (wa4e--step -1))
(defun wa4e-next-unread () "Move to the next unread chat." (interactive) (wa4e--step 1 t))
(defun wa4e-previous-unread () "Move to the previous unread chat." (interactive) (wa4e--step -1 t))

(defun wa4e--edge (bottom)
  "Go to the first chat or, when BOTTOM, the last, following an open preview."
  (goto-char (if bottom (point-max) (point-min)))
  (when bottom (forward-line -1))
  (when (and (wa4e--row) (wa4e--window wa4e--reader))
    (wa4e--open (wa4e--row) t)))

(defun wa4e-first-chat () "Go to the first chat." (interactive) (wa4e--edge nil))
(defun wa4e-last-chat () "Go to the last chat." (interactive) (wa4e--edge t))

(defun wa4e-preview-scroll-down ()
  "Read one page further in the conversation, keeping the current pane."
  (interactive)
  (with-selected-window (or (wa4e--window wa4e--reader) (user-error "Open a chat first"))
    (scroll-up-command)))

(defun wa4e-preview-scroll-up ()
  "Read one page earlier in the conversation, keeping the current pane."
  (interactive)
  (with-selected-window (or (wa4e--window wa4e--reader) (user-error "Open a chat first"))
    (scroll-down-command)))

(defun wa4e-reader-headers-command (&optional command)
  "Run a triage COMMAND for the open conversation and follow the selection.
Never stage a mark for a different row if the active chat was filtered out."
  (interactive)
  (unless (and (eq (current-buffer) wa4e--reader) (buffer-live-p wa4e--headers))
    (user-error "Open a conversation first"))
  (let* ((action (or command (lookup-key wa4e-headers-mode-map (this-command-keys-vector))))
         (target
          (with-current-buffer wa4e--headers
            (unless (or (wa4e--goto-chat wa4e--active-jid)
                        (memq action '(wa4e-bookmark-jump wa4e-bookmark-edit
                                       wa4e-search wa4e-toggle-unread
                                       wa4e-execute-marks wa4e-unmark-all
                                       wa4e-toggle-visible-selections wa4e-bulk-action)))
              (user-error "The open chat is outside this view"))
            (call-interactively action)
            (wa4e--row))))
    (cond ((null target) (wa4e-close-view))
          ((not (equal (alist-get 'jid target) wa4e--active-jid))
           (wa4e--open target)))))

(defun wa4e-switch-pane ()
  "Switch between headers and conversation."
  (interactive)
  (cond
   ((eq (current-buffer) wa4e--headers)
    (if (and (wa4e--window wa4e--reader)
             (equal wa4e--active-jid (alist-get 'jid (wa4e--row))))
        (select-window (wa4e--window wa4e--reader))
      (wa4e-open)))
   ((and (derived-mode-p 'wa4e-compose-mode) (wa4e--window wa4e--reader))
    (select-window (wa4e--window wa4e--reader)))
   ((wa4e--window wa4e--headers) (select-window (wa4e--window wa4e--headers)))
   (t (wa4e))))

(defun wa4e--compose-finished (jid sent-p)
  (let* ((draft (current-buffer))
         (focus (eq draft (window-buffer (selected-window)))))
    ;; An obsolete layout must not strand an already cleared composer.
    (unwind-protect
        (wa4e--hide-draft draft (not (wa4e-compose-draft-p jid)))
      (when (and (eq draft (gethash jid wa4e-compose--buffers))
                 (not wa4e-compose--pending) (not (wa4e-compose-draft-p jid)))
        (kill-buffer draft)))
    (when (and focus (wa4e--window wa4e--reader))
      (select-window (wa4e--window wa4e--reader))))
  (when (and sent-p (equal jid wa4e--active-jid)) (setq wa4e--history-id nil))
  (wa4e--render-headers)
  (when sent-p
    (wa4e-refresh)
    (message "WA · %s" (if wa4e-bridge-fixture "Demo reply saved locally" "Sent"))))

(defvar-keymap wa4e-draft-review-mode-map
  "x" #'wa4e-draft-review-close
  "u" #'wa4e-draft-review-keep
  "q" #'wa4e-draft-review-cancel
  "j" #'next-line
  "k" #'previous-line)

(define-derived-mode wa4e-draft-review-mode special-mode "WA Draft Review"
  "Review drafts with recent matching sent copies.  No action sends text."
  (buffer-disable-undo)
  (setq-local truncate-lines t bidi-paragraph-direction 'left-to-right
              header-line-format
              "  Sent matches (7 days)   u Keep this draft   x Close listed drafts   q Cancel"))

(defun wa4e-draft-review-cancel ()
  "Dismiss the review without touching drafts."
  (interactive)
  (quit-window t))

(defun wa4e-draft-review-keep ()
  "Remove this draft from the cleanup list, keeping it in the composer."
  (interactive)
  (let ((inhibit-read-only t))
    (beginning-of-line)
    (when (get-text-property (point) 'wa4e-candidate)
      (delete-region (point) (line-beginning-position 2))
      (when (and (eobp) (not (bobp))) (forward-line -1)))))

(defun wa4e--draft-current-p (candidate)
  "Return non-nil if CANDIDATE is still an untouched draft in this session."
  (pcase-let ((`(,buf ,session ,snapshot ,uncertain) candidate))
    (and (buffer-live-p buf) (eq session (wa4e-bridge-session))
         (with-current-buffer buf
           (and (eq buf (gethash wa4e-compose-jid wa4e-compose--buffers))
                (eq session wa4e-compose--session) (not wa4e-compose--pending)
                (eq uncertain wa4e-compose--uncertain)
                (wa4e-compose--unchanged-p snapshot))))))

(defun wa4e-draft-review-close ()
  "Close listed duplicates, skipping drafts edited or sent since review."
  (interactive)
  (unless (derived-mode-p 'wa4e-draft-review-mode) (user-error "Open the draft review first"))
  (let ((closed 0) (skipped 0))
    (goto-char (point-min))
    (while (not (eobp))
      (let ((candidate (get-text-property (point) 'wa4e-candidate)))
        (if (not (wa4e--draft-current-p candidate)) (cl-incf skipped)
          (with-current-buffer (car candidate)
            (let ((wa4e-compose--closing t))
              (if (kill-buffer (current-buffer)) (cl-incf closed) (cl-incf skipped))))))
      (forward-line 1))
    (quit-window t)
    (wa4e--render-headers)
    (message "WA · Closed %d matching drafts, skipped %d changed or unavailable" closed skipped)))

(defun wa4e--review-sent-drafts (hits candidates)
  "Show matching HITS from the local cache alongside their draft CANDIDATES."
  (let (rows)
    (dolist (hit hits)
      (let ((candidate (gethash (alist-get 'jid hit) candidates)))
        (when (and candidate (wa4e--draft-current-p candidate))
          (with-current-buffer (car candidate)
            (save-restriction
              (widen)
              (push (propertize
                     (format "  %s   %s   %s\n"
                             (format-time-string "%d %b %H:%M" (alist-get 'ts hit))
                             (wa4e-compose--label wa4e-compose--name 32)
                             (wa4e-compose--label
                              (buffer-substring-no-properties
                               (point-min) (min (point-max) (+ 192 (point-min)))) 100))
                     'wa4e-candidate candidate)
                    rows))))))
    (if (not rows) (message "WA · No drafts matching sent messages in the last 7 days")
      (let ((buffer (get-buffer-create "*wa4e sent drafts*")))
        (with-current-buffer buffer
          (wa4e-draft-review-mode)
          (let ((inhibit-read-only t))
            (erase-buffer)
            (mapc #'insert (nreverse rows))
            (goto-char (point-min))
            (set-buffer-modified-p nil)))
        (pop-to-buffer buffer)))))

(defun wa4e-cleanup-drafts ()
  "Review drafts with an identical outgoing message in the last seven days.
Check the local cache only.  An older draft has no reliable send timestamp,
so a repeated phrase needs review before the draft is closed."
  (interactive)
  (unless (and (wa4e-bridge-session) (wa4e-bridge-wacli-p))
    (user-error "Open the wacli inbox first"))
  (let ((session (wa4e-bridge-session)) (candidates (make-hash-table :test #'equal))
        queries)
    (dolist (buf (hash-table-values wa4e-compose--buffers))
      (when (buffer-live-p buf)
        (with-current-buffer buf
          (when (and (eq session wa4e-compose--session) (not wa4e-compose--pending))
            (cond
             ((not (wa4e-compose-draft-p wa4e-compose-jid))
              (unless (get-buffer-window buf t) (kill-buffer buf)))
             ((and (> (buffer-size) 0) (not wa4e-compose-image)
                   (not wa4e-compose--attempt))
              (save-restriction
                (widen)
                (puthash wa4e-compose-jid
                         (list buf session (cons (buffer-chars-modified-tick) wa4e-compose--reply)
                               wa4e-compose--uncertain)
                         candidates)
                (push `((jid . ,wa4e-compose-jid)
                        (digest . ,(secure-hash 'sha256
                                                (encode-coding-string
                                                 (buffer-substring-no-properties
                                                  (point-min) (point-max)) 'utf-8-unix)))
                        ,@(when wa4e-compose--reply
                            `((reply_to . ,(alist-get 'id wa4e-compose--reply)))))
                      queries))))))))
    (if (not queries) (message "WA · No draft text to check")
      (wa4e-bridge-call "drafts.check" `((drafts . ,(vconcat queries)))
                        (lambda (hits) (wa4e--review-sent-drafts hits candidates))
                        #'wa4e--error))))

(defun wa4e--show-draft (buf)
  "Attach draft BUF to the selected reader without changing its contents."
  (let* ((existing (wa4e--window buf))
         (split (unless existing
                  (ignore-errors (split-window (selected-window) -7 'below)))))
    (setq wa4e--draft-window (or existing split (selected-window)))
    (unless existing
      (set-window-parameter wa4e--draft-window 'wa4e-draft-split (and split t))
      (set-window-parameter wa4e--draft-window 'wa4e-draft-single (not split)))
    (set-window-buffer wa4e--draft-window buf)
    (select-window wa4e--draft-window)))

(defun wa4e-compose (&optional quote)
  "Write to this chat.  With prefix QUOTE, reply to the selected message."
  (interactive "P")
  (when (eq (current-buffer) wa4e--headers) (wa4e-open))
  (unless (and wa4e--active-jid (eq (current-buffer) wa4e--reader))
    (user-error "Select a conversation first"))
  (let ((reply (when quote (or (wa4e-reader-message)
                               (user-error "Select a message to quote")))))
    (wa4e--show-draft (wa4e-compose-buffer wa4e--chat reply))))

(defun wa4e-reply ()
  "Quote the selected message and edit a reply."
  (interactive) (wa4e-compose t))

(defun wa4e-react (&optional emoji)
  "Send EMOJI as a reaction to the message at point."
  (interactive)
  (wa4e-bridge-require-write)
  (let* ((msg (or (wa4e-reader-message) (user-error "Select a message")))
         (jid (alist-get 'chat_jid msg))
         (chat wa4e--chat)
         (session (wa4e-bridge-session))
         (emoji (or emoji (completing-read "Reaction: " '("👍" "❤️" "😂" "🙏" "🎉" "👎")
                                           nil nil nil t)))
         (size (wa4e-compose--group-size jid chat))
         (prompt (wa4e-compose--send-prompt size (wa4e--name chat) jid emoji)))
    (when (string-blank-p emoji) (user-error "Choose a reaction"))
    (when (and (eq session (wa4e-bridge-session)) (or (not prompt) (y-or-n-p prompt)))
      (unless (and (eq session (wa4e-bridge-session))
                   (equal size (wa4e-compose--group-size jid chat)))
        (user-error "The chat or session changed. Review before reacting"))
      (wa4e-bridge-require-write)
      (wa4e-bridge-call
       "message.react"
       (wa4e-compose--guard-group
        `((jid . ,jid) (id . ,(alist-get 'id msg)) (emoji . ,emoji)) size prompt)
       (lambda (_) (message "WA · Reaction accepted"))
       #'wa4e--error))))

(defun wa4e--choose (prompt choices callback)
  "Offer CHOICES outside the bridge process filter, in the original session."
  (let ((session (wa4e-bridge-session)))
    (if (null choices) (message "WA · No matches")
      (run-at-time
       0 nil
       (lambda ()
         (when (eq session (wa4e-bridge-session))
           (with-local-quit
             (let* ((completion-extra-properties '(:display-sort-function identity))
                    (key (completing-read prompt choices nil t nil t))
                    (choice (cdr (assoc key choices))))
               (when (and choice (eq session (wa4e-bridge-session)))
                 (funcall callback choice))))))))))

(defun wa4e--chat-choice (chat)
  (cons (format "%s  <%s>" (wa4e--name chat) (wa4e--plain (alist-get 'jid chat))) chat))

(defun wa4e-jump ()
  "Jump to any conversation, including archived chats."
  (interactive)
  (wa4e--choose "Chat: " (mapcar #'wa4e--chat-choice (wa4e--all-chats)) #'wa4e--open))

(defun wa4e-compose-new ()
  "Start a conversation with a synced contact or an existing chat."
  (interactive)
  (if (and (wa4e-bridge-wacli-p) (not wa4e--connected))
      (wa4e--choose "Write offline to: " (mapcar #'wa4e--chat-choice (wa4e--all-chats))
                    (lambda (chat) (wa4e--open chat) (wa4e-compose)))
    (wa4e-bridge-call
   "contacts.search" '((query . ""))
   (lambda (contacts)
     (let ((seen (make-hash-table :test #'equal)) items)
       (dolist (chat (append wa4e--chats contacts))
         (let ((jid (alist-get 'jid chat)))
           (unless (gethash jid seen)
             (puthash jid t seen)
             (push (wa4e--chat-choice chat) items))))
       (wa4e--choose "Write to: " (nreverse items)
                     (lambda (chat) (wa4e--open chat) (wa4e-compose)))))
   #'wa4e--error)))

(defun wa4e--show-hit (hit)
  (let ((chat (wa4e--by-jid (alist-get 'chat_jid hit))))
    (unless chat (user-error "Conversation unavailable. Refresh and try again"))
    (wa4e--open chat nil (alist-get 'id hit))))

(defun wa4e-search-messages (text)
  "Search locally stored messages across chats for literal TEXT."
  (interactive (list (read-string "Message contains: " nil t)))
  (when (string-blank-p text) (user-error "Enter text to search for"))
  (wa4e-bridge-call
   "messages.search" `((query . ,text))
   (lambda (hits)
     (let ((n 0))
       (wa4e--choose
        "Open result: "
        (mapcar
         (lambda (m)
           (let* ((chat (wa4e--by-jid (alist-get 'chat_jid m)))
                  (excerpt (wa4e--plain (alist-get 'text m))))
             (cons (format "%3d  %s  %s  %s"
                           (cl-incf n) (format-time-string "%d %b %H:%M" (alist-get 'ts m))
                           (wa4e--name chat) excerpt)
                   m))) hits)
        #'wa4e--show-hit)))
   #'wa4e--error))

(defun wa4e--clear-qr ()
  (when (buffer-live-p wa4e--qr)
    (when-let* ((win (wa4e--window wa4e--qr)))
      (quit-window nil win))
    (kill-buffer wa4e--qr))
  (setq wa4e--qr nil))

(defun wa4e--pair-qr (lines)
  ;; qrterminal's white modules use the foreground (full block).
  (unless (buffer-live-p wa4e--qr)
    (setq wa4e--qr (generate-new-buffer "*wa4e link device*"))
    (with-current-buffer wa4e--qr
      (special-mode)
      (buffer-disable-undo)
      (setq-local truncate-lines t bidi-paragraph-direction 'left-to-right
                  line-spacing 0 display-line-numbers nil
                  header-line-format " WhatsApp → Linked devices → Link a device")))
  (with-current-buffer wa4e--qr
    (let ((inhibit-read-only t))
      (erase-buffer)
      (dolist (line lines)
        (insert (propertize line 'face '(:background "black" :foreground "white"
                                          :inherit fixed-pitch)) "\n"))
      (goto-char (point-min))
      (set-buffer-modified-p nil)))
  (unless (wa4e--window wa4e--qr) (pop-to-buffer-same-window wa4e--qr)))

(defun wa4e--typing-event (data)
  (when (equal wa4e--active-jid (alist-get 'chat data))
    (when wa4e--typing-timer (cancel-timer wa4e--typing-timer))
    (setq wa4e--typing
          (when (equal "composing" (alist-get 'state data))
            (concat (wa4e--plain (alist-get 'sender_name data))
                    (if (equal (alist-get 'media data) "audio")
                        " is recording…" " is typing…"))))
    (wa4e--reader-title)
    (setq wa4e--typing-timer
          (run-at-time 8 nil (lambda ()
                               (setq wa4e--typing nil)
                               (wa4e--reader-title))))))

(defun wa4e--event (event data)
  (pcase event
    ((or "message.confirmed" "message.failed")
     (if-let* ((attempt (alist-get 'attempt_id data)))
         (when (or (alist-get 'id data) (equal event "message.failed"))
           (wa4e-outbox-result (alist-get 'jid data) attempt
                               (if (equal event "message.failed") "failed" "sent")))
       (when (equal event "message.confirmed") (wa4e-compose-confirm-copy data))))
    ("ready"
     (when (alist-get 'paired data)
       (wa4e--set-status (if (alist-get 'cache data) "Cache · connecting" "Connecting"))
       (wa4e-outbox-check)
       (wa4e--fetch-headers)))
    ("cache.loading"
     (wa4e--set-status (format "Indexing · %d" (or (alist-get 'count data) 0))))
    ("cache.synced"
     (let ((fresh (not wa4e--connected))
           (changed (alist-get 'changed data)))
       (if (alist-get 'full data) (setq wa4e--recent-pages nil)
         (dolist (jid changed)
           (setq wa4e--recent-pages (assoc-delete-all jid wa4e--recent-pages))))
       (setq wa4e--connected t wa4e--can-write (alist-get 'writable data))
       (let ((status (if wa4e--can-write "Synced" "Read only")))
         (unless (equal wa4e--status status) (wa4e--set-status status)))
       (when fresh (wa4e-outbox-check))
       (when (or fresh (alist-get 'headers data) changed)
         (wa4e--fetch-headers (and (not fresh) (not (alist-get 'full data)) changed)))
       (when (and (wa4e--window wa4e--reader)
                  (or (alist-get 'full data) (member wa4e--active-jid changed)))
         (wa4e--fetch-page 'refresh))))
    ("cache.offline"
     (setq wa4e--connected nil wa4e--can-write nil)
     (wa4e--interrupt-marks)
     (wa4e--set-status "Offline · cache")
     (wa4e--error (or (alist-get 'error data) "Archive connection lost")))
    ("unpaired" (wa4e--set-status "Unpaired"))
    ("pair.qr"
     (wa4e--set-status "Scan QR")
     (wa4e--pair-qr (alist-get 'lines data)))
    ("pair.ok" (wa4e--clear-qr) (wa4e--set-status "Linked"))
    ((or "pair.timeout" "pair.error")
     (wa4e--clear-qr)
     (wa4e--set-status "Unpaired")
     (wa4e--error (or (alist-get 'error data) "QR expired. Press L to try again")))
    ("connected"
     (wa4e--clear-qr)
     (setq wa4e--connected t wa4e--available 'unknown)
     (wa4e--set-status "Connected")
     (wa4e--update-presence)
     (wa4e--queue-refresh))
    ("sync.progress"
     (wa4e--set-status (format "Sync %d%%" (or (alist-get 'percent data) 0)))
     (wa4e--queue-refresh))
    ("sync.done" (wa4e--set-status "Connected") (wa4e--queue-refresh))
    ("appstate.waiting"
     (cl-pushnew (alist-get 'name data) wa4e--waiting :test #'equal)
     (message "WA · Open WhatsApp on your phone to resync read marks"))
    ("appstate.synced"
     (setq wa4e--waiting (delete (alist-get 'name data) wa4e--waiting))
     (wa4e--queue-refresh))
    ("typing" (wa4e--typing-event data))
    ("message"
     (let ((m (alist-get 'message data)))
       (when (and wa4e-notify (not (alist-get 'from_me m))
                  (not (and (equal wa4e--active-jid (alist-get 'chat_jid m))
                            (wa4e--window wa4e--reader) (not wa4e--history-id))))
         (let ((message-log-max nil))
           (message "WA · New message in %s" (wa4e--plain (alist-get 'chat_name data))))))
     (wa4e--queue-refresh))
    ((or "message.edited" "chats.changed") (wa4e--queue-refresh))
    ("disconnected"
     (setq wa4e--connected nil wa4e--available nil)
     (wa4e--interrupt-marks)
     (wa4e--set-status "Offline"))
    ("logged_out"
     (setq wa4e--connected nil)
     (wa4e--reset)
     (wa4e--set-status "Logged out")
     ;; Do not reuse this process for another account's drafts.
     (unless wa4e--logout-pending (wa4e-bridge-stop)))
    ((or "fatal" "error" "bridge.exit")
     (setq wa4e--connected nil wa4e--available nil wa4e--can-write nil)
     (wa4e--interrupt-marks)
     (wa4e--clear-qr)
     (wa4e--set-status (if (equal event "error") "Offline" "Stopped"))
     (wa4e--error (or (alist-get 'error data) "Bridge unavailable")))))

(defun wa4e--reset ()
  (setq wa4e--recent-pages nil)
  (wa4e-attention-stop)
  (wa4e-media-stop)
  (wa4e-ai-stop)
  (wa4e-outbox-stop)
  (wa4e-snooze-stop)
  (wa4e-reader--release-images)
  (dolist (timer (list wa4e--refresh-timer wa4e--typing-timer wa4e--preview-chat-timer))
    (when timer (cancel-timer timer)))
  (cl-incf wa4e--page-version)
  (cl-incf wa4e--list-version)
  (setq wa4e--preview-chat-timer nil wa4e--pending-headers nil wa4e--pending-page nil
        wa4e--refresh-timer nil wa4e--typing-timer nil wa4e--typing nil
        wa4e--waiting nil wa4e--available nil wa4e--connected nil wa4e--can-write nil
        wa4e--last-read nil wa4e--chat nil wa4e--active-jid nil
        wa4e--history-id nil wa4e--messages nil wa4e--chats nil
        wa4e--marks nil wa4e--selections nil wa4e--executing nil wa4e--status "Starting"
        wa4e--query wa4e--inbox-query wa4e--unread-only nil)
  (wa4e--clear-qr)
  (when (buffer-live-p wa4e--reader) (kill-buffer wa4e--reader))
  (setq wa4e--reader nil))

(defun wa4e--start (&optional fixture)
  (unless (wa4e-bridge-live-p)
    ;; A crashed helper can leave a whole session of idle drafts. Only
    ;; migrate them when reconnecting to the very same private archive.
    (let* ((drafts (seq-filter #'buffer-live-p (hash-table-values wa4e-compose--buffers)))
           (old (and drafts (not fixture) (eq wa4e-backend 'wacli)
                     (buffer-local-value 'wa4e-compose--session (car drafts))))
           (resume (and (processp old)
                        (equal (process-get old 'wa4e-cache) (wa4e-bridge--cache-path))
                        (cl-every (lambda (buf)
                                    (and (eq old (buffer-local-value 'wa4e-compose--session buf))
                                         (not (buffer-local-value 'wa4e-compose--pending buf))))
                                  drafts))))
      (unless resume (wa4e-compose-close-all))
      (wa4e--reset)
      (let ((new (wa4e-bridge-start fixture)))
        (when resume (wa4e-compose-rebind-session old new))))
    (wa4e-snooze-start)
    (wa4e-outbox-start)
    (wa4e-attention-start)
    (add-hook 'window-selection-change-functions #'wa4e--update-presence)
    (add-hook 'window-buffer-change-functions #'wa4e--update-presence)
    (add-function :after after-focus-change-function #'wa4e--update-presence))
  (unless (buffer-live-p wa4e--headers)
    (setq wa4e--headers (generate-new-buffer "*wa4e*"))
    (with-current-buffer wa4e--headers (wa4e-headers-mode)))
  (if-let* ((win (wa4e--window wa4e--headers)))
      (select-window win)
    (switch-to-buffer wa4e--headers))
  (wa4e--render-headers)
  (when (or wa4e--connected (wa4e-bridge-wacli-p)) (wa4e-refresh)))

;;;###autoload
(defun wa4e ()
  "Open WhatsApp headers.  Reuse an existing session, including the demo."
  (interactive)
  (wa4e--start))

(defun wa4e--layout-intact-p ()
  "Return non-nil for a complete WhatsApp view on the selected frame.
An intentionally single reader or a draft replacing a pane that was
too small to split is complete.  A manually orphaned reader is not."
  (let* ((head (wa4e--window wa4e--headers))
         (reader (and wa4e--active-jid (wa4e--window wa4e--reader)))
         (draft (wa4e--draft-pane))
         (panes (list head reader draft)))
    (and (memq (selected-window) panes)
         (cl-every (lambda (win) (or (memq win panes) (window-parameter win 'window-side)))
                   (window-list nil 'nomini))
         (or head (and (or reader draft)
                       (window-parameter (or reader draft) 'wa4e-reader-single)))
         (or (not wa4e--active-jid) reader
             (and draft (window-parameter draft 'wa4e-draft-single))))))

(defun wa4e--remember-layout ()
  "Remember the selected frame's WhatsApp panes, excluding unrelated buffers.
Keep a full configuration only for an intact view.  A late acknowledgement
can retire a suspended composer, so retain the reader independently too."
  (let* ((reader (wa4e--window wa4e--reader))
         (draft (wa4e--draft-pane)))
    (set-frame-parameter
     nil 'wa4e-resume
     (list :headers wa4e--headers :jid wa4e--active-jid :reader wa4e--reader
           :draft (and draft (window-buffer draft))
           :focus (cond ((eq (selected-window) draft) 'draft)
                        ((eq (selected-window) (wa4e--window wa4e--headers)) 'headers)
                        (t 'reader))
           :position (when reader
                       (with-current-buffer wa4e--reader
                         (cons (wa4e-reader--anchor (window-point reader))
                               (wa4e-reader--anchor (window-start reader)))))
           :config (and (wa4e--layout-intact-p)
                        (not (cl-some (lambda (w) (window-parameter w 'window-side))
                                      (window-list nil 'nomini)))
                        (current-window-configuration))))))

(defun wa4e--resume-layout ()
  "Resume the live list, reader and optional composer on the selected frame.
The caller owns the return layout.  Rebuild broken pairs without opening
the chat again, which would reset message history and the quote trail."
  (let* ((saved (frame-parameter nil 'wa4e-resume))
         (same (and saved (wa4e-bridge-live-p)
                    (equal wa4e--active-jid (plist-get saved :jid))))
         (config (and same (buffer-live-p wa4e--headers)
                      (eq wa4e--headers (plist-get saved :headers))
                      (eq wa4e--reader (plist-get saved :reader))
                      (plist-get saved :config)))
         (draft (and same (plist-get saved :draft)))
         (live-draft (and (buffer-live-p draft)
                          (eq draft (gethash wa4e--active-jid wa4e-compose--buffers)))))
    (unless (and (window-configuration-p config)
                 (eq (selected-frame) (window-configuration-frame config))
                 (or (not draft) live-draft)
                 (or (not wa4e--active-jid) (buffer-live-p wa4e--reader))
                 (progn (set-window-configuration config) (wa4e--layout-intact-p)))
      (let ((anchor (cl-find-if (lambda (win)
                                  (not (or (window-parameter win 'window-side)
                                           (window-dedicated-p win))))
                                (window-list nil 'nomini))))
        (unless anchor (user-error "No ordinary window for WhatsApp"))
        (select-window anchor)
        (delete-other-windows anchor))
      (let ((switch-to-buffer-obey-display-actions nil))
        (if (and (wa4e-bridge-live-p) (buffer-live-p wa4e--headers))
            (switch-to-buffer wa4e--headers)
          (wa4e)))
      (when wa4e--active-jid
        (let* ((existing (buffer-live-p wa4e--reader))
               (reader (wa4e--show-reader)))
          (select-window reader)
          (unless existing
            (wa4e-reader-render wa4e--messages)
            (wa4e--reader-title))
          (when live-draft (wa4e--show-draft draft))
          (when-let* ((focus (and same (plist-get saved :focus)))
                      (win (wa4e--window
                            (pcase focus
                              ('headers wa4e--headers)
                              ('draft (if live-draft draft wa4e--reader))
                              (_ wa4e--reader)))))
            (select-window win)))))
    (when live-draft (setq wa4e--draft-window (wa4e--window draft)))
    (wa4e--render-headers)
    (when-let* ((reader (wa4e--window wa4e--reader)))
      ;; Rendering or resizing while suspended can move a message's offsets.
      (when-let* ((pos (and same (plist-get saved :position))))
        (with-current-buffer wa4e--reader
          (when-let* ((cursor (wa4e-reader--resolve (car pos))))
            (set-window-point reader cursor))
          (when-let* ((start (wa4e-reader--resolve (cdr pos))))
            (set-window-start reader start t))))
      (wa4e--fetch-page 'refresh))
    (set-frame-parameter nil 'wa4e-resume nil)))

(defun wa4e--restore-layout ()
  "Return to the windows saved by `wa4e-toggle' on this frame."
  (when-let* ((before (frame-parameter nil 'wa4e-return)))
    (set-window-configuration before)
    (set-frame-parameter nil 'wa4e-return nil)
    (wa4e--update-presence)
    t))

;;;###autoload
(defun wa4e-toggle ()
  "Toggle the full-frame WhatsApp view and this frame's previous layout.
Keep the connection, filters, reader position and unsent draft intact."
  (interactive)
  (cond
   (wa4e-toggle-function (funcall wa4e-toggle-function))
   ((wa4e--layout-intact-p)
    (if (frame-parameter nil 'wa4e-return)
        (progn (wa4e--remember-layout) (wa4e--restore-layout))
      (wa4e-quit)))
   (t
    (let ((before (current-window-configuration)))
      (condition-case err
          (progn
            (when (or (wa4e--window wa4e--headers)
                      (wa4e--window wa4e--reader)
                      (wa4e--draft-pane))
              (wa4e--remember-layout))
            (wa4e--resume-layout)
            (unless (frame-parameter nil 'wa4e-return)
              (set-frame-parameter nil 'wa4e-return before)))
        ((error quit)
         (set-window-configuration before)
         (signal (car err) (cdr err))))))))

;;;###autoload
(defun wa4e-demo ()
  "Try WhatsApp with synthetic chats in a disposable, offline account."
  (interactive)
  (when (and (wa4e-bridge-live-p) (not wa4e-bridge-fixture))
    (wa4e-stop))
  (wa4e--start wa4e--fixture))

;;;###autoload
(defun wa4e-login ()
  "Ask WhatsApp for a QR code to link this Emacs installation."
  (interactive)
  (when (or (wa4e-bridge-wacli-p) (eq wa4e-backend 'wacli))
    (user-error (if (eq wa4e-ssh-host 'local)
                    "Run wacli auth and wacli sync --follow, then M-x wa4e"
                  "wacli uses the server's linked device. Open M-x wa4e")))
  (when wa4e-bridge-fixture (user-error "Use M-x wa4e-stop to exit the demo first"))
  (wa4e)
  (wa4e-bridge-call "pair.start" nil nil #'wa4e--error))

(defun wa4e-status ()
  "Show the current account connection and sync status."
  (interactive)
  (wa4e-bridge-call
   "status" nil
   (lambda (data)
     (if (alist-get 'cache data)
         (let ((last (alist-get 'last_ok data))
               (updated (alist-get 'updated data)))
           (message "WA · %s · %s · %s"
                    wa4e--status (wa4e--plain (alist-get 'detail data))
                    (cond (last (format-time-string "Archive checked %F %T" last))
                          (updated (format-time-string "Cache updated %F %T" updated))
                          (t "No completed sync"))))
       (message "WA · %s · %s · %s%s"
              (cond (wa4e-bridge-fixture "demo")
                    ((alist-get 'paired data) "linked") (t "unpaired"))
              wa4e--status (if (alist-get 'synced data) "synced" "sync incomplete")
              (if wa4e--waiting " · open the phone app to sync marks" ""))))
   #'wa4e--error))

(defun wa4e-logout ()
  "Unlink this device and clear local session and message rows."
  (interactive)
  (when (wa4e-bridge-wacli-p)
    (user-error "Use M-x wa4e-stop. The shared wacli session stays paired"))
  (when wa4e-bridge-fixture (user-error "Use M-x wa4e-stop to exit the demo"))
  (when (and (wa4e-bridge-live-p)
             (yes-or-no-p "Unlink device and delete local session and messages, even if offline? "))
    (wa4e-compose-close-all)
    (setq wa4e--logout-pending t)
    (wa4e-bridge-call
     "logout" nil
     (lambda (_) (setq wa4e--logout-pending nil) (wa4e-bridge-stop))
     (lambda (err)
       (setq wa4e--logout-pending nil)
       (wa4e-bridge-stop)
       (wa4e--error err)))))

(defun wa4e-close-view ()
  "Return to the headers, keeping chat drafts."
  (interactive)
  (wa4e--hide-draft)
  (when-let* ((win (wa4e--window wa4e--reader)))
    (cond ((and (window-parameter win 'wa4e-reader-split)
                (window-deletable-p win))
           (delete-window win))
          ((buffer-live-p wa4e--headers) (set-window-buffer win wa4e--headers))
          (t (quit-window nil win))))
  (setq wa4e--active-jid nil wa4e--messages nil wa4e--chat nil)
  (cl-incf wa4e--page-version)
  ;; The text properties and layout cache also retain the messages.
  ;; M-s w suspends a view separately and keeps its place for resuming.
  (when (buffer-live-p wa4e--reader)
    (with-current-buffer wa4e--reader
      (setq wa4e--quote-trail nil)
      (wa4e-reader-render nil)))
  (when-let* ((win (wa4e--window wa4e--headers))) (select-window win))
  (wa4e--render-headers)
  (wa4e--update-presence))

(defun wa4e-quit ()
  "Hide WhatsApp, keeping drafts, marks and the bridge running."
  (interactive)
  (wa4e-close-view)
  (unless (wa4e--restore-layout)
    (when-let* ((win (wa4e--window wa4e--headers))) (quit-window nil win))))

(defun wa4e-stop ()
  "Disconnect and close the UI without unlinking the device."
  (interactive)
  (wa4e-compose-close-all)
  (wa4e-quit)
  (dolist (frame (frame-list))
    (set-frame-parameter frame 'wa4e-return nil)
    (set-frame-parameter frame 'wa4e-resume nil))
  (remove-hook 'window-selection-change-functions #'wa4e--update-presence)
  (remove-hook 'window-buffer-change-functions #'wa4e--update-presence)
  (remove-function after-focus-change-function #'wa4e--update-presence)
  (wa4e-bridge-stop)
  (wa4e--reset)
  (when (buffer-live-p wa4e--headers) (kill-buffer wa4e--headers))
  (setq wa4e--headers nil))

(defun wa4e--refresh-live-ui ()
  "Refresh both panes after reloading the source files."
  (dolist (buf (hash-table-values wa4e-compose--buffers))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (when (derived-mode-p 'wa4e-compose-mode)
          (wa4e-compose--update-header)))))
  ;; Older sessions may still hold original full-resolution image specs.
  (wa4e-reader--release-images)
  (when (buffer-live-p wa4e--reader)
    (with-current-buffer wa4e--reader
      (when (fboundp 'image-flush)
        (dolist (pair wa4e-reader--previews) (ignore-errors (image-flush (cdr pair) t))))
      (setq wa4e-reader--previews nil wa4e-reader--layouts nil)))
  (wa4e-snooze-start)
  (wa4e-outbox-start)
  (wa4e-attention-start)
  (let ((head (wa4e--window wa4e--headers))
        (reader (wa4e--window wa4e--reader)))
    ;; Migrate the old default split once. Preserve manually sized windows.
    (when (and (wa4e--side-by-side-p head reader) (= (window-total-width head) 56))
      (ignore-errors (wa4e--resize-index (- wa4e-index-width 56)))))
  (wa4e--refresh-inbox-style)
  (when (and wa4e--active-jid (buffer-live-p wa4e--reader))
    (with-current-buffer wa4e--reader
      (wa4e--reader-style)
      (setq wa4e--messages (wa4e--bound-history wa4e--messages nil
                                                (alist-get 'id (wa4e-reader-message))))
      (wa4e-reader-render wa4e--messages t)
      (wa4e--reader-title))))

(defun wa4e-help ()
  "Display the WhatsApp keyboard reference."
  (interactive)
  (with-help-window "*wa4e keys*"
    (princ "WhatsApp in Emacs\n\n")
    (dolist (section
             '(("Headers"
                "n p / j k   Next or previous chat     ] [ Next or previous unread"
                "RET / l     Read chat                 M   Jump to chat"
                "g g / G     First or last chat        J/K Scroll preview"
                "C-- / C-+   Shrink or grow the inbox   L   Pair (standalone)")
               ("Bookmarks"
                "b i         Inbox                     b a All chats"
                "b d / b g   Direct or group           b c Communities"
                "b C         Channels                  b s Snoozed until"
                "b t         Today                     b w Last 7 days"
                "b 1 .. b 6  Last 1 to 6 days          b u Toggle unread"
                "b A / b W   Archived or drafts        b m Marked chats")
               ("Conversation"
                "j/k  M-j/k  Next or previous message  g j/k   Move by screen line"
                "g g / G     First loaded or latest    g u     First unread (estimate)"
                "g q / g b   Follow a quote or return  L       Load earlier messages"
                "RET         Open link, quote or file  d/M-a   Download"
                "g [ / g ]   Previous or next media    v/A     Preview image"
                "M-y / M-h   Copy or select message    +       React"
                "C-s         Search loaded text        R   Quote message")
               ("Both"
                "n / p       Next or previous chat     ] / [   Next or previous unread"
                "o / O       WhatsApp app or Web       M / N   Find or start chat"
                "t  or m m   Select and advance        T       Select or clear view"
                "X i / X u   Read or unread selected   X z/Z   Snooze or wake selected"
                "i / r       Stage read and advance    m u Stage unread"
                "u / m U     Unmark one or all         x   Apply marks"
                "z           Quick snooze              Z   Choose time or unsnooze"
                "b / B       Open or edit a bookmark   U   Toggle unread"
                "s           Filter headers            S   Search messages"
                "c           Write or resume a draft   C   Choose recipient"
                "a           Toggle attention view     f   Flag for Today"
                "W           Follow up on a sent message or clear a watch"
                "TAB         Focus group replies or return     y Switch pane"
                "g o         Outbox                    . / g r Refresh"
                "g v / g V   Play voice / transcribe (if configured)"
                "M-s w       Toggle WhatsApp and previous windows"
                "M-x wa4e-diagnostics   Local memory and request counts"
                "q           Back or hide WhatsApp     Q   Disconnect")
               ("Optional AI in reader · set wa4e-ai-command to enable"
                "G           Catch up when enabled     g G     Latest"
                "g a / g D   Actions / decisions       g T     Translate"
                "g R         Draft a reply             g ?     Ask"
                "All requests need approval. Nothing is sent to WhatsApp.")
               ("Draft"
                "C-c C-c     Send                      C-c C-k   Keep draft"
                "C-c C-y     Paste image               C-c C-x Remove image"
                "C-c e       Insert emoji              M-s :     Insert emoji"
                "g d         Review drafts matching recent sent messages (from inbox or reader)"
                "C-c C-d     Discard                   C-c C-q   Unquote"
                "C-c C-o     Focus conversation")))
      (princ (propertize (car section) 'face 'wa4e-title))
      (princ "\n")
      (dolist (line (cdr section)) (princ (concat "  " line "\n")))
      (princ "\n"))
    (princ "Search terms   is:unread   is:group   is:direct   is:archived\n")
    (princ "               today   after:2d   is:community   is:channel   is:snoozed   is:draft   is:marked\n")))

(defvar-keymap wa4e-headers-mode-map
  "n" #'wa4e-next "j" #'wa4e-next "p" #'wa4e-previous "k" #'wa4e-previous
  "RET" #'wa4e-open
  "/" #'wa4e-search "S" #'wa4e-search-messages "C" #'wa4e-compose-new
  "TAB" #'wa4e-switch-pane "?" #'wa4e-help
  "L" #'wa4e-login "q" #'wa4e-quit "Q" #'wa4e-stop)

(defvar-keymap wa4e-view-mode-map
  "j" #'wa4e-reader-next "k" #'wa4e-reader-previous
  "M-n" #'wa4e-next "M-p" #'wa4e-previous "G" #'wa4e-latest
  "RET" #'wa4e-reader-open "d" #'wa4e-reader-download "v" #'wa4e-reader-preview
  "S" #'wa4e-search-messages
  "C" #'wa4e-compose-new "R" #'wa4e-reply "+" #'wa4e-react
  "TAB" #'wa4e-switch-pane "?" #'wa4e-help
  "q" #'wa4e-close-view "Q" #'wa4e-stop)

;; Update both existing maps in place.  A defvar-keymap alone retains
;; the old bindings in a running Spacemacs daemon after a source reload.
(defun wa4e--install-keys ()
  "Install the shared teams4e-style shortcuts in both panes."
  (dolist (binding '(("b" . wa4e-bookmark-jump) ("B" . wa4e-bookmark-edit)
                     ("f" . wa4e-attention-flag)
                     ("z" . wa4e-snooze-quick) ("Z" . wa4e-snooze)
                     ("s" . wa4e-search) ("/" . wa4e-search)
                     ("t" . wa4e-toggle-selection) ("m m" . wa4e-toggle-selection)
                     ("T" . wa4e-toggle-visible-selections) ("X" . wa4e-bulk-action)
                     ("U" . wa4e-toggle-unread) ("F" . wa4e-toggle-unread)
                     ("M-F" . wa4e-toggle-unread)
                     ("i" . wa4e-mark-read) ("I" . wa4e-mark-read)
                     ("!" . wa4e-mark-read) ("r" . wa4e-mark-read)
                     ("m i" . wa4e-mark-read) ("m r" . wa4e-mark-read)
                     ("m u" . wa4e-mark-unread) ("m SPC" . wa4e-unmark)
                     ("M-u" . wa4e-mark-unread) ("u" . wa4e-unmark)
                     ("m U" . wa4e-unmark-all) ("x" . wa4e-execute-marks)))
    (keymap-set wa4e-headers-mode-map (car binding) (cdr binding))
    (keymap-set wa4e-view-mode-map (car binding) #'wa4e-reader-headers-command))
  (dolist (map (list wa4e-headers-mode-map wa4e-view-mode-map))
    ;; Formerly a single command. Replace the old binding on live reload too.
    (keymap-set map "g" (make-sparse-keymap))
    (keymap-set map "g r" #'wa4e-refresh)
    (keymap-set map "a" #'wa4e-toggle-attention)
    (keymap-set map "W" #'wa4e-waiting-for)
    (keymap-set map "g o" #'wa4e-outbox)
    (keymap-set map "g d" #'wa4e-cleanup-drafts)
    (keymap-set map "M-g" #'wa4e-refresh)
    (keymap-set map "." #'wa4e-refresh)
    (keymap-set map "o" #'wa4e-open-in-app)
    (keymap-set map "O" #'wa4e-open-in-browser)
    (keymap-set map "M-s w" #'wa4e-toggle)
    (keymap-set map "n" #'wa4e-next)
    (keymap-set map "p" #'wa4e-previous)
    (keymap-set map "]" #'wa4e-next-unread)
    (keymap-set map "[" #'wa4e-previous-unread)
    (keymap-set map "J" #'wa4e-preview-scroll-down)
    (keymap-set map "K" #'wa4e-preview-scroll-up)
    (keymap-set map "M" #'wa4e-jump)
    (keymap-set map "N" #'wa4e-compose-new)
    (keymap-set map "C--" #'wa4e-index-shrink)
    (keymap-set map "C-+" #'wa4e-index-grow)
    (keymap-set map "C-=" #'wa4e-index-grow)
    (keymap-set map "c" #'wa4e-compose)
    (keymap-set map "M-f" #'wa4e-jump))
  (keymap-set wa4e-headers-mode-map "l" #'wa4e-open)
  (keymap-set wa4e-headers-mode-map "y" #'wa4e-switch-pane)
  (keymap-set wa4e-headers-mode-map "g g" #'wa4e-first-chat)
  (keymap-set wa4e-headers-mode-map "G" #'wa4e-last-chat)
  (keymap-set wa4e-headers-mode-map "R" #'wa4e-compose)
  (dolist (binding '(("TAB" . wa4e-toggle-thread) ("<tab>" . wa4e-toggle-thread)
                     ("G" . wa4e-ai-catch-up) ("g G" . wa4e-latest)
                     ("g a" . wa4e-ai-actions) ("g D" . wa4e-ai-decisions)
                     ("g T" . wa4e-ai-translate) ("g R" . wa4e-ai-reply)
                     ("g ?" . wa4e-ai-ask)
                     ("g v" . wa4e-reader-play-voice) ("g V" . wa4e-reader-transcribe-voice)
                     ("g g" . wa4e-reader-first) ("g u" . wa4e-first-unread)
                     ("g q" . wa4e-follow-quote) ("g b" . wa4e-quote-back)
                     ("g j" . next-line) ("g k" . previous-line)
                     ("g [" . wa4e-reader-previous-media) ("g ]" . wa4e-reader-next-media)
                     ("M-j" . wa4e-reader-next) ("M-k" . wa4e-reader-previous)
                     ("<down>" . wa4e-reader-next) ("<up>" . wa4e-reader-previous)
                     ("L" . wa4e-older) ("h" . wa4e-switch-pane) ("y" . wa4e-switch-pane)
                     ("M-y" . wa4e-reader-copy-message) ("M-h" . wa4e-reader-mark-message)
                     ("M-a" . wa4e-reader-download) ("A" . wa4e-reader-preview)))
    (keymap-set wa4e-view-mode-map (car binding) (cdr binding))))

(wa4e--install-keys)

(define-derived-mode wa4e-headers-mode special-mode "WA Headers"
  "Triage WhatsApp chats.  Type ? for keys."
  (buffer-disable-undo)
  (setq-local header-line-format '("" wa4e--headline)
              truncate-lines t bidi-paragraph-direction 'left-to-right
              display-line-numbers nil)
  (hl-line-mode 1)
  (add-hook 'window-size-change-functions #'wa4e--resize nil t))

(define-derived-mode wa4e-view-mode special-mode "WA Reader"
  "Read WhatsApp conversations.  Type ? for keys."
  (buffer-disable-undo)
  (setq-local header-line-format '("" wa4e--headline) display-line-numbers nil)
  (visual-line-mode 1))

(keymap-set wa4e-compose-mode-map "C-c C-o" #'wa4e-switch-pane)
(keymap-set wa4e-compose-mode-map "M-s w" #'wa4e-toggle)
(add-hook 'wa4e-bridge-event-functions #'wa4e--event)
(add-hook 'kill-emacs-hook #'wa4e-bridge-stop)
(add-hook 'kill-emacs-hook #'wa4e-outbox-flush)

(declare-function evil-set-initial-state "evil-core" (mode state))
(with-eval-after-load 'evil
  (dolist (mode '(wa4e-headers-mode wa4e-view-mode wa4e-draft-review-mode wa4e-outbox-mode wa4e-ai-result-mode))
    (evil-set-initial-state mode 'emacs))
  (evil-set-initial-state 'wa4e-compose-mode 'insert))

(provide 'wa4e)
;;; wa4e.el ends here
