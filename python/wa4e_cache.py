"""Local wa4e cache. Use one Cache per thread, with a single sync writer.

A sync batch, including the initial snapshot, is one SQLite WAL transaction.
A reader sees the previous committed generation until the writer publishes
both data and the next checkpoint. An interrupted batch can be replayed.
"""
# SPDX-License-Identifier: MIT

import hashlib
import json
import os
from pathlib import Path
import sqlite3
import stat
import time


_SCHEMA = """
CREATE TABLE IF NOT EXISTS state (
    singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
    store_id TEXT NOT NULL, checkpoint INTEGER NOT NULL, headers_hash TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS chats (jid TEXT PRIMARY KEY, data TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS messages (
    seq INTEGER PRIMARY KEY,
    jid TEXT NOT NULL, id TEXT NOT NULL, ts INTEGER NOT NULL,
    row_order INTEGER NOT NULL, text TEXT NOT NULL, data TEXT NOT NULL,
    UNIQUE(jid, id)
);
CREATE INDEX IF NOT EXISTS message_page ON messages(jid, ts, row_order, id);
CREATE TABLE IF NOT EXISTS media (
    jid TEXT NOT NULL, id TEXT NOT NULL, ext TEXT NOT NULL, PRIMARY KEY(jid, id)
);
"""

# The trigram tokenizer supports literal substrings *within* English or Hebrew
# words. Quoting MATCH input keeps punctuation and FTS operators literal.
# Execute each trigger separately. sqlite3.executescript would commit a
# snapshot prematurely if called during the final index rebuild.
_FTS = ("""
CREATE TRIGGER IF NOT EXISTS msg_ai AFTER INSERT ON messages BEGIN
    INSERT INTO msg_fts(rowid,text) VALUES (new.seq,new.text);
END;
""", """
CREATE TRIGGER IF NOT EXISTS msg_ad AFTER DELETE ON messages BEGIN
    INSERT INTO msg_fts(msg_fts,rowid,text) VALUES ('delete',old.seq,old.text);
END;
""", """
CREATE TRIGGER IF NOT EXISTS msg_au AFTER UPDATE OF text ON messages
WHEN old.text != new.text BEGIN
    INSERT INTO msg_fts(msg_fts,rowid,text) VALUES ('delete',old.seq,old.text);
    INSERT INTO msg_fts(rowid,text) VALUES (new.seq,new.text);
END;
""")

_UPSERT = """
INSERT INTO messages(jid,id,ts,row_order,text,data) VALUES (?,?,?,?,?,?)
ON CONFLICT(jid,id) DO UPDATE SET
    ts=excluded.ts,row_order=excluded.row_order,text=excluded.text,data=excluded.data
WHERE (messages.ts,messages.row_order,messages.text,messages.data)
   != (excluded.ts,excluded.row_order,excluded.text,excluded.data)
"""

_MEDIA_EXTENSIONS = frozenset(
    "jpg jpeg png gif webp heic mp4 mov webm mkv 3gp mp3 ogg opus m4a aac wav "
    "pdf txt md csv json doc docx xls xlsx ppt pptx odt ods odp zip vcf ics bin".split()
)


def _directory(path):
    path.mkdir(parents=True, exist_ok=True, mode=0o700)
    info = path.lstat()
    if (not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid()
            or info.st_mode & 0o077):
        raise PermissionError("Use a dedicated private cache directory (mode 0700)")


def _identifier(value):
    if not isinstance(value, str) or not value or "\0" in value:
        raise ValueError("Missing or invalid cache identifier")
    return value


def _digest(value):
    return hashlib.sha256(_identifier(value).encode()).hexdigest()


def _json(value):
    return json.dumps(value, ensure_ascii=False, separators=(",", ":"))


class Cache:
    def __init__(self, directory):
        self.directory = Path(directory).expanduser().absolute()
        _directory(self.directory)
        path = self.directory / "wa4e.sqlite3"
        fd = os.open(path, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
        try:
            info = os.fstat(fd)
            if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid()
                    or info.st_mode & 0o077 or info.st_nlink != 1):
                raise PermissionError("Expected a private wa4e database (mode 0600)")
        finally:
            os.close(fd)
        self.db = sqlite3.connect(path, isolation_level=None, timeout=3)
        self.db.row_factory = sqlite3.Row
        self._active = False
        try:
            if self.db.execute("PRAGMA journal_mode = WAL").fetchone()[0] != "wal":
                raise RuntimeError("The wa4e cache requires local SQLite WAL support")
            self.db.execute("PRAGMA temp_store = MEMORY")
            version = self.db.execute("PRAGMA user_version").fetchone()[0]
            if version == 0:
                self.db.executescript(_SCHEMA)
                try:
                    self.db.execute("""
                        CREATE VIRTUAL TABLE IF NOT EXISTS msg_fts USING fts5(
                            text, tokenize='trigram', content='messages', content_rowid='seq')
                    """)
                except sqlite3.OperationalError as exc:
                    if not any(s in str(exc) for s in ("no such tokenizer", "no such module")):
                        raise
                else:
                    for trigger in _FTS:
                        self.db.execute(trigger)
                self.db.execute("PRAGMA user_version = 1")
            elif version != 1:
                raise ValueError("Unsupported wa4e cache format")
            self.db.execute("""CREATE TABLE IF NOT EXISTS activity (
                singleton INTEGER PRIMARY KEY CHECK (singleton = 1), updated_at INTEGER NOT NULL)""")
            # Additive migration: v1 readers can still use this cache. Keep
            # receipts separate from archive rows replaced by a full sync.
            self.db.execute("""CREATE TABLE IF NOT EXISTS sends (
                attempt_id TEXT PRIMARY KEY, jid TEXT NOT NULL, digest TEXT NOT NULL,
                reply_to TEXT, image_digest TEXT, started INTEGER NOT NULL,
                watermark INTEGER NOT NULL, status TEXT NOT NULL, id TEXT, error TEXT)""")
            self.db.execute("""CREATE INDEX IF NOT EXISTS pending_sends
                               ON sends(started) WHERE status='pending'""")
            # Make the pre-send watermark a single index lookup on existing
            # archives as well as newly created ones.
            self.db.execute("CREATE INDEX IF NOT EXISTS archive_order ON messages(row_order)")
            self._fts = bool(self.db.execute(
                "SELECT 1 FROM sqlite_master WHERE name='msg_fts'").fetchone())
        except BaseException:
            self.db.close()
            raise

    def close(self):
        self.db.close()  # Uncommitted writes are rolled back on close.

    def state(self):
        row = self.db.execute("SELECT store_id, checkpoint, headers_hash FROM state").fetchone()
        return dict(row) if row else dict(store_id=None, checkpoint=None, headers_hash=None)

    def last_update(self):
        """Unix time of the last published change, independent of idle sync polls."""
        row = self.db.execute("SELECT updated_at FROM activity").fetchone()
        return row[0] if row else None

    def send_watermark(self):
        """Largest archive row known just before dispatch, independent of local seq."""
        return self.db.execute("SELECT coalesce(max(row_order),0) FROM messages").fetchone()[0]

    def start_send(self, attempt, jid, digest, reply_to, image_digest):
        """Commit the intent before sending any bytes. The cache is account-bound."""
        if self._active or not self.state()["store_id"]:
            raise RuntimeError("Send requires a committed archive")
        return self.db.execute("""
            INSERT INTO sends(attempt_id,jid,digest,reply_to,image_digest,started,watermark,status)
            VALUES (?,?,?,?,?,?,?,'pending') ON CONFLICT(attempt_id) DO NOTHING
        """, (attempt, _identifier(jid), digest, reply_to, image_digest,
              int(time.time()), self.send_watermark())).rowcount == 1

    def finish_send(self, attempt, *, mid=None, error=None):
        """Only a positive receipt or an explicit refusal can retire a check."""
        if self._active or bool(mid) == bool(error):
            raise ValueError("Invalid send outcome")
        self.db.execute("""UPDATE sends SET status=?,id=?,error=?
                           WHERE attempt_id=? AND status='pending'""",
                        ("sent" if mid else "failed", mid, error, attempt))

    def receipt(self, attempt, jid):
        row = self.db.execute("SELECT * FROM sends WHERE attempt_id=? AND jid=?",
                              (_identifier(attempt), _identifier(jid))).fetchone()
        return (dict(row) if row else
                {"attempt_id": attempt, "jid": jid, "status": "unknown"})

    def sends(self, pending=False, offset=0):
        """Page the journal without materializing years of receipts on every poll."""
        query = "SELECT * FROM sends"
        if pending:
            query += " WHERE status='pending'"
        return [dict(r) for r in self.db.execute(
            query + " ORDER BY started DESC,rowid DESC LIMIT 128 OFFSET ?", (offset,))]

    def sent_copy(self, receipt):
        """Never infer two attempts from the same copy, even after a retry."""
        if receipt["image_digest"]:
            return None  # A caption does not identify the uploaded bytes.
        start = receipt["started"]
        hit = self.sent_match(receipt["jid"], receipt["digest"], receipt["reply_to"],
                              start, start + 70, receipt["watermark"])
        if hit and not self.db.execute("""
                SELECT 1 FROM sends WHERE jid=:jid AND attempt_id!=:attempt_id AND
                  (id=:mid OR (status='pending' AND image_digest IS NULL
                   AND digest=:digest AND reply_to IS :reply_to
                   AND :ts BETWEEN started AND started+70)) LIMIT 1
                """, dict(receipt, mid=hit["id"], ts=hit["ts"])).fetchone():
            return hit
        return None

    def sent_match(self, jid, digest, reply_to, since, until, after=None):
        """Find an outgoing text copy. Automatic checks require one unique new row.

        Without a dispatch watermark this is only a candidate for manual review.
        Never return message contents or a recipient other than the requested one.
        """
        match = None
        for row in self.db.execute("""
                SELECT id,ts,row_order,text,data FROM messages
                WHERE jid=? AND ts BETWEEN ? AND ? ORDER BY ts DESC,row_order DESC,id DESC
                """, (_identifier(jid), since, until)):
            if after is not None and row["row_order"] <= after:
                continue
            if hashlib.sha256(row["text"].encode()).hexdigest() != digest:
                continue
            info = json.loads(row["data"])
            if (info.get("from_me") is not True or info.get("media_type")
                    or info.get("edited") or info.get("is_reaction")
                    or info.get("quoted_id") != reply_to):
                continue
            if match is not None:
                return None
            match = {"jid": jid, "id": row["id"], "ts": row["ts"]}
            if after is None:
                break
        return match

    def begin(self, store_id, full):
        """Start staging changes. A cache is permanently bound to one archive."""
        _identifier(store_id)
        if self._active:
            raise RuntimeError("Already staging a sync")
        self.db.execute("BEGIN IMMEDIATE")
        try:
            previous = self.state()
            if previous["store_id"] not in (store_id, None):
                raise ValueError("Archive changed. Use a separate wa4e cache directory")
            if not full and previous["store_id"] is None:
                raise ValueError("An initial snapshot is required")
            self._previous = previous
            self._store_id = store_id
            self._full = bool(full)
            self._headers = False
            self._changed = set()
            if self._full:
                # Do one FTS rebuild for a full import. WAL readers still
                # see the entire previous generation, including its index.
                if self._fts:
                    for trigger in ("msg_ai", "msg_ad", "msg_au"):
                        self.db.execute("DROP TRIGGER IF EXISTS " + trigger)
                self.db.execute("DELETE FROM messages")
                self.db.execute("DELETE FROM chats")
            self._active = True
        except BaseException:
            self.rollback()
            raise

    def rollback(self):
        self.db.rollback()
        self._active = False

    def _message(self, raw):
        item = dict(raw)
        jid = _identifier(item.pop("chat_jid"))
        mid = _identifier(item.pop("id"))
        ts = int(item.pop("ts"))
        order = int(item.pop("row_order", 0))
        body = item.pop("text", "") or ""
        if not isinstance(body, str):
            raise ValueError("Invalid message text")
        # Download state is local. Quotes are resolved on read so that edits
        # and removals do not leave a stale copy of the original in a reply.
        for key in ("cached", "quoted_text", "quoted_sender", "quoted_media_type", "quoted_filename"):
            item.pop(key, None)
        self._changed.add(jid)
        return jid, mid, ts, order, body, _json(item)

    def apply(self, part):
        """Stage a batch of complete headers, message upserts or removals."""
        if not self._active:
            raise RuntimeError("No active sync")
        try:
            if "chats" in part:
                self.db.execute("DELETE FROM chats")
                self.db.executemany("INSERT INTO chats(jid,data) VALUES (?,?)",
                                    ((_identifier(c["jid"]), _json(c)) for c in part["chats"]))
                self._headers = True
            if "chat_updates" in part or "chat_deletes" in part:
                if self._full:
                    raise ValueError("A snapshot requires a complete chat list")
                self.db.executemany("DELETE FROM chats WHERE jid=?",
                                    ((_identifier(jid),) for jid in part.get("chat_deletes", ())))
                self.db.executemany("INSERT OR REPLACE INTO chats(jid,data) VALUES (?,?)",
                                    ((_identifier(c["jid"]), _json(c)) for c in part.get("chat_updates", ())))
                self._headers = True
            for jid, mid in part.get("deletes", ()):
                key = _identifier(jid), _identifier(mid)
                self.db.execute("DELETE FROM messages WHERE jid=? AND id=?", key)
                self.db.execute("DELETE FROM media WHERE jid=? AND id=?", key)
                self._changed.add(jid)
            self.db.executemany(_UPSERT, map(self._message, part.get("messages", ())))
        except BaseException:
            self.rollback()
            raise

    def finish(self, result):
        """Publish the staged view and return changed chat IDs, or None for a snapshot."""
        if not self._active:
            raise RuntimeError("No active sync")
        try:
            if result["store_id"] != self._store_id or result["full"] != self._full:
                raise ValueError("Sync identity changed during the batch")
            checkpoint = result["checkpoint"]
            old = self._previous["checkpoint"]
            if type(checkpoint) is not int or checkpoint < 0:
                raise ValueError("Invalid sync checkpoint")
            rewound = old is not None and checkpoint < old
            if rewound and not self._full:
                raise ValueError("Invalid or out-of-order sync checkpoint")
            header_hash = _identifier(result["headers_hash"])
            if not self._headers and (self._full or header_hash != self._previous["headers_hash"]):
                raise ValueError("Missing chat snapshot")
            if self._full and self._fts:
                self.db.execute("INSERT INTO msg_fts(msg_fts) VALUES ('rebuild')")
                for trigger in _FTS:
                    self.db.execute(trigger)
            if rewound:
                # A restored server archive can have the same identity but an
                # earlier journal. Old attachment references may be invalid.
                self.db.execute("DELETE FROM media")
            elif self._full:
                self.db.execute("""DELETE FROM media WHERE NOT EXISTS
                    (SELECT 1 FROM messages m WHERE m.jid=media.jid AND m.id=media.id)""")
            if self._full or old != checkpoint or header_hash != self._previous["headers_hash"]:
                self.db.execute("INSERT OR REPLACE INTO state VALUES (1,?,?,?)",
                                (self._store_id, checkpoint, header_hash))
                if self._full or self._headers or self._changed:
                    self.db.execute("INSERT OR REPLACE INTO activity VALUES (1,?)", (int(time.time()),))
            self.db.commit()
            self._active = False
            return None if self._full else self._changed
        except BaseException:
            self.rollback()
            raise

    def chat(self, jid):
        """Return a single current header, or None for a removed conversation."""
        return next(self._chats(_identifier(jid)), None)

    def chats(self):
        """Return ordered conversation rows. Derive missing previews locally."""
        return sorted(self._chats(), key=lambda c:
                      (not c.get("pinned"), -(c.get("last_ts") or 0), c["jid"]))

    def _chats(self, jid=None):
        query = """
            SELECT c.data,m.ts,m.id,m.data AS metadata,substr(m.text,1,512) AS preview
            FROM chats c
            LEFT JOIN messages m ON m.seq=(
                SELECT seq FROM messages WHERE jid=c.jid
                ORDER BY ts DESC,row_order DESC,id DESC LIMIT 1)
        """
        rows = (self.db.execute(query + " WHERE c.jid=?", (jid,)) if jid
                else self.db.execute(query))
        for row in rows:
            chat = json.loads(row["data"])
            if row["ts"] is not None:
                chat["last_ts"] = max(chat.get("last_ts") or 0, row["ts"])
                # Use the same visible row for the preview and media reference.
                # A deletion can reveal an older photo at the same timestamp.
                chat["last_id"] = row["id"]
                media_type = json.loads(row["metadata"]).get("media_type")
                if media_type:
                    chat["last_media_type"] = media_type
                    chat["last_text"] = row["preview"] or f"[{media_type}]"
                elif row["preview"] or "last_text" not in chat:
                    chat["last_text"] = row["preview"]
            yield chat

    def messages(self, jid, limit=60, before_id=None, through_id=None, after_id=None):
        """Read a chronological page before, through, or immediately after a message."""
        if self.db.in_transaction:
            return self._page(jid, limit, before_id, through_id, after_id)
        # Hold one read snapshot across both the message and quote queries.
        with self.db:
            self.db.execute("BEGIN")
            return self._page(jid, limit, before_id, through_id, after_id)

    def _page(self, jid, limit, before_id, through_id, after_id):
        if sum(map(bool, (before_id, through_id, after_id))) > 1:
            raise ValueError("Use only one page cursor")
        order = "ASC" if after_id else "DESC"
        params = [jid]
        cutoff = ""
        if before_id or through_id or after_id:
            op = ">" if after_id else ("<" if before_id else "<=")
            cutoff = f"""AND (m.ts,m.row_order,m.id) {op}
                (SELECT ts,row_order,id FROM messages WHERE jid=? AND id=?)"""
            params.extend([jid, before_id or through_id or after_id])
        params.append(max(1, int(limit)))
        rows = self.db.execute(f"""
            SELECT m.id,m.ts,m.text,m.data,media.ext FROM messages m
            LEFT JOIN media ON media.jid=m.jid AND media.id=m.id
            WHERE m.jid=? {cutoff}
            ORDER BY m.ts {order},m.row_order {order},m.id {order} LIMIT ?
        """, params)
        out = []
        for row in rows:
            msg = json.loads(row["data"])
            msg.update(id=row["id"], chat_jid=jid, ts=row["ts"], text=row["text"])
            if row["ext"] and self._checked_media(jid, row["id"], row["ext"]):
                msg["cached"] = True
            quoted_id = msg.get("quoted_id")
            if quoted_id:
                q = self.db.execute("SELECT text,data FROM messages WHERE jid=? AND id=?",
                                    (jid, quoted_id)).fetchone()
                if q:
                    original = json.loads(q["data"])
                    msg["quoted_text"] = q["text"]
                    msg["quoted_sender"] = ("me" if original.get("from_me")
                                            else original.get("sender_name", ""))
                    for key in ("media_type", "filename"):
                        if original.get(key):
                            msg["quoted_" + key] = original[key]
            out.append(msg)
        if not after_id:
            out.reverse()
        return out

    def search(self, query):
        """Search literal text locally, newest first. Keep result excerpts bounded."""
        query = query.strip()
        if not query or "\0" in query:
            raise ValueError("Enter message text to search for")
        indexed = self._fts and len(query) >= 3
        if indexed:
            source = "msg_fts JOIN messages m ON m.seq=msg_fts.rowid"
            predicate = "msg_fts MATCH ?"
            term = '"' + query.replace('"', '""') + '"'
        else:
            source = "messages m"
            predicate = "instr(lower(m.text), lower(?))>0"
            term = query
        rows = self.db.execute(f"""
            SELECT m.id,m.jid,m.ts,m.data,
                   substr(m.text,max(1,instr(lower(m.text),lower(?))-32),160) AS excerpt
            FROM {source} WHERE {predicate} ORDER BY m.ts DESC,m.row_order DESC,m.id DESC LIMIT 100
        """, (query, term))
        hits = []
        for row in rows:
            meta = json.loads(row["data"])
            hits.append(dict(id=row["id"], chat_jid=row["jid"], ts=row["ts"],
                             text=row["excerpt"], sender_name=meta.get("sender_name", ""),
                             from_me=bool(meta.get("from_me"))))
        return hits

    def media_path(self, jid, msg_id, filename):
        """Allocate a private destination independent of untrusted remote filenames."""
        folder = self.directory / "media"
        _directory(folder)
        folder = folder / _digest(jid)
        _directory(folder)
        ext = Path(filename or "").suffix[1:].lower()
        if ext not in _MEDIA_EXTENSIONS:
            ext = "bin"
        path = folder / f"{_digest(msg_id)}.{ext}"
        if path.is_symlink():
            raise PermissionError("Unsafe media destination")
        return path

    def _checked_media(self, jid, msg_id, ext):
        if ext not in _MEDIA_EXTENSIONS:
            return None
        folder = self.directory / "media"
        subdir = folder / _digest(jid)
        path = subdir / f"{_digest(msg_id)}.{ext}"
        if folder.is_symlink() or subdir.is_symlink() or path.is_symlink():
            return None
        try:
            info = path.lstat()
        except FileNotFoundError:
            return None
        if stat.S_ISREG(info.st_mode) and info.st_uid == os.getuid() and info.st_nlink == 1:
            return path
        return None

    def cached_path(self, jid, msg_id):
        row = self.db.execute("SELECT ext FROM media WHERE jid=? AND id=?", (jid, msg_id)).fetchone()
        return self._checked_media(jid, msg_id, row["ext"]) if row else None

    def set_cached(self, jid, msg_id, path):
        path = Path(path)
        ext = path.suffix[1:].lower()
        if not ext or self._checked_media(jid, msg_id, ext) != path:
            raise ValueError("Invalid local media path")
        if not self.db.execute("SELECT 1 FROM messages WHERE jid=? AND id=?", (jid, msg_id)).fetchone():
            raise ValueError("Message is no longer in this cache")
        self.db.execute("INSERT OR REPLACE INTO media VALUES (?,?,?)", (jid, msg_id, ext))
