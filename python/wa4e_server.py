#!/usr/bin/env python3
"""wa4e over stdin/stdout, for a wacli 0.26.1 archive and sync owner.

SPDX-License-Identifier: MIT

One process per local or SSH session. RPCs supply method names and data only.
CLI arguments, paths, SQL, and the subset of fields sent to wacli are fixed here.
The read connection never opens session.db.  All changes to WhatsApp go through
the running wacli owner's version 1 send delegate, never through SQL.
"""

import argparse
import base64
import contextlib
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import socket
import sqlite3
import stat
import subprocess
import sys
import tempfile
import time


MAX_MEDIA = 25 * 1024 * 1024
MAX_PREVIEW = 4 * 1024 * 1024
PREVIEW_TYPES = {"image/jpeg", "image/png", "image/gif", "image/webp"}
MAX_REQUEST = 12 * 1024 * 1024  # Includes an optional 8 MiB base64-encoded PNG.
PAGE = 256
SYNC_BATCH_BYTES = 1024 * 1024
SYNC_MEMORY_BYTES = 4 * 1024 * 1024
MAX_MARKS = 12
WRITES = {"message.send", "message.react", "chat.read", "chat.unread", "chat.mark_batch"}
ACTIONS = WRITES | {"contacts.search", "media.download", "message.status"}
JID = re.compile(r"[0-9]+(?:-[0-9]+)?@(?:s\.whatsapp\.net|lid|g\.us|newsletter|broadcast)")
# The v1 delegate explicitly distinguishes queue refusal from an error after
# dispatch. Only map known pre-send errors. Raw errors can include chat data.
BEFORE_DISPATCH = (
    "request deadline passed before dispatch; it was not sent",
    "request timed out in the send queue before dispatch; it was not sent",
    "send spacing exceeded request timeout before dispatch; it was not sent",
)
MEDIA_EXT = {
    "image/jpeg": "jpg", "image/png": "png", "image/gif": "gif",
    "image/webp": "webp", "image/heic": "heic", "video/mp4": "mp4",
    "video/quicktime": "mov", "video/webm": "webm", "video/3gpp": "3gp",
    "audio/mpeg": "mp3", "audio/ogg": "ogg", "audio/opus": "opus",
    "audio/mp4": "m4a", "audio/aac": "aac", "audio/wav": "wav",
    "application/pdf": "pdf", "text/plain": "txt", "text/csv": "csv",
    "text/vcard": "vcf", "text/calendar": "ics", "application/zip": "zip",
    "application/vnd.openxmlformats-officedocument.wordprocessingml.document": "docx",
    "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet": "xlsx",
    "application/vnd.openxmlformats-officedocument.presentationml.presentation": "pptx",
}


class RequestError(Exception):
    """A fixed, safe description suitable for display in Emacs."""


class Unconfirmed(RequestError):
    """A write may have reached WhatsApp. Never replay it."""


def encode(obj):
    return json.dumps(obj, ensure_ascii=False, separators=(",", ":")).encode("utf-8")


def require_text(params, key, maximum=256):
    value = params.get(key)
    if not isinstance(value, str) or not value.strip() or len(value) > maximum or "\0" in value:
        raise RequestError("Invalid argument")
    return value


def media_name(filename, mime_type):
    mime = (mime_type or "").partition(";")[0].strip().lower()
    stem = Path(filename or "attachment").stem
    stem = re.sub("[^a-zA-Z0-9_-]+", "_", stem).strip("_-")[:80] or "attachment"
    return stem + "." + MEDIA_EXT.get(mime, "bin")


# v0.26.1 writes message_changes in the same transaction as messages.
# Read only visible columns. Never transfer CDN paths, credentials or remote
# file paths. Render reactions as references so a deleted quote cannot persist
# in the cached reaction's display text.
VISIBLE = """m.deleted_at IS NULL AND m.payload_purged_at IS NULL
             AND m.revoked=0 AND m.deleted_for_me=0"""
BODY = """CASE WHEN m.reaction_to_id IS NOT NULL
             THEN coalesce(nullif(m.reaction_emoji,''),'[reaction removed]')
             WHEN m.media_type IS NOT NULL
             THEN coalesce(nullif(m.media_caption,''),m.text,'')
             ELSE coalesce(nullif(m.text,''),m.display_text,'') END"""
MESSAGE_SQL = f"""
    SELECT m.rowid AS row_order,m.chat_jid,m.msg_id AS id,m.ts,m.from_me,
           coalesce(m.sender_jid,'') AS sender,
           coalesce(nullif(m.sender_name,''),nullif(p.full_name,''),
                    nullif(p.push_name,''),m.sender_jid,'') AS sender_name,
           {BODY} AS text,coalesce(m.quoted_msg_id,m.reaction_to_id) AS quoted_id,
           m.reaction_to_id IS NOT NULL AS is_reaction,m.media_type,m.filename,m.edited
      FROM messages m LEFT JOIN contacts p ON p.jid=m.sender_jid
     WHERE {VISIBLE}"""
# The roster has one row per member. Missing rosters are unknown, never a
# zero-person group that can bypass send confirmation. Use this same indexed
# count for both the inbox snapshot and the final local check before sending.
GROUP_SIZE = """CASE WHEN g.jid IS NOT NULL AND g.left_at IS NULL
                THEN nullif((SELECT count(*) FROM group_participants gp
                              WHERE gp.group_jid=g.jid),0) END"""
HEADER_SQL = f"""
    SELECT c.jid,
           coalesce(nullif(a.alias,''),nullif(p.full_name,''),
                    nullif(nullif(c.name,c.jid),''),nullif(p.push_name,''),c.jid) AS name,
           c.kind='group' OR c.jid LIKE '%@g.us' AS is_group, c.archived, c.pinned,
           {GROUP_SIZE} AS group_size,
           g.is_parent OR nullif(g.linked_parent_jid,'') IS NOT NULL AS is_community,
           CASE WHEN g.is_parent THEN coalesce(nullif(g.name,''),c.name,'')
                ELSE coalesce(nullif(parent.name,''),parent_chat.name,'') END AS community_name,
           max(c.unread,c.unread_count) AS unread,
           coalesce(c.last_message_ts,0) AS last_ts,
           (SELECT substr(coalesce(nullif({BODY},''),'['||m.media_type||']',''),1,256)
              FROM messages m WHERE m.chat_jid=c.jid AND {VISIBLE}
             ORDER BY m.ts DESC,m.rowid DESC LIMIT 1) AS last_text
      FROM chats c LEFT JOIN contacts p ON p.jid=c.jid
                   LEFT JOIN contact_aliases a ON a.jid=c.jid
                   LEFT JOIN groups g ON g.jid=c.jid
                   LEFT JOIN groups parent ON parent.jid=nullif(g.linked_parent_jid,'')
                   LEFT JOIN chats parent_chat ON parent_chat.jid=nullif(g.linked_parent_jid,'')
     ORDER BY c.pinned DESC,c.last_message_ts DESC,c.jid"""
CONTACT_SQL = """
    SELECT p.jid,coalesce(nullif(a.alias,''),nullif(p.full_name,''),
           nullif(p.push_name,''),nullif(p.business_name,''),p.jid) AS name
      FROM contacts p LEFT JOIN contact_aliases a ON a.jid=p.jid
     ORDER BY name COLLATE NOCASE,p.jid"""


def header(row):
    data = dict(row)
    for key in ("is_group", "is_community", "archived", "pinned"):
        data[key] = bool(data[key])
    data["last_text"] = data["last_text"] or ""
    return data


def message(row):
    data = dict(row)
    data["from_me"] = bool(data["from_me"])
    data["edited"] = bool(data["edited"])
    if data.pop("is_reaction"):
        data["is_reaction"] = True
    for key in ("quoted_id", "media_type", "filename"):
        if not data[key]:
            del data[key]
    if "filename" in data:
        data["filename"] = Path(data["filename"].replace("\\", "/")).name
    return data


def changed_messages(db, checkpoint):
    """Stream each changed key once. A move can affect both the old and new key."""
    keys = db.execute("""
        SELECT chat_jid,msg_id FROM message_changes WHERE sequence>?
        UNION
        SELECT new_chat_jid,new_msg_id FROM message_changes
         WHERE sequence>? AND new_chat_jid<>'' AND new_msg_id<>''
    """, (checkpoint, checkpoint))
    for key in keys:
        row = db.execute(MESSAGE_SQL + " AND m.chat_jid=? AND m.msg_id=?", tuple(key)).fetchone()
        yield ("messages", message(row)) if row is not None else ("deletes", list(key))


def stage_changes(db, checkpoint, stream):
    """Bound snapshot memory even when the SSH peer stops reading.

    Write private JSON lines while SQLite is consistent, then release the
    read lock before sending anything. Never retain the whole message list.
    """
    if checkpoint is None:
        changes = (("messages", message(row))
                   for row in db.execute(MESSAGE_SQL + " ORDER BY m.rowid"))
    else:
        changes = changed_messages(db, checkpoint)
    for kind, data in changes:
        stream.write(encode((kind, data)) + b"\n")


def staged_pages(stream):
    stream.seek(0)
    part, count, size = {}, 0, 0
    for line in stream:
        if count and (count >= PAGE or size + len(line) > SYNC_BATCH_BYTES):
            yield part
            part, count, size = {}, 0, 0
        key, data = json.loads(line)
        part.setdefault(key, []).append(data)
        count += 1
        size += len(line)
    if part:
        yield part


def _image_sender():
    # wa4e-ssh starts Python in isolated mode. Load only the installed sibling.
    path = Path(__file__).resolve().with_name("wa4e_media.py")
    if path.is_file():
        spec = importlib.util.spec_from_file_location("wa4e_media", path)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        return module.send_image


SEND_IMAGE = _image_sender()


def local_store():
    """Match wacli 0.26.1 internal/config.DefaultStoreDir for local sessions."""
    override = os.environ.get("WACLI_STORE_DIR")
    if override:
        return Path(override).expanduser()
    legacy = Path.home() / ".wacli"
    if sys.platform != "linux":
        return legacy
    xdg = Path(os.environ.get("XDG_STATE_HOME", ""))
    if xdg.is_absolute():
        return xdg / "wacli"
    default = Path.home() / ".local/state/wacli"
    return legacy if legacy.exists() and not default.exists() else default


class Server:
    RequestError = RequestError
    Unconfirmed = Unconfirmed

    def __init__(self, store, wacli, allow_writes=False, *, local=False):
        self.local = local
        self.store = Path(store).expanduser().absolute()
        self.cli = str(Path(wacli).expanduser().absolute()) if "/" in str(wacli) else str(wacli)
        # The socket bypasses the wacli CLI. Honor its local read-only switch
        # before advertising write capability or accepting a write request.
        self.read_only_env = local and os.environ.get("WACLI_READONLY", "").strip().lower() in (
            "1", "true", "yes", "on")
        self.allow_writes = allow_writes and not self.read_only_env
        self.store_id = None
        self.previous_hash = None
        self.previous_chats = {}
        self.delegate = self.store / ".send.sock"
        self.compatible = None

    def _command(self, *args, timeout=10):
        # Input and errors could include message data. No shell, SSH command
        # interpolation, raw exceptions or unredacted CLI diagnostics.
        try:
            return subprocess.run([self.cli, *args], check=True, timeout=timeout,
                                  stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                  stderr=subprocess.DEVNULL).stdout
        except (OSError, subprocess.SubprocessError) as exc:
            if self.local and isinstance(exc, OSError):
                raise RequestError("Cannot start wacli. Install wacli 0.26.1 or set "
                                   "wa4e-wacli-program to its executable") from None
            raise RequestError("wacli unavailable or command failed") from None

    def _read(self, *args, timeout=10):
        reply = json.loads(self._command("--store", str(self.store), "--read-only",
                                         "--json", *args, timeout=timeout))
        if not reply.get("success"):
            raise RequestError("wacli read failed")
        return reply["data"]

    def _account(self):
        if self.compatible is None:
            self.compatible = self._command("--version").strip() == b"wacli 0.26.1"
        if not self.compatible:
            raise RequestError("Unsupported wacli version. This adapter requires 0.26.1")
        if self.local and not (self.store / "wacli.db").is_file():
            raise RequestError("No local wacli.db. Set wa4e-wacli-store-directory to the paired "
                               "store or run wacli auth in a terminal for that store")
        try:
            state = self._read("auth", "status")
            if not isinstance(state, dict):
                raise ValueError("Invalid account status")
        except (RequestError, ValueError, KeyError, AttributeError):
            if self.local:
                raise RequestError("Cannot read the local wacli account. Check "
                                   "wa4e-wacli-store-directory and run wacli doctor for that store") from None
            raise
        if not state.get("authenticated") or not state.get("linked_jid"):
            if self.local:
                raise RequestError("Local wacli is not paired. Run wacli auth in a terminal for this store")
            raise RequestError("wacli is not paired")
        return state["linked_jid"]

    def _delegate_id(self):
        if not self.allow_writes:
            return None
        try:
            info = self.delegate.lstat()
        except OSError:
            return None
        if (stat.S_ISSOCK(info.st_mode) and info.st_uid == os.geteuid()
                and not (info.st_mode & 0o077)):
            return info.st_dev, info.st_ino, info.st_ctime_ns
        return None

    def _can_write(self):
        return self._delegate_id() is not None

    @contextlib.contextmanager
    def _snapshot(self, params, initial=False):
        linked = self._account()
        uri = (self.store / "wacli.db").as_uri() + "?mode=ro"
        with contextlib.closing(sqlite3.connect(uri, uri=True, timeout=3)) as db:
            db.row_factory = sqlite3.Row
            db.execute("PRAGMA query_only=ON")
            db.execute("BEGIN")
            store = db.execute("SELECT store_id FROM retrieval_state WHERE id=1").fetchone()
            if not store or not store[0]:
                raise RequestError("Archive identity unavailable")
            identity = hashlib.sha256(encode([store[0], linked])).hexdigest()
            if ((self.store_id is not None and self.store_id != identity)
                    or (params.get("store_id") is not None and params["store_id"] != identity)):
                raise RequestError("Store identity changed")
            if not initial and not self.store_id:
                raise RequestError("Sync the archive first")
            yield db, identity

    def sync(self, params, emit):
        checkpoint = params.get("checkpoint")
        if checkpoint is not None and (type(checkpoint) is not int or checkpoint < 0):
            raise RequestError("Invalid checkpoint")
        # Large snapshots spill to a private temporary file. No named
        # archive remains if the SSH session is interrupted.
        with tempfile.SpooledTemporaryFile(max_size=SYNC_MEMORY_BYTES) as staged:
            return self._sync(params, emit, checkpoint, staged)

    def _sync(self, params, emit, checkpoint, staged):
        with self._snapshot(params, initial=True) as (db, identity):
            floor, high = db.execute("""
                SELECT floor,max(floor,coalesce((SELECT max(sequence) FROM message_changes),0))
                  FROM change_state WHERE id=1""").fetchone()
            full = (params.get("store_id") is None or checkpoint is None
                    or not floor <= checkpoint <= high)
            chats = [header(row) for row in db.execute(HEADER_SQL)]
            stage_changes(db, None if full else checkpoint, staged)
        # Release SQLite's WAL snapshot *before* blocking on the SSH stream.
        current = {c["jid"]: c for c in chats}
        digest = hashlib.sha256(encode(chats)).hexdigest()
        previous = params.get("headers_hash")
        emit({"store_id": identity, "full": full})
        if full or previous != digest:
            if not full and self.previous_hash is not None and previous == self.previous_hash:
                emit({"chat_updates": [c for c in chats if self.previous_chats.get(c["jid"]) != c],
                      "chat_deletes": sorted(self.previous_chats.keys() - current.keys())})
            else:
                emit({"chats": chats})
        for part in staged_pages(staged):
            emit(part)
        self.store_id = identity
        self.previous_hash = digest
        self.previous_chats = current
        result = {"store_id": identity, "checkpoint": high, "headers_hash": digest,
                  "full": full, "authenticated": True, "writable": self._can_write(),
                  "image_send": SEND_IMAGE is not None, "send_receipts": True}
        if self.read_only_env:
            result["read_only_env"] = True
        if params.get("attempts"):
            attempts = params["attempts"]
            if (not isinstance(attempts, list) or len(attempts) > 128 or
                    any(not isinstance(a, str) or len(a) > 64 for a in attempts)):
                raise RequestError("Invalid receipt request")
            try:
                result["receipts"] = self._receipts(attempts)
            except (OSError, sqlite3.Error):
                # An inaccessible sidecar must not break ordinary archive reads.
                result["receipts"] = []
        return result

    def _download(self, params, jid, msg_id, metadata):
        size, mime_type, filename, checksum, media_type = metadata
        if not size or size < 1 or not checksum or len(checksum) != 32:
            raise RequestError("Missing verified attachment metadata")
        if size > MAX_MEDIA:
            raise RequestError("Attachment exceeds 25 MiB")
        preview = params.get("preview") is True
        if preview:
            mime = (mime_type or "").partition(";")[0].strip().lower()
            if media_type not in ("image", "sticker") or mime not in PREVIEW_TYPES:
                raise RequestError("Unsupported automatic image preview")
            if size > MAX_PREVIEW:
                raise RequestError("Automatic image preview exceeds 4 MiB")
        # v0.26.1 supports verified read-only downloads during sync. Require
        # an explicit, private output file. No attachment-selected paths.
        with tempfile.TemporaryDirectory(prefix="wa4e-media-") as tmp:
            path = Path(tmp) / "payload.bin"
            try:
                result = self._read("media", "download", "--chat", jid, "--id", msg_id,
                                    "--output", str(path), timeout=6 if preview else 55)
            except RequestError:
                raise RequestError("Attachment unavailable from the wacli cache or server") from None
            if (not result.get("downloaded") or result.get("id") != msg_id
                    or result.get("chat") != jid or result.get("bytes") != size
                    or not stat.S_ISREG(path.lstat().st_mode) or path.stat().st_size != size):
                raise RequestError("Attachment verification failed")
            content = path.read_bytes()
        if len(content) != size or hashlib.sha256(content).digest() != checksum:
            raise RequestError("Attachment verification failed")
        # A deletion, account change, or replacement may have raced the download.
        with self._snapshot(params) as (db, _):
            row = db.execute(f"""SELECT file_sha256 FROM messages m WHERE {VISIBLE}
                              AND chat_jid=? AND msg_id=?""", (jid, msg_id)).fetchone()
            if not row or row[0] != checksum:
                raise RequestError("Attachment changed during download")
        return {"filename": media_name(filename, mime_type),
                "data": base64.b64encode(content).decode("ascii")}

    def _matches_recipient(self, request, reply, previous_row, image_sha256=None):
        """Accept a normalized direct address only with independent evidence."""
        jid, actual = request["to"], reply.get("to")
        if jid == actual:
            return True
        # Text recipient warmup can replace a phone JID. Outbound history
        # separately resolves the address to the chat's canonical phone JID.
        # Never infer identity from display names, similar numbers or text.
        if (previous_row is None or request["kind"] not in ("text", "file")
                or not jid.endswith("@s.whatsapp.net") or not isinstance(actual, str)
                or not re.fullmatch(r"[0-9]+@(?:s\.whatsapp\.net|lid)", actual)):
            return False
        try:
            with self._snapshot({}) as (db, _):
                if request["kind"] == "file":
                    return image_sha256 is not None and db.execute(f"""
                        SELECT 1 FROM messages m
                         WHERE {VISIBLE} AND rowid>? AND chat_jid=? AND msg_id=?
                           AND from_me=1 AND media_type='image' AND file_sha256=?
                           AND coalesce(media_caption,'')=? AND coalesce(quoted_msg_id,'')=?
                           AND reaction_to_id IS NULL AND edited=0
                    """, (previous_row, jid, reply["id"], image_sha256,
                          request.get("caption", ""), request.get("reply_to", ""))).fetchone() is not None
                return db.execute(f"""
                    SELECT 1 FROM messages m
                     WHERE {VISIBLE} AND rowid>? AND chat_jid=? AND msg_id=?
                       AND from_me=1 AND text=? AND coalesce(quoted_msg_id,'')=?
                       AND reaction_to_id IS NULL AND media_type IS NULL AND edited=0
                """, (previous_row, jid, reply["id"], request["message"],
                      request.get("reply_to", ""))).fetchone() is not None
        except (RequestError, sqlite3.Error):
            return False

    def _write(self, request, *, timeout=50, owner=None, previous_row=None, image_sha256=None):
        # wacli v0.26.1 cmd/wacli/send_ipc.go, sendDelegateVersion 1.
        # Only use the existing same-user sync owner. Never expose draft text
        # on the command line or fall back to a new WhatsApp session.
        current = self._delegate_id()
        if current is None:
            raise RequestError("Writes require --allow-writes and the wacli sync owner")
        if owner is not None and current != owner:
            raise RequestError("The wacli sync owner changed. Refresh before retrying")
        payload = dict(request, version=1, timeout_ms=int(timeout*1000),
                       deadline_unix_ms=int((time.time() + timeout) * 1000))
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as conn:
            conn.settimeout(timeout)
            try:
                conn.connect(str(self.delegate))
            except OSError:
                raise RequestError("wacli sync owner unavailable") from None
            # A restart can replace the path between lstat and connect.
            if owner is not None and self._delegate_id() != owner:
                raise RequestError("The wacli sync owner changed. Refresh before retrying")
            try:
                conn.sendall(encode(payload) + b"\n")
                with conn.makefile("rb") as incoming:
                    reply = json.loads(incoming.readline(MAX_REQUEST))
                if not isinstance(reply, dict):
                    raise ValueError()
                if reply.get("ok") is False and not reply.get("sent") and not reply.get("id"):
                    reason = reply.get("error")
                    if reason in BEFORE_DISPATCH:
                        raise RequestError("The wacli queue timed out before dispatch")
                    if isinstance(reason, str) and reason.startswith(
                            "send text to the linked account itself is not supported:"):
                        raise RequestError("Use WhatsApp's Message Yourself chat")
                if reply.get("ok") is not True:
                    raise ValueError()
                if request["kind"] == "mark_read":
                    action = "mark-read" if request["read"] else "mark-unread"
                    if reply.get("chat") != request["to"] or reply.get("action") != action:
                        raise ValueError()
                    return {"ok": True}
                mid = reply.get("id")
                if (reply.get("sent") is not True or not isinstance(mid, str)
                        or not mid.strip() or len(mid) > 256 or "\0" in mid
                        or not self._matches_recipient(request, reply, previous_row, image_sha256)
                        or (request["kind"] == "react" and (
                            reply.get("target") != request["id"]
                            or reply.get("reaction") != request["reaction"]))):
                    raise ValueError()
                return {"id": mid, "chat_jid": request["to"], "sent": True}
            except (OSError, ValueError):
                raise Unconfirmed("Operation unconfirmed. Check WhatsApp before retrying") from None

    def _mark_batch(self, params):
        """Share one identity check and deadline across one chunk of marks."""
        marks = params.get("marks")
        if not isinstance(marks, list) or not 1 <= len(marks) <= MAX_MARKS:
            raise RequestError("Invalid number of marks")
        actions = {}
        for mark in marks:
            if not isinstance(mark, dict) or type(mark.get("read")) is not bool:
                raise RequestError("Invalid read mark")
            jid = require_text(mark, "jid")
            if not JID.fullmatch(jid) or jid in actions:
                raise RequestError("Invalid or repeated chat identifier")
            actions[jid] = mark["read"]

        owner = self._delegate_id()
        if owner is None:
            raise RequestError("Writes require --allow-writes and the wacli sync owner")
        with self._snapshot(params) as (db, _):
            known = {jid for jid in actions
                     if db.execute("SELECT 1 FROM chats WHERE jid=?", (jid,)).fetchone()}

        # wacli 0.26.1 serializes mark_read on its send slot. Keep that order,
        # release the archive before waiting, and never grant a fresh 50s per chat.
        deadline = time.monotonic() + 50
        results = []
        for jid, read in actions.items():
            remaining = deadline - time.monotonic()
            try:
                if jid not in known:
                    raise RequestError("Unknown chat")
                if remaining < 0.1:
                    raise RequestError("Batch expired. Mark not submitted")
                self._write({"kind": "mark_read", "to": jid, "read": read},
                            timeout=remaining, owner=owner)
            except RequestError as exc:
                results.append({"jid": jid, "error": str(exc)})
            else:
                results.append({"jid": jid, "ok": True})
        return {"results": results}

    @contextlib.contextmanager
    def _journal(self, write=False):
        """Use a private sidecar, never a table in the wacli archive."""
        path = self.store / ".wa4e-sends.sqlite3"
        flags = os.O_CREAT | os.O_RDWR if write else os.O_RDONLY
        fd = os.open(path, flags | os.O_NOFOLLOW, 0o600)
        try:
            info = os.fstat(fd)
            if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid()
                    or info.st_mode & 0o077 or info.st_nlink != 1):
                raise PermissionError("Unsafe receipt journal")
        finally:
            os.close(fd)
        uri = path.as_uri() + ("?mode=rw" if write else "?mode=ro")
        with contextlib.closing(sqlite3.connect(uri, uri=True, isolation_level=None,
                                                timeout=3)) as db:
            db.row_factory = sqlite3.Row
            if write:
                db.execute("""CREATE TABLE IF NOT EXISTS sends (
                    store_id TEXT NOT NULL, attempt_id TEXT NOT NULL, jid TEXT NOT NULL,
                    digest TEXT NOT NULL, reply_to TEXT, image_digest TEXT,
                    status TEXT NOT NULL, id TEXT, error TEXT,
                    PRIMARY KEY(store_id,attempt_id))""")
            yield db

    def _receipts(self, attempts):
        try:
            with self._journal() as db:
                rows = db.execute("""
                    SELECT attempt_id,jid,digest,reply_to,image_digest,status,id,error
                    FROM sends WHERE store_id=? AND attempt_id IN ("""
                    + ",".join("?" for _ in attempts) + ")", (self.store_id, *attempts))
                return [dict(row) for row in rows]
        except FileNotFoundError:
            return []

    def _reserve(self, params):
        """Commit an exclusive claim before dispatch. Never reclaim a lost one."""
        attempt = require_text(params, "attempt_id", 64)
        if not re.fullmatch(
                r"[a-fA-F0-9]{32,64}|[a-fA-F0-9]{8}(?:-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12}", attempt):
            raise RequestError("Invalid send attempt ID")
        image = "image_png" in params
        text = params.get("caption", "") if image else params.get("text")
        if not isinstance(text, str) or (image and not isinstance(params["image_png"], str)):
            raise RequestError("Invalid message")
        key = dict(store_id=self.store_id, attempt_id=attempt, jid=params["jid"],
                   digest=hashlib.sha256(text.encode()).hexdigest(),
                   reply_to=params.get("reply_to"),
                   image_digest=hashlib.sha256(params["image_png"].encode()).hexdigest()
                   if image else None)
        try:
            with self._journal(write=True) as db:
                if db.execute("""
                    INSERT INTO sends(store_id,attempt_id,jid,digest,reply_to,image_digest,status)
                    VALUES(:store_id,:attempt_id,:jid,:digest,:reply_to,:image_digest,'pending')
                    ON CONFLICT(store_id,attempt_id) DO NOTHING""", key).rowcount:
                    return None
                existing = db.execute("""SELECT * FROM sends
                    WHERE store_id=:store_id AND attempt_id=:attempt_id""", key).fetchone()
        except (OSError, sqlite3.Error):
            raise RequestError("Cannot save send receipt before dispatch") from None
        if any(existing[k] != v for k, v in key.items()):
            raise RequestError("Send attempt ID already used for a different message")
        if existing["status"] == "sent":
            return dict(sent=True, id=existing["id"], chat_jid=key["jid"], attempt_id=attempt)
        if existing["status"] == "failed":
            raise RequestError(existing["error"])
        raise Unconfirmed("Operation unconfirmed. Check WhatsApp before retrying")

    def _record(self, attempt, *, mid=None, error=None):
        try:
            with self._journal(write=True) as db:
                if db.execute("""UPDATE sends SET status=?,id=?,error=?
                        WHERE store_id=? AND attempt_id=? AND status='pending'""",
                        ("sent" if mid else "failed", mid, error, self.store_id, attempt)).rowcount:
                    return
        except (OSError, sqlite3.Error):
            pass
        raise Unconfirmed("Operation unconfirmed. Check WhatsApp before retrying")

    def action(self, method, params):
        claimed = {}
        try:
            result = self._action(method, params, claimed)
            if claimed:
                self._record(claimed["attempt_id"], mid=result["id"])
                result.update(claimed)
            return result
        except Unconfirmed:
            raise
        except RequestError as exc:
            if method == "message.send":
                reason = str(exc) if str(exc).startswith("Not sent.") else f"Not sent. {exc}"
                if claimed:
                    self._record(claimed["attempt_id"], error=reason)
                raise RequestError(reason) from None
            raise

    def _action(self, method, params, claimed):
        if method not in ACTIONS:
            raise RequestError("Unsupported operation")
        if method in WRITES and not self.allow_writes:
            raise RequestError("This wa4e server is read-only")
        if method == "chat.mark_batch":
            return self._mark_batch(params)
        previous_row = None
        with self._snapshot(params) as (db, _):
            if method == "contacts.search":
                query = params.get("query", "")
                if not isinstance(query, str):
                    raise RequestError("Invalid query")
                return [dict(r) for r in db.execute(CONTACT_SQL)
                        if JID.fullmatch(r["jid"])
                        and query.casefold() in (r["name"] + " " + r["jid"]).casefold()]
            jid = require_text(params, "jid")
            if not JID.fullmatch(jid):
                raise RequestError("Invalid chat identifier")
            if method == "message.status":
                attempt = require_text(params, "attempt_id", 64)
                rows = self._receipts([attempt])
                if rows and rows[0]["jid"] == jid:
                    return rows[0]
                return dict(attempt_id=attempt, jid=jid, status="unknown")
            if method == "message.send" and "attempt_id" in params:
                prior = self._reserve(params)
                if prior:
                    return prior
                claimed["attempt_id"] = params["attempt_id"]
            if not db.execute("SELECT 1 FROM chats WHERE jid=?", (jid,)).fetchone():
                if method != "message.send" or not db.execute(
                        "SELECT 1 FROM contacts WHERE jid=?", (jid,)).fetchone():
                    raise RequestError("Unknown chat")
            if method == "media.download":
                msg_id = require_text(params, "id")
                metadata = db.execute(f"""
                    SELECT file_length,mime_type,filename,file_sha256,media_type FROM messages m
                     WHERE {VISIBLE} AND chat_jid=? AND msg_id=? AND media_type IS NOT NULL
                """, (jid, msg_id)).fetchone()
                if not metadata:
                    raise RequestError("Attachment not found")
            elif method in ("chat.read", "chat.unread"):
                request = {"kind": "mark_read", "to": jid, "read": method == "chat.read"}
            else:
                reply = params.get("reply_to")
                reacting = method == "message.react"
                if reacting or reply:
                    msg_id = require_text(params, "id" if reacting else "reply_to")
                    target = db.execute(f"""
                        SELECT sender_jid FROM messages m
                         WHERE {VISIBLE} AND chat_jid=? AND msg_id=?
                    """, (jid, msg_id)).fetchone()
                    if not target:
                        raise RequestError("Original message unavailable")
                if reacting:
                    if jid.endswith("@g.us") and not target[0]:
                        raise RequestError("Group sender unavailable")
                    request = {"kind": "react", "to": jid, "id": msg_id,
                               "sender": target[0] or "",
                               "reaction": require_text(params, "emoji", 64)}
                else:
                    if "image_png" in params:
                        if SEND_IMAGE is None:
                            raise RequestError("Image sending is unavailable")
                        body = params.get("caption", "")
                        if not isinstance(body, str) or len(body) > 65536 or "\0" in body:
                            raise RequestError("Invalid image caption")
                    else:
                        body = require_text(params, "text", 65536)
                    request = {"kind": "text", "to": jid, "no_preview": True, "message": body}
                    if jid.endswith("@s.whatsapp.net"):
                        previous_row = db.execute("SELECT coalesce(max(rowid),0) FROM messages").fetchone()[0]
                    if reply:
                        request["reply_to"] = msg_id
                        if target[0]:
                            request["reply_to_sender"] = target[0]
                if jid.endswith("@g.us") and "max_unconfirmed_group_size" in params:
                    limit = params["max_unconfirmed_group_size"]
                    if type(limit) is not int or limit < 0:
                        raise RequestError("Not sent. Invalid group size limit")
                    row = db.execute(f"SELECT {GROUP_SIZE} FROM groups g WHERE g.jid=?",
                                     (jid,)).fetchone()
                    if not row or row[0] is None or row[0] > limit:
                        raise RequestError("Not sent. Group size unknown or above the limit. "
                                           "Refresh (.) and retry with confirmation")
        if method == "media.download":
            return self._download(params, jid, msg_id, metadata)
        if method == "message.send" and "image_png" in params:
            return SEND_IMAGE(self, params, request, previous_row)
        return self._write(request, previous_row=previous_row)

    def dispatch(self, method, params, emit):
        if method == "sync":
            return self.sync(params, emit)
        return self.action(method, params)


def serve(server, source, sink):
    """Read one operation at a time. A failed operation is never replayed."""
    def send(**values):
        sink.write(encode({"id": rid, **values}) + b"\n")
        sink.flush()

    while line := source.readline(MAX_REQUEST + 1):
        rid = None
        if len(line) > MAX_REQUEST:
            send(error="Request too large")
            return
        try:
            req = json.loads(line)
            if (not isinstance(req, dict) or type(req.get("id")) is not int
                    or not isinstance(req.get("method"), str)
                    or not isinstance(req.get("params", {}), dict)):
                raise RequestError("Invalid request")
            rid = req["id"]
            result = server.dispatch(req["method"], req.get("params", {}),
                                     lambda part: send(part=part))
            send(result=result)
        except BrokenPipeError:
            raise
        except RequestError as exc:
            send(error=str(exc))
        except sqlite3.Error:
            send(error="Cannot read the local wacli 0.26.1 archive. Check wa4e-wacli-store-directory "
                       "and run wacli doctor for that store" if server.local else
                       "Cannot read the wacli 0.26.1 archive")
        except Exception:
            # Do not echo exception text, SQL, process arguments, or filenames.
            send(error="Invalid request or unavailable wacli result")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--local", action="store_true", help="Use local wacli defaults")
    parser.add_argument("--store")
    parser.add_argument("--wacli")
    parser.add_argument("--allow-writes", action="store_true")
    args = parser.parse_args()
    # The restricted SSH entry point accepts only the optional write flag.
    # Preserve its fixed locations independently of local PATH and XDG settings.
    store = args.store or (local_store() if args.local else "~/.local/state/wacli")
    wacli = args.wacli or ("wacli" if args.local else "~/.local/bin/wacli")
    server = Server(store, wacli, args.allow_writes, local=args.local)
    try:
        serve(server, sys.stdin.buffer, sys.stdout.buffer)
    except BrokenPipeError:
        # Avoid a second exception while Python flushes the disconnected SSH pipe.
        os.dup2(os.open(os.devnull, os.O_WRONLY), sys.stdout.fileno())


if __name__ == "__main__":
    main()
