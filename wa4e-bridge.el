;;; wa4e-bridge.el --- Asynchronous WhatsApp bridge transport -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:

;; One child process owns one account.  Its stdout multiplexes unsolicited
;; events and RPC replies, which may arrive in any order.  Never retry a
;; request automatically, since even a lost reply can mean a successful send.

;;; Code:

(require 'cl-lib)
(require 'wa4e-metrics)
(require 'json)
(require 'subr-x)
(require 'xdg)

(defgroup wa4e nil
  "WhatsApp in Emacs."
  :group 'applications)

(defconst wa4e-bridge--root
  (file-name-directory (or load-file-name buffer-file-name default-directory)))

(defcustom wa4e-backend 'wacli
  "Use an existing wacli mirror or pair the standalone Go bridge.
Stop wa4e before switching profiles.  The demo always uses a fixture."
  :type '(choice (const wacli) (const standalone)) :group 'wa4e)

(defcustom wa4e-wacli-program "wacli"
  "Local wacli program name or absolute executable path.
Only used when `wa4e-ssh-host' is the symbol `local'."
  :type 'string :group 'wa4e)

(defcustom wa4e-wacli-store-directory nil
  "Local wacli store, the same directory used by wacli --store.
Nil honors WACLI_STORE_DIR and the platform defaults of wacli.
Use an absolute local path.  This is separate from the wa4e cache."
  :type '(choice (const :tag "Automatic" nil) directory) :group 'wa4e)

(defcustom wa4e-ssh-host 'local
  "Use `local' to run the bundled wacli adapter on this computer.
Set a destination such as user@example.org for a remote adapter over SSH."
  :type '(choice (const local) string) :group 'wa4e)

(defcustom wa4e-ssh-host-key nil
  "Pinned public Ed25519 host key, or nil to use SSH known hosts."
  :type '(choice (const nil) string) :group 'wa4e)

(defcustom wa4e-ssh-dns-fallback t
  "Allow the alternate hostname in `wa4e-ssh-fallback' if configured."
  :type 'boolean :group 'wa4e)

(defcustom wa4e-ssh-fallback nil
  "Optional list of SSH destination, pinned key and alternate hostname.
Only used if both the destination and its public key match exactly.
Switching hostnames never changes the account or local cache."
  :type '(choice (const nil)
                 (list (string :tag "Destination") (string :tag "Host key")
                       (string :tag "Alternate hostname"))) :group 'wa4e)

(defcustom wa4e-ssh-identity-file nil
  "Local SSH identity file, or nil to use the SSH configuration."
  :type '(choice (const nil) file) :group 'wa4e)

(defcustom wa4e-ssh-identities-only nil
  "Limit SSH to explicitly configured identities."
  :type 'boolean :group 'wa4e)

(defcustom wa4e-wacli-read-only nil
  "Disable sending, reacting and applying marks through the wacli adapter."
  :type 'boolean :group 'wa4e)

(defcustom wa4e-sync-interval 5
  "Seconds between background archive checks, with a minimum of two."
  :type 'natnum :group 'wa4e)

(defcustom wa4e-cache-directory (expand-file-name "wa4e-cache/" (xdg-data-home))
  "Local root for private SQLite caches, separate from any paired device.
Each destination gets its own subdirectory.  Message text is unencrypted."
  :type 'directory :group 'wa4e)

(defcustom wa4e-python-program
  (or (and (eq system-type 'darwin)
           (cl-find-if #'file-executable-p
                       '("/opt/homebrew/bin/python3" "/usr/local/bin/python3")))
      "python3")
  "Python 3.10+ executable used for the local wacli cache."
  :type 'string :group 'wa4e)

(defcustom wa4e-bridge-program
  (expand-file-name "bin/wa-bridge"
                    (file-name-directory (or load-file-name buffer-file-name
                                             default-directory)))
  "Local bridge executable, or a program name on the variable `exec-path'."
  :type 'string)

(defcustom wa4e-store-directory
  (expand-file-name "wa4e/" (xdg-data-home))
  "Standalone Go bridge directory for keys, messages and downloaded media.
The bridge creates it with owner-only access.  Contents are unencrypted."
  :type 'directory)

(defcustom wa4e-bridge-timeout 90
  "Seconds to wait for an RPC response, including media downloads.
Expiry stops waiting in Emacs.  It does not cancel the remote operation."
  :type 'number)

(defcustom wa4e-bridge-max-reply-bytes (* 40 1024 1024)
  "Maximum bytes per incoming JSON line, including its newline.
Disconnect if a helper produces an oversized or unterminated reply.
The default matches the wacli SSH adapter's frame limit."
  :type 'natnum :group 'wa4e)

(defconst wa4e-bridge--input-retain-bytes (* 4 1024 1024)
  "Release larger input buffers once all their frames have been consumed.")

(defvar wa4e-bridge-event-functions nil
  "Functions taking an event name string and its decoded data.
Unexpected process termination produces a synthetic \"bridge.exit\" event.")

(defvar wa4e-bridge-fixture nil
  "Filename for the active synthetic account, or nil.")

(defvar wa4e-bridge--process nil)
(defvar wa4e--can-write nil)
(defvar wa4e--connected nil)
(defvar wa4e-bridge--next-id 0)
(cl-defstruct wa4e-bridge--request success failure timer)

(defun wa4e-bridge-live-p ()
  "Return non-nil if the bridge process is running."
  (and wa4e-bridge--process (process-live-p wa4e-bridge--process)))

(defun wa4e-bridge-session ()
  "Return an opaque identity for this running session, or nil."
  (and (wa4e-bridge-live-p) wa4e-bridge--process))

(defun wa4e-bridge-wacli-p ()
  "Return non-nil if the current session uses the local wacli cache."
  (and wa4e-bridge--process (process-get wa4e-bridge--process 'wa4e-cache)))

(defun wa4e-bridge-require-write ()
  "Stop before prompting for a write that the cache cannot dispatch."
  (when (wa4e-bridge-wacli-p)
    (unless wa4e--connected
      (user-error "Offline. Reconnect before sending"))
    (unless wa4e--can-write
      (user-error "Read-only session. Check M-x wa4e-status"))))

(defun wa4e-bridge--wacli-store ()
  "Return the absolute store used for both local sync and cache isolation."
  (let* ((env (getenv "WACLI_STORE_DIR"))
         (xdg (getenv "XDG_STATE_HOME"))
         (legacy (expand-file-name "~/.wacli"))
         (state (expand-file-name "~/.local/state/wacli"))
         (path (cond (wa4e-wacli-store-directory)
                     ((and env (not (string-empty-p env))) env)
                     ((not (eq system-type 'gnu/linux)) legacy)
                     ((and xdg (string-prefix-p "/" xdg))
                      (expand-file-name "wacli" xdg))
                     ((or (file-exists-p state) (not (file-exists-p legacy))) state)
                     (t legacy))))
    (unless (and (file-name-absolute-p path) (not (file-remote-p path)))
      (user-error "Use an absolute local wacli store directory"))
    (directory-file-name (expand-file-name path))))

(defun wa4e-bridge--wacli-executable ()
  "Find wacli even in a GUI Emacs with a minimal PATH."
  (when (file-remote-p wa4e-wacli-program)
    (user-error "Use a local wa4e-wacli-program"))
  (let ((exec-path (append exec-path (list (expand-file-name "~/.local/bin"))
                           (when (eq system-type 'darwin)
                             '("/opt/homebrew/bin" "/usr/local/bin")))))
    (or (executable-find wa4e-wacli-program)
        (user-error "Install wacli or set wa4e-wacli-program to its executable"))))

(defun wa4e-bridge--cache-path ()
  (unless (or (eq wa4e-ssh-host 'local)
              (and (stringp wa4e-ssh-host) (not (string-empty-p wa4e-ssh-host))))
    (user-error "Set wa4e-ssh-host to local or an SSH destination"))
  ;; Keep the original SSH key so existing drafts and receipts stay available.
  (let ((key (list wa4e-ssh-host (if (eq wa4e-ssh-host 'local)
                                    (wa4e-bridge--wacli-store)
                                  wa4e-ssh-host-key))))
    (expand-file-name (secure-hash 'sha256 (prin1-to-string key))
                      wa4e-cache-directory)))

(defun wa4e-bridge--ssh-args ()
  (when (and wa4e-ssh-identity-file (file-remote-p wa4e-ssh-identity-file))
    (user-error "Use a local SSH identity file"))
  (append (list "--host" wa4e-ssh-host)
          (when wa4e-ssh-host-key (list "--host-key" wa4e-ssh-host-key))
          (when (and wa4e-ssh-dns-fallback wa4e-ssh-host-key
                     (equal wa4e-ssh-host (nth 0 wa4e-ssh-fallback))
                     (equal wa4e-ssh-host-key (nth 1 wa4e-ssh-fallback))
                     (nth 2 wa4e-ssh-fallback))
            (list "--fallback-hostname" (nth 2 wa4e-ssh-fallback)))
          (when wa4e-ssh-identity-file
            (list "--identity" (expand-file-name wa4e-ssh-identity-file)))
          (when wa4e-ssh-identities-only (list "--identities-only"))))

(defun wa4e-bridge--cache-args (path)
  (let ((script (expand-file-name "python/wa4e_client.py" wa4e-bridge--root)))
    (unless (file-readable-p script) (user-error "Missing wa4e Python helper"))
    (append (list "-I" "-B" "-u" script "--cache" path "--interval"
                  (number-to-string wa4e-sync-interval))
            (if (eq wa4e-ssh-host 'local)
                (list "--local" "--wacli" (wa4e-bridge--wacli-executable)
                      "--store" (wa4e-bridge--wacli-store))
              (wa4e-bridge--ssh-args))
            (unless wa4e-wacli-read-only (list "--allow-writes")))))

(defun wa4e-bridge--invoke (fn &rest args)
  "Run FN with ARGS without exposing private data in filter errors."
  (when fn
    (condition-case nil
        (apply fn args)
      (error (message "wa4e: error in bridge callback")))))

(defun wa4e-bridge--fail (failure reason)
  "Report REASON to FAILURE, or show a generic failure if none."
  (if failure
      (wa4e-bridge--invoke failure reason)
    (message "wa4e: bridge request failed")))

(defun wa4e-bridge--complete (proc id result &optional reason)
  "Resolve request ID on PROC exactly once, with RESULT or failure REASON."
  (let* ((pending (process-get proc 'pending))
         (request (gethash id pending)))
    (when request
      (remhash id pending)
      (cancel-timer (wa4e-bridge--request-timer request))
      (if reason
          (wa4e-bridge--fail (wa4e-bridge--request-failure request) reason)
        (wa4e-bridge--invoke (wa4e-bridge--request-success request) result)))))

(defun wa4e-bridge--encode (id method params)
  "Encode a single JSON line for request ID, METHOD and PARAMS."
  (concat (json-serialize
           `((id . ,id) (method . ,method)
             ,@(when params `((params . ,params)))))
          "\n"))

(defun wa4e-bridge-call (method params success &optional failure)
  "Call METHOD with PARAMS asynchronously on the running bridge.
PARAMS is nil or a symbol-keyed alist.  Use :false for JSON false.
SUCCESS receives the decoded result as alists, lists, and nil for both
null and false.  FAILURE receives an error string.  Either may be nil.
Return the request ID or nil on immediate failure.  Never start a process."
  (let ((proc (wa4e-bridge-session)))
    (if (not proc)
        (progn (wa4e-bridge--fail failure "Bridge is not running") nil)
      (let* ((id (cl-incf wa4e-bridge--next-id))
             (line (ignore-errors (wa4e-bridge--encode id method params))))
        (cond
         ((not line) (wa4e-bridge--fail failure "Cannot encode bridge request") nil)
         ;; Larger lines would terminate the bridge's stdin scanner.
         ((> (string-bytes line) (* 16 1024 1024))
          (wa4e-bridge--fail failure "Bridge request exceeds 16 MiB") nil)
         (t
          (puthash id (make-wa4e-bridge--request
                       :success success :failure failure
                       :timer (run-at-time wa4e-bridge-timeout nil
                                           #'wa4e-bridge--complete proc id nil
                                           "Bridge timed out. Check before retrying"))
                   (process-get proc 'pending))
          (condition-case nil
              (progn (process-send-string proc line) id)
            (error
             (wa4e-bridge--complete proc id nil "Bridge write failed")
             nil))))))))

(defun wa4e-bridge--dispatch (proc item)
  "Route one decoded ITEM from PROC outside the private input buffer."
  (condition-case nil
      (let* ((id (alist-get 'id item))
             (event (alist-get 'event item))
             (data (alist-get 'data item)))
        (cond
         ((integerp id)
          ;; Go omits the result field for successful void operations.
          (wa4e-bridge--complete proc id (alist-get 'result item)
                                 (alist-get 'error item)))
         ((stringp event)
          (when (equal event "fatal")
            (process-put proc 'fatal (alist-get 'error data)))
          (wa4e-bridge--invoke #'run-hook-with-args
                               'wa4e-bridge-event-functions event data))))
    (error (message "wa4e: malformed bridge output"))))

(defun wa4e-bridge--pop-line (buffer)
  "Parse the first complete reply in BUFFER, retaining partial lines.
Return nil for incomplete input, or `oversized' or `malformed' on error."
  (with-current-buffer buffer
    ;; Point tracks the end of the last scan for long, fragmented lines.
    (let ((end (search-forward "\n" nil 'move)))
      (cond
       ((> (1- (position-bytes (point))) wa4e-bridge-max-reply-bytes) 'oversized)
       (end
        ;; A chats.list reply can span several MiB. Avoid making a second
        ;; full-size Lisp string while allocating the decoded rows. Narrow
        ;; to one line so a malformed frame cannot consume the next reply.
        (unwind-protect
            (save-restriction
              (narrow-to-region (point-min) end)
              (goto-char (point-min))
              (condition-case nil
                  (let ((item (json-parse-buffer :object-type 'alist :array-type 'list
                                                 :null-object nil :false-object nil)))
                    (skip-chars-forward " \r\t\n")
                    (if (and (consp item) (eobp)) item 'malformed))
                (error 'malformed)))
          (delete-region (point-min) end)
          (goto-char (point-min))))))))

(defun wa4e-bridge--filter (proc output)
  "Accumulate UTF-8 decoded OUTPUT from PROC and dispatch lines in order."
  (when (eq proc wa4e-bridge--process)
    (let ((buffer (process-buffer proc)) item)
      (with-current-buffer buffer
        (save-excursion
          (goto-char (point-max))
          (insert output)))
      ;; A callback can itself send data, allowing the filter to run again.
      (unless (process-get proc 'reading)
        (process-put proc 'reading t)
        (unwind-protect
            (while (and (eq proc wa4e-bridge--process)
                        (setq item (wa4e-metrics-time 'decode (wa4e-bridge--pop-line buffer))))
              (pcase item
                ('oversized
                 (let ((reason "Bridge reply too large. Check pending actions before retrying"))
                   (wa4e-bridge--shutdown proc reason)
                   (wa4e-bridge--invoke #'run-hook-with-args 'wa4e-bridge-event-functions
                                        "bridge.exit" `((error . ,reason)))))
                ('malformed (message "wa4e: malformed bridge output"))
                (_ (wa4e-bridge--dispatch proc item))))
          (process-put proc 'reading nil))
        ;; Deleting a large JSON line leaves an equally large gap. Release
        ;; it only when no partial or reentrant frames remain to be read.
        (when (and (eq proc wa4e-bridge--process)
                   (eq buffer (process-buffer proc)) (zerop (buffer-size buffer))
                   (> (with-current-buffer buffer (gap-size)) wa4e-bridge--input-retain-bytes))
          (set-process-buffer proc (generate-new-buffer " *wa4e-input*" t))
          (kill-buffer buffer))))))

(defun wa4e-bridge--detach (proc reason)
  "Release PROC and fail its outstanding requests with REASON."
  (setq wa4e-bridge--process nil wa4e-bridge-fixture nil)
  ;; The auxiliary pipe is a separate process. Leaving it open until a
  ;; later event loop iteration can stall a quick reconnect in Emacs.
  (when-let* ((stderr (process-get proc 'wa4e-stderr)))
    (process-put proc 'wa4e-stderr nil)
    (when (process-live-p stderr) (delete-process stderr)))
  (when-let* ((buffer (process-buffer proc)))
    (set-process-buffer proc nil)
    (kill-buffer buffer))
  (let ((pending (process-get proc 'pending)))
    (maphash (lambda (id _) (wa4e-bridge--complete proc id nil reason)) pending)))

(defun wa4e-bridge--sentinel (proc _event)
  "Clean up a failed PROC and notify event listeners."
  (when (and (eq proc wa4e-bridge--process) (not (process-live-p proc)))
    (let ((reason (or (process-get proc 'fatal)
                      (format "Bridge stopped unexpectedly (%s %d)"
                              (process-status proc) (process-exit-status proc)))))
      (wa4e-bridge--detach proc reason)
      (wa4e-bridge--invoke #'run-hook-with-args 'wa4e-bridge-event-functions
                           "bridge.exit" `((error . ,reason))))))

(defun wa4e-bridge-start (&optional fixture)
  "Start or reuse the local bridge and return its process.
With an absolute FIXTURE filename, replay a synthetic account in a
throwaway store.  Stop the current session before changing fixtures."
  (when (and wa4e-bridge--process (not (wa4e-bridge-live-p)))
    (wa4e-bridge--sentinel wa4e-bridge--process nil))
  (when (and fixture wa4e-bridge--process (not (equal fixture wa4e-bridge-fixture)))
    (user-error "Stop the current wa4e session before switching accounts"))
  (or wa4e-bridge--process
      (let* ((default-directory "/")
             (cached (and (not fixture) (eq wa4e-backend 'wacli)))
             (program (if cached wa4e-python-program wa4e-bridge-program))
             (path (or fixture (and cached (wa4e-bridge--cache-path))
                       (expand-file-name wa4e-store-directory)))
             (args (if cached (wa4e-bridge--cache-args path)
                     (list (if fixture "-fixture" "-store") path))))
        (when (or (file-remote-p program) (file-remote-p path))
          (user-error "Use local files for wa4e"))
        (unless (setq program (executable-find program))
          (user-error (if cached "Set wa4e-python-program to Python 3.10 or newer"
                        "Run M-x wa4e-build or set wa4e-bridge-program")))
        (when (and fixture (not (and (file-name-absolute-p fixture)
                                    (file-regular-p fixture)
                                    (file-readable-p fixture))))
          (user-error "Expected a readable absolute fixture filename"))
        (let* ((buffer (generate-new-buffer " *wa4e-input*" t))
               (stderr (make-pipe-process :name "wa4e-stderr" :buffer buffer
                                          :noquery t :filter #'ignore :sentinel #'ignore))
               proc)
          ;; A nil :buffer would create a visible buffer named after the pipe.
          (set-process-buffer stderr nil)
          (unwind-protect
              (progn
                (setq proc (make-process
                            :name "wa4e" :buffer buffer :noquery t
                            :command (cons program args)
                            :connection-type 'pipe :coding 'utf-8-unix
                            :stderr stderr :filter #'wa4e-bridge--filter
                            :sentinel #'wa4e-bridge--sentinel))
                (process-put proc 'pending (make-hash-table :test #'eql))
                (process-put proc 'wa4e-stderr stderr)
                (process-put proc 'wa4e-cache (and cached path))
                (setq wa4e-bridge-fixture fixture wa4e-bridge--process proc))
            (unless proc
              (delete-process stderr)
              (kill-buffer buffer)))))))

(defun wa4e-bridge--shutdown (proc reason)
  "Release PROC and notify pending callers of REASON."
  ;; Give the bridge a chance to close SQLite and remove any fixture store.
  (set-process-sentinel proc #'ignore)
  (set-process-filter proc #'ignore)
  (when (process-live-p proc)
    (ignore-errors (process-send-eof proc)))
  (wa4e-bridge--detach proc reason)
  (when (process-live-p proc)
    (ignore-errors (signal-process proc 'SIGTERM))))

(defun wa4e-bridge-stop ()
  "Disconnect the bridge without logging out or deleting session data."
  (when-let* ((proc wa4e-bridge--process))
    (wa4e-bridge--shutdown proc "Bridge stopped")))

(provide 'wa4e-bridge)
;;; wa4e-bridge.el ends here
