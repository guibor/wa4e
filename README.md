# wa4e

**WhatsApp in Emacs, with a mu4e-style inbox.** Read a conversation beside
the chat list, search your local history, and write replies in ordinary
Emacs buffers. Select several chats to mark them read or snooze them
together. Press `a` to see which conversations need a reply.

[Download wa4e 0.4.0](https://github.com/guibor/wa4e/releases/download/v0.4.0/wa4e-0.4.0.tar) ·
[Installation](#installation) · [Keyboard reference](#inbox-and-reader) ·
[Offline demo](#try-it-without-a-phone) · [Remote setup](#optional-remote-wacli-over-ssh)

![The wa4e inbox and conversation reader in Emacs, showing fictional demo chats](https://raw.githubusercontent.com/guibor/wa4e/main/docs/inbox.png)

## Installation

The default setup uses [wacli](https://github.com/openclaw/wacli) on
the same computer as Emacs. wa4e starts its own Python helper when you
open the inbox. It communicates over standard input and output. No SSH,
open port, Go build, Spacemacs or mu4e installation is required.

Use **Emacs 29.1+** with native JSON and **Python 3.10+** with SQLite
on macOS or Linux. The Python helper uses only the standard library.
This is an unofficial client. Pairing gives this computer access to
your WhatsApp history. The [local cache](#how-caching-works) stores
plaintext messages and drafts.

### 1. Set up wacli

If you already have a paired **wacli 0.26.1** with sync running, skip to
[installing the package](#2-install-the-emacs-package). wa4e checks the
exact version because it depends on the archive schema and sync protocol.

Download the appropriate [wacli 0.26.1 release](https://github.com/openclaw/wacli/releases/tag/v0.26.1).

| Platform | Download |
| --- | --- |
| macOS 15+ (Apple silicon or Intel) | [Universal Mac binary](https://github.com/openclaw/wacli/releases/download/v0.26.1/wacli_0.26.1_universal_darwin_all.tar.gz) |
| Linux x86-64 | [AMD64 binary](https://github.com/openclaw/wacli/releases/download/v0.26.1/wacli_0.26.1_linux_amd64.tar.gz) |
| Linux ARM64 | [ARM64 binary](https://github.com/openclaw/wacli/releases/download/v0.26.1/wacli_0.26.1_linux_arm64.tar.gz) |

Check the archive against the [published checksums](https://github.com/openclaw/wacli/releases/download/v0.26.1/checksums.txt).
Extract it, then run these commands from the directory containing `wacli`.

```sh
mkdir -p "$HOME/.local/bin"
install -m 755 wacli "$HOME/.local/bin/wacli"
export PATH="$HOME/.local/bin:$PATH"
wacli --version
```

For a new account run `wacli auth` in a terminal. On your phone, open
WhatsApp, choose **Linked devices → Link a device** and scan the QR code.
When setup finishes, keep this command running in one terminal.

```sh
wacli sync --follow
```

One sync process handles incoming messages, sends, reactions and read
marks for the store. When it stops, you can still read the paired archive.

### 2. Install the Emacs package

1. Download **[wa4e-0.4.0.tar](https://github.com/guibor/wa4e/releases/download/v0.4.0/wa4e-0.4.0.tar)**.
   Leave it packed. GitHub's automatic *Source code* downloads are for developers.
2. In Emacs run `M-x package-install-file RET` and choose the downloaded `.tar`.
3. Run `M-x wa4e RET`. The first sync indexes the history retained by
   wacli in the background. Check progress with `M-x wa4e-status`.

To start in read-only mode, set `(setq wa4e-wacli-read-only t)` before
opening the inbox. No other initialization is needed.

### 3. Read your first conversation

| Press | Action |
| --- | --- |
| `b d` / `b g` | Show direct chats or groups |
| `U` | Toggle unread chats within the current view |
| `RET` | Open the selected conversation |
| `j` / `k` | Move by message in the reader |
| `S` | Search across conversations |
| `c` / `R` | Compose a message or quote the selected message |
| `C-c C-c` / `C-c C-k` | Send or leave the draft for later |
| `?` / `Q` | Show help or stop wa4e |

### Install from source instead

Clone the repository and build the same installable archive with Make
and Python. This also works if you want to review the source first.

```sh
git clone https://github.com/guibor/wa4e.git
cd wa4e
make package
```

Select `dist/wa4e-0.4.0.tar` in `M-x package-install-file`. To work directly
from the checkout, run `emacs -Q -L . -l wa4e -f wa4e` from its root.

### Troubleshooting

| Symptom | What to check |
| --- | --- |
| Emacs cannot find wacli or Python | Set `wa4e-wacli-program` or `wa4e-python-program` to an absolute executable path. |
| Archive missing or unpaired | Run `wacli doctor`. Set `wa4e-wacli-store-directory` to the directory used by `wacli auth`. |
| Inbox is read-only | Check that `wacli sync --follow` owns the same store and that read-only mode is disabled. |
| Connection lost | Run `M-x wa4e-status`. Press `.` to refresh or `M-x wa4e-reconnect` to restart the helper. |

### Local settings

No init file changes are required. Configure exceptions with
`M-x customize-group RET wa4e RET` or put the settings you need in your
init file. Stop wa4e before changing accounts, cache paths or backends.

```elisp
;; Optional examples for a custom installation.
(setq wa4e-wacli-program "/opt/tools/wacli"
      wa4e-wacli-store-directory "~/archives/whatsapp")
;; Optional global shortcut to toggle the inbox and your previous windows.
(global-set-key (kbd "C-c w") #'wa4e-toggle)
```

- `wa4e-wacli-program` defaults to `wacli` on Emacs's `exec-path`.
  wa4e also checks `~/.local/bin` and common macOS Homebrew locations.
  If necessary set `wa4e-python-program` to an absolute Python path.
- `wa4e-wacli-store-directory` selects the same directory as `wacli --store`.
  Its default follows `WACLI_STORE_DIR`, then `~/.wacli` on macOS or
  `$XDG_STATE_HOME/wacli` on Linux. Without an absolute XDG state directory,
  Linux uses `~/.local/state/wacli` and recognizes an older `~/.wacli`
  if the newer store does not exist. For a named account, specify its
  actual store path. Use the same store for auth, sync and Emacs.
- `wa4e-backend` defaults to `'wacli` and `wa4e-ssh-host` to `'local`.
  A local session never uses SSH, a remote profile or the Go bridge.
  Each local store has a separate wa4e cache. `wa4e-store-directory`
  applies only to the standalone Go bridge.

### How caching works

Emacs reads lists, messages and search results from a local SQLite cache.
One background worker checks the wacli archive every five seconds by
default. After the first snapshot it requests changes since the last
committed sequence number. An expired checkpoint triggers a new snapshot.
An interrupted update leaves the previous snapshot searchable.

| Operation | Connection needed |
| --- | --- |
| Filter, jump, read, page, search, draft or stage marks | Works offline after the first sync |
| Open a previously downloaded attachment | Works offline while cached |
| Fetch a new attachment or look up uncached contacts | Requires the wacli adapter |
| Send, react or apply marks | Requires the adapter and an active wacli sync process |

Offline drafts are saved locally. There is no outgoing queue. On reconnect,
wa4e resumes sync. It never replays sends. A lost acknowledgement triggers
a check for a new outgoing copy. Press `.` to request an immediate sync.
Automatic reconnects back off to one minute.

**Local privacy.** The cache holds plaintext messages, search indexes and
downloaded files in a private subdirectory of `$XDG_DATA_HOME/wa4e-cache`
(normally `~/.local/share/wa4e-cache`). Use a trusted computer with disk
encryption. Keep `wa4e-cache-directory` on a local disk outside cloud sync.
Only one running wa4e process can use each cache. `Q` closes the client
and leaves the cache and pairing in place. To remove a local copy, stop
wa4e first, then delete only the corresponding cache directory. Previously
downloaded files and backups can outlive a message.

**Read-only use.** Set `(setq wa4e-wacli-read-only t)` before starting to
disable sending, reactions and applying marks. Local sessions also honor
`WACLI_READONLY=1` in the Emacs environment. `Read only` also appears when
wacli lacks a private sync socket. `Synced` means the archive is
reachable and that socket is present. It does not establish phone delivery.
The wacli backend skips QR pairing, unlinking and presence updates.

## Optional remote wacli over SSH

Choose this setup if wacli runs on another computer. Only the remote
machine needs wacli and its paired store. Both computers need Python 3.10+
with SQLite. The Emacs computer also needs an OpenSSH client. SSH starts
the adapter on demand over a single connection. No additional network
service is required.

On the remote host, as the account running wacli, install the helpers
from this package. The SSH adapter expects wacli 0.26.1 at
`~/.local/bin/wacli` and the paired store at `~/.local/state/wacli`.

```sh
mkdir -p "$HOME/.local/bin"
install -m 0600 python/wa4e_media.py "$HOME/.local/bin/wa4e_media.py"
install -m 0700 python/wa4e_server.py "$HOME/.local/bin/wa4e-server"
```

Verify the server key and configure noninteractive SSH access. Then set
the destination in your Emacs init file. Keep your private key on your
computer. The optional `wa4e-ssh` restricted entry point allows only a
hostname check and the adapter. An authorized key can read your archive
and request message sends.

```elisp
(setq wa4e-ssh-host "user@host.example")
;; Optional for a dedicated key. Otherwise use your ordinary SSH settings.
(setq wa4e-ssh-identity-file "~/.ssh/whatsapp"
      wa4e-ssh-identities-only t)
```

By default SSH verifies the server using known hosts. To pin a verified
public Ed25519 key, set `wa4e-ssh-host-key` to `"ssh-ed25519 BASE64"`.
With a pin you can also set `wa4e-ssh-fallback` to
`(list wa4e-ssh-host wa4e-ssh-host-key "backup.example")`. The alternate
name must reach the same host. On a DNS failure wa4e tries that name once,
retaining the original account, pin and cache. Set `wa4e-ssh-dns-fallback`
to `nil` to disable this behavior. Failure never switches to a local account.

## Standalone client and demo

Only this section needs the Go bridge. It keeps a separate device session.
To use it for a real account, set `(setq wa4e-backend 'standalone)`
before starting. The demo selects its own backend automatically.

### Try it without a phone

The demo runs the same bridge and SQLite code as a linked session. It replays
invented conversations in a disposable directory. Messages you send in the
demo stay there. Demo attachments have labels but no downloadable files.

From a source checkout, run `make demo`. With an installed package and a
built bridge, run `M-x wa4e-demo`. Wait a few seconds for the simulated sync.

1. Press `b g` to see groups, then `U` to keep only unread groups.
2. Select **Boulder Wednesdays** and press `RET`. Use `k` and `j` to move
   between messages. Press `R` to quote a message and type a reply.
3. Press `C-c C-k` to leave the draft. Press `c` to resume it and `C-c C-c`
   to send the simulated reply. Try `S` and search for `rope` to jump to
   a specific message in another chat. Press `G` for the latest messages.
4. Return to the headers with `q`. Use `i` to stage read marks. Type
   `b m` to inspect all marked chats and `x` to apply the batch.
5. Press `Q` to stop the demo. Use `?` for the keyboard reference.

### Build the standalone bridge

Use Emacs 29.1 or newer with native JSON support, Make, Go and a C compiler
for SQLite. The bridge module specifies Go 1.26.9. Recent Go installations
with `GOTOOLCHAIN=auto` can download the required toolchain. The initial build
downloads Go modules. The target platforms are Linux and macOS.

**From the package archive**

1. Run `M-x package-install-file` and select `wa4e-0.4.0.tar`.
2. Run `M-x wa4e-build`. Wait for the compilation buffer to report success.
3. Run `M-x wa4e-demo`.

**From source**

Run `make build` in this directory and put the following in your init file,
changing the path to the directory containing `wa4e.el`.

```elisp
(add-to-list 'load-path (expand-file-name "~/code/wa4e"))
(setq wa4e-backend 'standalone)
(require 'wa4e)
(global-set-key (kbd "C-c w") #'wa4e)  ; optional
```

### Link a separate phone session

This is an unofficial WhatsApp client based on
[whatsmeow](https://github.com/tulir/whatsmeow). The
[upstream project](https://github.com/dwmkerr/whatsapp.nvim#other-notes)
warns that using this client may violate WhatsApp's terms. Linking grants
the machine running Emacs access to private messages and device keys.

With the demo stopped, run `M-x wa4e-login` or press `L` in the unpaired
inbox. On the phone, open WhatsApp, choose **Linked devices**, tap
**Link a device** and scan the QR code. Use a large enough window and a
monospaced font with block characters. Keep the pairing screen private.

After pairing, `M-x wa4e` opens the inbox and reuses the current session.
`M-x wa4e-status` reports connection and sync state. If read marks are
out of sync, open WhatsApp on the phone to let it send a fresh snapshot.

## Inbox and reader

If Evil is loaded, headers and conversations start in Emacs state. Drafts
start in insert state. No global keys are installed by the package.

| Keys | Action |
| --- | --- |
| `a`, `f`, `W` | Toggle attention view, flag for Today, watch a sent message |
| `g o` | Open the Outbox, including saved drafts |
| `g v`, `g V` | Play or stop a voice note, request transcription |
| `b i`, `b d`, `b g` | Inbox, direct chats, ordinary groups |
| `b c`, `b C` | Communities, channels |
| `C--`, `C-+` or `C-=` | Shrink or grow the side-by-side inbox by five columns |
| `b t`, `b 1` to `b 6`, `b w` | Today, last 24 to 144 hours, last seven days |
| `b a` or `b *` | All chats, including communities and archives, clearing the unread filter |
| `b A`, `b W`, `b m` | Archived, drafts, marked |
| `U`, `F`, `M-F` or `b u` | Toggle unread on top of the current view |
| `B` followed by a bookmark key | Edit the query for this use |
| `s` or `/` | Edit the headers query |
| `S` | Search the local message history across all chats |
| `M` or `M-f`, `N` | Find a chat, start a conversation |
| `o`, `O` | Open the WhatsApp app or WhatsApp Web |
| `n` / `p`, `]` / `[` | Next or previous chat, next or previous unread chat in either pane |
| `j` / `k` | Next or previous chat in headers, whole message in reader |
| `M-j` / `M-k` or down / up | Move by message in the reader, including across dates and photos |
| `J` / `K`, `g j` / `g k` | Page through the conversation, move by visual line in the reader |
| `g g`, `G` | First or last chat in headers, first loaded or newest message in the reader (use `g G` for newest with AI enabled) |
| `g u` | Estimate the first unread message from the incoming message count |
| `g q`, `g b` | Visit a quoted message in local history, jump back to the reply |
| `M-y`, `M-h` | Copy the original message text, select the whole rendered message |
| `RET`, `TAB` or `y` | Read a chat, focus a group thread or switch panes. `h` returns to the inbox |
| `M-n`, `M-p` | Next or previous chat from the reader |
| `t` or `m m`, `T` | Toggle one selection and advance, select or clear the filtered list |
| `X i`, `X u` | Mark selected chats read or unread immediately |
| `X z`, `X Z` | Choose a snooze time for selected chats, wake selected chats |
| `i`, `r` or `m r` | Stage the chat as read and advance |
| `m u` or `M-u` | Stage the chat as unread and advance |
| `u`, `m U`, `x` | Unmark one, clear all, execute all marks including hidden ones |
| `z`, `Z` | Snooze for three hours or choose a wake time |
| `b s`, `Z u` | Show snoozed chats, wake the selected chat now |
| `c`, `R` in reader, `C` | Write or resume, quote a message, choose a contact |
| `C-c e` or `M-s :` in a draft | Insert an emoji by name or complete a typed `:shortcode` with Cape |
| `g d` | Review drafts with matching sent messages from the last seven days |
| `+` | React to a message |
| `L` | Load an older page. `k` at the first message also loads history and steps back |
| `C-s` | Standard incremental search in the loaded buffer |
| `g [`, `g ]` | Previous or next attachment |
| `RET` in reader | Follow a quote or open a link or attachment directly |
| `d` or `M-a`, `v` or `A` | Download an attachment, toggle a graphical image preview |
| `.` or `g r` or `M-g`, `?` | Refresh both panes, show help |
| `q`, `Q` | Return or hide the inbox, disconnect and close |

Wide windows show the reader on the right. Narrow windows place it below
the list. Set `wa4e-split` to `'right`, `'below` or `'single` to override.
The headers show unread counts, the chat type, `*` for drafts, `›` for the
open chat and `R` or `U` for pending marks. A message can reorder the list
without changing the identity of the selected chat.

The side-by-side inbox starts at 48 columns (`wa4e-index-width`).
The date follows the chat type. Today's messages show a time, older messages
show a date. Hover for the full timestamp. Below 62 columns the name, type,
date and photos stay visible, with text previews on hover. Set `wa4e-preview-width` to
change the preview limit (88 columns by default) or to zero to hide
previews. Press `.` to redraw. Filtering still uses the complete cached
preview. The selected row uses the buffer-local `wa4e-inbox-selection` face.

The reader keeps names, times, quotes and messages together on the left.
Hebrew runs read right to left. Copying a message removes the layout
markers and extra line breaks. The reader uses the full available width.
Set `wa4e-reader-width` to a column count to limit it.

The reader keeps up to 180 messages at a time (`wa4e-history-limit`).
With wacli, `k` and `j` load the adjacent messages from the local archive
as you cross either edge. `G` returns to the latest message. Closing a
conversation with `q` releases its text and previews. `M-s w` keeps your
place for the next toggle.

If Emacs becomes sluggish, run `M-x wa4e-diagnostics`. It shows memory
use where available, garbage collection time, pending requests, image
activity and buffer sizes. It works offline and omits buffer names, chat
names and message text. To isolate image loading, set
`(setq wa4e-auto-preview-images nil)` and reopen the conversation.

The inbox and date bookmarks exclude archived chats, communities and channels.
`b C` opens channels, including those with unread posts.
`b c` lists both community parents and linked groups identified by wacli.
Ordinary groups remain in the inbox. `b t` starts at local midnight.
`b 2` and `b 3` use rolling windows of 48 and 72 hours. Use `b a` for
all active chats or `M` to jump directly to a chat.

`o` opens the native app and `O` opens WhatsApp Web. For a direct chat
identified by a phone number, wa4e includes the number in the link.
For groups, channels and private identifiers, wa4e opens the client and
shows a search hint in Emacs. It never puts message text in the link.
Set `wa4e-app-command` or `wa4e-browser-command` to customize the launcher.

### Snooze and marks

`z` hides the selected chat for `wa4e-default-snooze-minutes` (180 by
default). `Z` offers a duration, tomorrow, a week, or a specific date and
time. `b s` shows snoozed chats with their wake times. Use `Z u` to bring
one back early. Snoozes silence wa4e notifications and stay local to the
current profile. They persist across restarts and do not mute the phone.
Drafts and staged marks remain accessible in their respective bookmarks.

`i` stages a read mark. `x` applies all staged marks, including those
outside the current view. Set `wa4e-confirm-marks` to `t` for a summary
and confirmation before applying. Opening a chat alone does not send a
read receipt by default.

For a whole view, filter first, then use `T X i`. A `+` identifies a
selected chat. `X` shows how many selections are outside the current view.
It applies the chosen action only to selected chats. Unrelated staged
marks stay queued. `m U` clears all selections and staged marks.
The inbox reflects pending changes immediately. The wacli backend sends
up to 12 marks per request and synchronizes once per batch. Failed or
unconfirmed marks remain available for review with `b m`. Check the
current state before retrying. Bulk snooze saves all wake times together.

### Searches and bookmarks

Headers queries match words in the name, chat ID and latest message. All
terms must match. Prefix a term with `-` to exclude it. For example,
`is:group is:unread -is:archived trip` finds unread groups with “trip” in
the name, identifier or preview. Other filters include `is:direct`,
`is:community`, `is:channel`, `is:snoozed`, `today`, `after:2d`, `is:read`,
`is:draft` and `is:marked`.
To add a shortcut after loading wa4e,
evaluate the following form.

```elisp
(add-to-list 'wa4e-bookmarks
             '(?T "Trips" "is:group -is:archived trip") t)
```

Press `b T` to open it. `U` preserves the underlying query. Use `S` for a
literal substring anywhere in stored message text, including archived
chats. It returns up to 100 newest results. SQLite folds ASCII case and
matches other scripts literally. Selecting a result opens the page ending
at that message. In the wacli cache, `j` continues forward from a search
result or quote. `L` goes further back and `G` resumes the live view.

### Optional attention view and group threads

The regular inbox remains the default. Press `a` in either pane to switch
to the attention view. Press it again to restore the normal list, including
its bookmark and unread filter. The sections use local evidence only.

- **Needs a reply** shows a recent incoming direct message or an explicit
  group reply to you. A later message from you, including from your phone,
  clears the hint. The default window is seven days (`wa4e-attention-days`).
- **Waiting For** tracks one outgoing message per chat. On a sent message
  press `W t` for tomorrow at 09:00, `W f` for next Friday at 09:00 or
  `W d` to choose a date and time. Use `W u` to clear the watch. An
  incoming direct answer can clear it. In groups it takes a reply quoting
  the original message. Other group chatter leaves the watch intact.
- **Today** includes unanswered watches once their deadline passes and
  conversations you flag with `f`. Press `f` again to clear a flag.
- **Caught up** contains the remaining visible chats.

A watched or flagged conversation stays visible in Attention even with
the unread overlay on. Other filters, including snoozes, still apply.
Automatic detection needs the local wacli cache. It checks the latest 64
messages per relevant chat. A reply buried by newer messages between syncs
can be missed. Flags and watches stay local. The ordinary bookmarks still work.

On a group message, `TAB` follows explicit quote IDs to isolate the loaded
discussion. Indentation shows reply depth. `TAB` again returns to chronology.
Load older messages first if you need more context. On unrelated messages
`TAB` switches panes. `y` always switches panes.

### Optional AI commands

AI is disabled by default. Set `wa4e-ai-command` to a trusted text-only
program that reads a UTF-8 prompt on stdin and writes its answer to stdout.
For example, if this model is already installed locally, use
`(setq wa4e-ai-command '("ollama" "run" "llama3.2"))`. Avoid tools with
shell or file access. Depending on your program, content may leave your
computer or be retained. Each request asks first.

| Reader key | Action |
| --- | --- |
| `G` | Catch up since the previous visit in this session, or use recent loaded messages on first visit |
| `g a` | Extract actions and commitments |
| `g D` | Extract decisions and deadlines |
| `g T` | Translate the selected message to English, French or Hebrew |
| `g R` | Prepare an editable reply without sending or replacing an existing draft |
| `g ?` | Ask about the conversation |
| `g G` | Go to the latest message, also the default action of `G` when AI is off |

Only loaded text from this chat or focused thread is eligible, up to 32
messages and 64 KiB per request. The prompt uses speaker aliases. The text
itself can contain private details. Use numbered links to check the sources.
`M-x wa4e-ai-stop` cancels a request and clears visit markers and results.

### Clipboard and voice

In a wacli draft, `C-c C-y` attaches a clipboard image. On macOS `s-v`
also pastes an image when available and otherwise pastes text. Paste again
to replace the image, or use `C-c C-x` to remove it. Check the preview
before sending. Text becomes the caption. The PNG limit is 8 MiB, 8192
pixels per side and 24 megapixels.

Press `g v` on a voice note to play it locally or stop playback.
Install ffplay, mpv or, on macOS, ffmpeg with afplay. `g V` requests
transcription only when configured. For local transcription set
`wa4e-voice-transcribe-command` to `'whisper` and supply ffmpeg,
whisper-cli and `wa4e-voice-model-file`.
A custom command receives the audio file path and can transmit the recording.
Nothing is transcribed automatically.

### Performance

Opening a recent chat reuses up to five in-memory pages of at most 256 KiB
of string data each. The reader checks SQLite in the background and patches
changed rows. `M-x wa4e-diagnostics` reports recent timings, slow operations,
garbage collections and row reuse. Only the latest 128 timing samples are
kept. The counters include no chat names, IDs or message contents.

The server stages message changes in up to 4 MiB of memory before spilling
to a private temporary file. The file closes when the sync finishes or the
SSH session ends. This releases the archive read lock before network I/O.
Message batches target 1 MiB or 256 records, whichever comes first.

### Drafts

Each conversation has at most one open editor. In wacli mode the Outbox
saves text, quotes and images locally after a short pause, on leaving the
draft and before dispatch. Press `g o` to review the Outbox, `RET` to
resume an entry, `g` to recheck receipts and `q` to return. Press `c` in
a chat to resume its most recent draft. After a restart saved drafts
reopen on demand. Files in the profile's `outbox-v1` directory have mode
`0600` and contain unencrypted content. Keep this cache off shared disks.

`C-c C-c` sends the whole buffer. Messages and `+` reactions in direct
chats and groups of up to ten members go through without a second prompt.
Larger groups and groups with an
unknown size require one confirmation. Counts come from the latest wacli
roster snapshot and can lag live membership. The server checks the stored
count again before dispatching an unconfirmed group send. If it has grown
past the limit or disappeared, the draft stays available in the Outbox. Refresh before retrying.

With the Hebrew keyboard active, press the same physical `C-c C-c` keys.
The composer accepts `C-ב` for either half of the shortcut. For a large
group you can confirm with Space or decline with Delete.

Set `wa4e-compose-restore-english` to `t` to ask macOS to restore the
last English keyboard after a confirmed Hebrew send. The draft must be focused, selected and
unchanged, and the Mac keyboard must still be Hebrew. This runs locally
using the existing Python interpreter. No message text goes to the
keyboard helper. This feature is off by default.

These settings are available through `M-x customize-group RET wa4e RET`.

```elisp
(setq wa4e-compose-confirm-send nil
      wa4e-compose-confirm-large-groups t
      wa4e-compose-large-group-threshold 10
      wa4e-compose-discard-word-threshold 20)
```

Enable `wa4e-compose-confirm-send` to confirm every message and reaction.
Disable both send confirmation options to skip all send prompts.

`C-c C-k` keeps the text and quote without asking. Press `c` to resume.
An empty draft without a quote closes when you leave the composer.
`C-c C-o` switches to the reader and `C-c C-q` removes the quote.
`C-c C-d` discards the draft. Discarding or killing a draft asks for a
single `y` or `n` only above 20 words. Quoted text and the recipient
do not count. Set `wa4e-compose-discard-word-threshold` to `nil` to
discard drafts of any length without asking.

Once a send is queued locally, the composer returns to the reader. On
macOS with keyboard restoration enabled, a Hebrew draft keeps focus until confirmation so the keyboard can
be restored. A confirmed send clears only the unchanged draft. Later edits
stay separate. A definite refusal leaves the message available for editing.

The local helper and server record a unique attempt ID, message fingerprints
and send status. The server reserves the ID before dispatch and refuses to
repeat it. The receipt records acceptance by WhatsApp, not delivery or a
read receipt. During sync, wa4e reconciles unresolved attempts, including
after a restart. If no receipt is available, only one unique new outgoing
text with the same recipient, body and reply target in the 70-second window
can resolve an attempt. A matching caption cannot confirm an image.

Recovery never resends. Check WhatsApp before deliberately repeating an
uncertain send with `C-u C-c C-c`. If you verified the message yourself,
use `C-c C-d` to discard the local copy. No WhatsApp history is removed.

For older drafts, press `g d` in the inbox or reader (`M-x wa4e-cleanup-drafts`).
This lists exact matches in the local cache from the past seven days.
An old match can be a phrase you use often. Press `u` to keep a draft and
remove it from the list, `x` to close the remaining listed drafts, or `q`
to cancel. Pending sends and drafts edited during review stay open.
Cleanup never sends messages or deletes chat history.

### Privacy and limits

- The standalone Go bridge stores plaintext history, session keys and media in
  `$XDG_DATA_HOME/wa4e` or `~/.local/share/wa4e`. Use a dedicated, private,
  local directory. `wa4e-store-directory` selects another one. The bridge
  sets its directory permissions to `0700`. Keep it out of cloud sync.
- `wa4e-mark-read-on-view` and `wa4e-share-presence` both default to `nil`.
  Applying read marks can send receipts. Applying read or unread marks
  can make you briefly visible online. Phone synchronization is best effort.
  Typing indicators require presence and the standalone bridge.
- `wa4e-notify` echoes the chat name for incoming messages in other chats.
  With wacli, it uses increases in unread counts with new message activity.
  Set it to `nil` to silence these notifications.
- `q` keeps the connection alive. `Q` or `M-x wa4e-stop` disconnects and
  keeps saved wacli drafts. Standalone and demo drafts stay in memory only.
  When those sessions close, Emacs asks once if any individual draft exceeds
  the threshold or a send is pending.
  Standalone `M-x wa4e-logout` requests unlinking and
  clears local session and message records even if the phone cannot be
  reached. Check Linked devices on the phone in that case. Cached files
  can remain on disk. On a subsequent unpaired startup the bridge moves
  any previous chat history and media into a private `unlinked-*` directory.
  Logout does not securely erase backups or cached files.
- Graphical Emacs fetches visible photos and stickers one at a time and
  keeps them in the local media cache. The wacli server limits automatic
  downloads to 4 MiB and JPEG, PNG, GIF or WebP. Set `wa4e-auto-preview-images`
  to `'reader` for chat images only, or `nil` for manual previews. Use `v`
  to hide a preview or request one manually. On macOS, wa4e uses the
  built-in `sips` program to make a preview up to 420 pixels on its
  longest side, one image at a time. It saves these PNGs beside the
  originals in the private media cache. Use `RET` to open an image
  externally if it is too large for inline display. Older media can expire.
- Manual downloads are limited to 25 MiB. HTTP and HTTPS links, manual
  downloads, previews and opening supported attachments all work without
  a confirmation prompt. Check the source before opening a file. External
  viewers run on the Emacs host. Outgoing messages support text, quotes
  and reactions. With wacli you can also paste an image into a draft.
  General file uploads and calls are outside this release.

## Development and credits

Run `make test-python` to check the cache, server and client against synthetic
data. `make test` also runs the Go tests, strict Emacs byte compilation and ERT
tests. Set `EMACS` to the desired executable. `make package` produces a
generic, installable tarball in `dist/` from an explicit file list. Keep
personal settings in your init file. `make test-package` installs that tar
in an isolated Emacs home, restarts Emacs and reads synthetic chats through
a local wacli stub with SSH and Go disabled.

For bug reports, include your OS, Emacs version, Python version, and
`wacli --version`. Reproduce the problem with `M-x wa4e-demo` if possible.
Keep chat text, contact details, QR codes, logs with private data and
credentials out of [public issues](https://github.com/guibor/wa4e/issues).

**Emacs client and integration** by MDF and OpenAI Codex (GPT-6). MIT
license. The [Go bridge and synthetic account](https://github.com/dwmkerr/whatsapp.nvim/tree/8fc577868e7b1a52ce35d5991f415bbf8feb8bb8/dist)
are adapted from Dave Kerr's whatsapp.nvim under the [upstream MIT
license](bridge/LICENSE). The Emacs integration extends the bridge with
local message search, ID-based pagination and separation of unlinked caches.
