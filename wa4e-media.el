;;; wa4e-media.el --- Clipboard images and local voice notes -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:

;; A draft holds one PNG separately from its editable caption.  Only an
;; explicit send transfers that image.  Playback and transcription also
;; require an explicit command and operate on checked local cache files.

;;; Code:

(require 'cl-lib)
(require 'bindat)
(require 'image)
(require 'subr-x)
(require 'wa4e-bridge)

(declare-function wa4e-compose--check "wa4e-compose" ())
(declare-function wa4e-compose--update-header "wa4e-compose" ())
(declare-function wa4e-outbox-schedule "wa4e-outbox" (&rest args))
(declare-function wa4e-reader-message "wa4e-reader" ())
(declare-function wa4e-reader--cache-file-p "wa4e-reader" (path root))
(declare-function wa4e-reader--media-root "wa4e-reader" ())
(defvar wa4e-compose--pending)
(defvar wa4e-compose--session)
(defvar-local wa4e-compose-image nil "Base64 PNG attachment, separate from draft text.")
(defvar-local wa4e-media--preview nil)
(defconst wa4e-media--image-limit (* 8 1024 1024))

(defconst wa4e-media--mac-script
  "ObjC.import('AppKit')
function run() {
  var pb = $.NSPasteboard.generalPasteboard
  var type = pb.availableTypeFromArray(['public.png','public.tiff','public.jpeg'])
  if (!ObjC.unwrap(type)) return ''
  var data = pb.dataForType(type)
  if (data.length > 67108864) return 'large'
  var rep = $.NSBitmapImageRep.imageRepWithData(data)
  var w = rep.pixelsWide, h = rep.pixelsHigh
  if (!w || !h || w > 8192 || h > 8192 || w*h > 25165824) return 'large'
  var png = rep.representationUsingTypeProperties(4, $({}))
  if (png.length > 8388608) return 'large'
  return ObjC.unwrap(png.base64EncodedStringWithOptions(0))
}"
  "Ask AppKit only for image bytes, never Finder paths or clipboard text.")

(defun wa4e-media--clipboard-png ()
  "Read a base64 PNG from the local clipboard, or nil for ordinary text."
  (if (eq system-type 'darwin)
      (with-temp-buffer
        (let ((default-directory "/"))
          (unless (eq 0 (call-process "/usr/bin/osascript" nil '(t nil) nil
                                      "-l" "JavaScript" "-e" wa4e-media--mac-script))
            (user-error "Cannot read the Mac clipboard. Use C-y to paste text")))
        (pcase (string-trim (buffer-string))
          ("" nil)
          ("large" (user-error "Clipboard image exceeds the WhatsApp draft limit"))
          (png png)))
    (when-let* ((data (gui-get-selection 'CLIPBOARD 'image/png)))
      (when (> (string-bytes data) wa4e-media--image-limit)
        (user-error "Clipboard image exceeds 8 MiB"))
      (base64-encode-string (substring-no-properties data) t))))

(defun wa4e-media--png (encoded)
  "Check ENCODED before preview or send and return its PNG bytes."
  (let ((data (and (stringp encoded)
                   (<= (length encoded) (* 4 (ceiling wa4e-media--image-limit 3)))
                   (ignore-errors (base64-decode-string encoded)))))
    (unless (and data (<= 57 (length data) wa4e-media--image-limit)
                 (string-prefix-p "\211PNG\r\n\032\n\0\0\0\rIHDR" data)
                 (string-suffix-p "\0\0\0\0IEND\256\102\140\202" data)
                 (equal encoded (base64-encode-string data t))
                 (let ((w (bindat-get-field (bindat-unpack '((w u32)) data 16) 'w))
                       (h (bindat-get-field (bindat-unpack '((h u32)) data 20) 'h)))
                   (and (<= 1 w 8192) (<= 1 h 8192) (<= (* w h) 25165824))))
      (user-error "Expected a PNG within 8 MiB, 8192 pixels per side and 24 megapixels"))
    data))

(defun wa4e-compose-validate-image ()
  "Refuse an unsupported image send before dispatch."
  (when wa4e-compose-image
    (when (or wa4e-bridge-fixture (not (wa4e-bridge-wacli-p)))
      (user-error "Pasted images require the wacli backend"))
    (wa4e-media--png wa4e-compose-image)))

(defun wa4e-media--image-changed ()
  (set-buffer-modified-p t)
  (wa4e-compose--update-header)
  (when (fboundp 'wa4e-outbox-schedule) (wa4e-outbox-schedule)))

(defun wa4e-compose-remove-image (&optional quiet)
  "Detach the PNG, preserving the caption.  QUIET is for draft cleanup."
  (interactive)
  (unless quiet
    (wa4e-compose--check)
    (when wa4e-compose--pending (user-error "A send is still in progress"))
    (unless wa4e-compose-image (user-error "No image attached")))
  (when (overlayp wa4e-media--preview) (delete-overlay wa4e-media--preview))
  (setq wa4e-compose-image nil wa4e-media--preview nil)
  (unless quiet (wa4e-media--image-changed)))

(defun wa4e-compose-restore-image (encoded)
  "Restore a validated ENCODED image in the current draft without editing text."
  (let* ((png (wa4e-media--png encoded))
         (image (when (and (display-images-p) (image-type-available-p 'png))
                  (ignore-errors
                    (create-image png 'png t :max-width 320 :max-height 180))))
         (label (format "[PNG · %s · C-c C-x removes]\n"
                        (file-size-human-readable (length png)))))
    (wa4e-compose-remove-image t)
    (save-restriction
      (widen)
      (setq wa4e-compose-image encoded
            wa4e-media--preview (make-overlay (point-min) (point-min)))
      (overlay-put wa4e-media--preview 'before-string
                   (concat (when image (propertize " " 'display image))
                           (propertize label 'face 'shadow))))))

(defun wa4e-media--paste (text-fallback)
  (wa4e-compose--check)
  (let ((buf (current-buffer))
        (session wa4e-compose--session)
        (old wa4e-compose-image)
        (encoded (wa4e-media--clipboard-png)))
    (cond
     ((not encoded)
      (if text-fallback (call-interactively #'clipboard-yank)
        (user-error "No clipboard image available")))
     ((or (not old) (y-or-n-p "Replace the attached image? "))
      (unless (and (eq buf (current-buffer)) (eq old wa4e-compose-image)
                   (eq session wa4e-compose--session) (eq session (wa4e-bridge-session))
                   (not wa4e-compose--pending))
        (user-error "Draft changed or send pending. Review before pasting"))
      (wa4e-compose-restore-image encoded)
      (wa4e-media--image-changed)))))

(defun wa4e-compose-paste-image ()
  "Attach the clipboard image to the draft.  Draft text becomes its caption."
  (interactive "*")
  (wa4e-media--paste nil))

(defun wa4e-compose-paste ()
  "Paste an image attachment or fall back to normal clipboard text."
  (interactive "*")
  (wa4e-media--paste t))

(defcustom wa4e-voice-player-command nil
  "Optional local player as a list of program and arguments.
The checked audio path is appended as a single argument.  With nil, try
ffplay, macOS afplay with ffmpeg, then mpv."
  :type '(choice (const :tag "Automatic" nil) (repeat string))
  :group 'wa4e)

(defcustom wa4e-voice-transcribe-command nil
  "Opt in to manual transcription with a trusted local command.
Set to `whisper' for whisper-cli, ffmpeg and a local model.  Alternatively
provide a program and arguments accepting an appended audio path and
writing the transcript to stdout.  Use only a program you trust with the
recording.  A third-party command can upload it.  Nil disables transcription."
  :type '(choice (const :tag "Disabled" nil) (const whisper) (repeat string))
  :group 'wa4e)

(defcustom wa4e-voice-model-file nil
  "Local whisper.cpp model path for optional voice transcription."
  :type '(choice (const nil) file)
  :group 'wa4e)

(defvar wa4e-media--job nil "Session, message and action for the single current voice request.")
(defvar wa4e-media--process nil)
(defvar wa4e-media--wav nil)
(defvar wa4e-media--transcript nil)

(defun wa4e-media--program (name)
  "Find NAME locally, including Homebrew for GUI Emacs on macOS."
  (let ((default-directory "/")
        (exec-path (if (eq system-type 'darwin)
                       (append exec-path '("/opt/homebrew/bin" "/usr/local/bin"))
                     exec-path)))
    (executable-find name)))

(defun wa4e-media--voice-plan (transcribe)
  "Return (CONVERT . ARGV) for playback or TRANSCRIBE, before downloading."
  (let ((custom (if transcribe wa4e-voice-transcribe-command wa4e-voice-player-command)))
    (cond
     ((consp custom)
      (unless (and (cl-every #'stringp custom) (wa4e-media--program (car custom)))
        (user-error "Check your local voice command"))
      (cons nil (cons (wa4e-media--program (car custom)) (cdr custom))))
     ((and transcribe (eq custom 'whisper))
      (let ((model wa4e-voice-model-file)
            (whisper (wa4e-media--program "whisper-cli")))
        (unless (and model (not (file-remote-p model)) (file-regular-p model)
                     whisper (wa4e-media--program "ffmpeg"))
          (user-error "Local transcription needs whisper-cli, ffmpeg and a local Whisper model"))
        (list t whisper "--threads" "2" "--model" (expand-file-name model)
              "--language" "auto" "--no-timestamps" "--file")))
     (transcribe (user-error "Opt in first with M-x customize-variable wa4e-voice-transcribe-command"))
     ((wa4e-media--program "ffplay")
      (list nil (wa4e-media--program "ffplay") "-nostats" "-loglevel" "error"
            "-nodisp" "-autoexit" "-protocol_whitelist" "file" "-f" 'format "-i"))
     ((and (eq system-type 'darwin) (wa4e-media--program "ffmpeg")
           (wa4e-media--program "afplay"))
      (list t (wa4e-media--program "afplay")))
     ((wa4e-media--program "mpv")
      (list nil (wa4e-media--program "mpv") "--no-config" "--no-terminal"
            "--no-video" "--no-sub-auto" "--no-audio-file-auto" "--no-ytdl"
            "--demuxer=lavf" 'lavf-format "--demuxer-lavf-o=protocol_whitelist=file" "--"))
     (t (user-error "Install ffplay, mpv or ffmpeg with afplay for voice playback")))))

(defun wa4e-media-stop ()
  "Cancel pending playback or transcription and clear the private transcript."
  (interactive)
  (setq wa4e-media--job nil)
  (when (and wa4e-media--process (process-live-p wa4e-media--process))
    (delete-process wa4e-media--process))
  (setq wa4e-media--process nil)
  (when wa4e-media--wav
    (ignore-errors (delete-file wa4e-media--wav))
    (setq wa4e-media--wav nil))
  (when (buffer-live-p wa4e-media--transcript)
    (kill-buffer wa4e-media--transcript))
  (setq wa4e-media--transcript nil))

(add-hook 'kill-emacs-hook #'wa4e-media-stop)

(defun wa4e-media--finish (job error &optional text)
  "Finish JOB, reporting only fixed ERROR messages or showing TEXT privately."
  (when (eq job wa4e-media--job)
    (wa4e-media-stop)
    (when (eq (car job) (wa4e-bridge-session))
      (cond
       (error (message "WA · %s" error))
       ((and text (not (string-blank-p text)))
        (setq wa4e-media--transcript (generate-new-buffer "*WA Voice transcript*"))
        (with-current-buffer wa4e-media--transcript
          (special-mode)
          (let ((inhibit-read-only t)) (insert (string-trim text) "\n"))
          (goto-char (point-min))
          (visual-line-mode 1)
          (set-buffer-modified-p nil))
        (display-buffer wa4e-media--transcript))
       (text (message "WA · The transcriber returned no text"))
       (t (message "WA · Playback finished"))))))

(defun wa4e-media--launch (job argv &optional next)
  "Run local ARGV for JOB, optionally following conversion with NEXT."
  (let* ((default-directory "/")
         (capture (and (not next) (nth 3 job)))
         (output (and capture ""))
         (errors (and capture (generate-new-buffer " *wa4e-voice-errors*"))))
    (condition-case nil
        (setq wa4e-media--process
              (make-process
               :name "wa4e-voice" :command argv :connection-type 'pipe
               :buffer nil :coding 'utf-8-unix :noquery t :stderr errors
               :filter (lambda (_proc chunk)
                         (when capture
                           (if (> (+ (length output) (length chunk)) 262144)
                               (wa4e-media--finish job "Transcript exceeds 256K characters")
                             (setq output (concat output chunk)))))
               :sentinel
               (lambda (proc _event)
                 (when (memq (process-status proc) '(exit signal))
                   (when (buffer-live-p errors) (kill-buffer errors))
                   (when (eq job wa4e-media--job)
                     (cond
                      ((not (eq (car job) (wa4e-bridge-session))) (wa4e-media-stop))
                      ((not (and (eq (process-status proc) 'exit)
                                 (zerop (process-exit-status proc))))
                       (wa4e-media--finish job "Voice command failed. Check the audio format and tools"))
                      ((and next (>= (file-attribute-size (file-attributes wa4e-media--wav))
                                     134217728))
                       (wa4e-media--finish job "Voice note exceeds the local conversion limit"))
                      (next (wa4e-media--launch job next))
                      (t (wa4e-media--finish job nil output))))))))
      (error
       (when (buffer-live-p errors) (kill-buffer errors))
       (wa4e-media--finish job "Could not start the voice command")))))

(defun wa4e-media--audio-format (path)
  "Force an audio demuxer for PATH so a disguised playlist cannot open other files."
  (pcase (file-name-extension path)
    ((or "ogg" "opus") "ogg")
    ("mp3" "mp3") ("m4a" "mov") ("wav" "wav") ("aac" "aac")))

(defun wa4e-media--audio-command (args path)
  "Fill trusted player ARGS with the audio format and checked PATH."
  (append (mapcar (lambda (arg)
                    (pcase arg
                      ('format (wa4e-media--audio-format path))
                      ('lavf-format (concat "--demuxer-lavf-format=" (wa4e-media--audio-format path)))
                      (_ arg)))
                  args)
          (list path)))

(defun wa4e-media--use-voice (job plan root path)
  "Start PLAN for JOB only for a checked local audio PATH under ROOT."
  (when (eq job wa4e-media--job)
    (cond
     ((not (eq (car job) (wa4e-bridge-session))) (wa4e-media-stop))
     ((not (and (wa4e-reader--cache-file-p path root)
                (wa4e-media--audio-format path)
                (<= 1 (or (file-attribute-size (file-attributes path)) 0) (* 25 1024 1024))))
      (wa4e-media--finish job "Rejected an unsafe or unsupported audio file"))
     ((car plan)
      (condition-case nil
          (let ((default-directory "/"))
            (setq wa4e-media--wav (make-temp-file "wa4e-voice-" nil ".wav"))
            (wa4e-media--launch
             job (list (wa4e-media--program "ffmpeg") "-nostdin" "-y" "-loglevel" "error"
                       "-protocol_whitelist" "file" "-f" (wa4e-media--audio-format path)
                       "-i" path "-vn" "-ac" "1" "-ar" "16000"
                       "-fs" "134217728" "-map_metadata" "-1" wa4e-media--wav)
             (append (cdr plan) (list wa4e-media--wav))))
        (error (wa4e-media--finish job "Cannot prepare a local audio file"))))
     (t (wa4e-media--launch job (wa4e-media--audio-command (cdr plan) path))))))

(defun wa4e-media--voice (transcribe)
  "Toggle voice playback or TRANSCRIBE for the selected audio message."
  (let* ((msg (wa4e-reader-message))
         (session (wa4e-bridge-session))
         (jid (alist-get 'chat_jid msg))
         (id (alist-get 'id msg))
         (job (list session jid id transcribe)))
    (unless (member (alist-get 'media_type msg) '("audio" "voice" "ptt"))
      (user-error "Select a voice note or audio message"))
    (when wa4e-bridge-fixture (user-error "Demo attachments have no file content"))
    (unless (and session jid id) (user-error "No active voice message"))
    (if (equal job wa4e-media--job)
        (progn (wa4e-media-stop) (message "WA · Voice stopped"))
      (let ((plan (wa4e-media--voice-plan transcribe))
            (root (wa4e-reader--media-root)))
        (wa4e-media-stop)
        (setq wa4e-media--job job)
        (message "WA · %s" (if transcribe "Transcribing voice note…" "Playing voice note…"))
        (wa4e-bridge-call
         "media.download" (list (cons 'jid jid) (cons 'id id))
         (lambda (data) (wa4e-media--use-voice job plan root (alist-get 'path data)))
         (lambda (_error) (wa4e-media--finish job "Voice download failed")))))))

(defun wa4e-reader-play-voice ()
  "Play the selected voice message locally.  Repeat to stop."
  (interactive)
  (wa4e-media--voice nil))

(defun wa4e-reader-transcribe-voice ()
  "Transcribe the selected voice message on demand.  Repeat to cancel."
  (interactive)
  (wa4e-media--voice t))

(provide 'wa4e-media)
;;; wa4e-media.el ends here
