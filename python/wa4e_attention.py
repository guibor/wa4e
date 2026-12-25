"""Bounded, local-only attention evidence from the wa4e message cache."""
# SPDX-License-Identifier: MIT

import hashlib
import json


def _digest(mid):
    return hashlib.sha256(mid.encode()).hexdigest()


def _original(db, jid, digest, sent):
    """Resolve a watched message within its second, including tie order."""
    for row in db.execute("""
        SELECT id,row_order,data FROM messages
        WHERE jid=? AND ts=? ORDER BY row_order,id LIMIT 64
    """, (jid, sent)):
        if _digest(row["id"]) == digest and json.loads(row["data"]).get("from_me"):
            return row["row_order"], row["id"]
    return None


def _evidence(db, jid, group, digest, sent, since):
    out = {"jid": jid}
    original = _original(db, jid, digest, sent) if digest else None
    pending = True
    # Use the existing message_page index. Neither whole bodies nor sender
    # labels need to cross the local process boundary.
    for row in db.execute("""
        SELECT ts,row_order,id,data,substr(text,1,512) AS body FROM messages
        WHERE jid=? AND ts>=? ORDER BY ts DESC,row_order DESC,id DESC LIMIT 64
    """, (jid, min(since, sent) if digest else since)):
        message = json.loads(row["data"])
        if message.get("is_reaction") or not (row["body"].strip() or message.get("media_type")):
            continue
        ts, mine, quote = row["ts"], message.get("from_me"), message.get("quoted_id")
        if digest and not mine and (ts > sent or
                                   (ts == sent and original and
                                    (row["row_order"], row["id"]) > original)):
            # An unquoted DM can answer a question. In a group only an
            # explicit reply to the watched message is sufficient.
            if (_digest(quote) == digest if quote else not group):
                out["answered"] = digest
        if pending and ts >= since:
            if mine:
                pending = False
            elif not group:
                out["needs"] = ts
                pending = False
            elif quote:
                parent = db.execute("SELECT data FROM messages WHERE jid=? AND id=?",
                                    (jid, quote)).fetchone()
                if parent and json.loads(parent["data"]).get("from_me"):
                    out["needs"] = ts
                    pending = False
        if not pending and (not digest or "answered" in out):
            break
    return out


def attention_rows(db, params):
    """Return compact evidence for recently active or explicitly watched chats."""
    with db:
        db.execute("BEGIN")
        rows = (_evidence(db, *chat, params["since"]) for chat in params["chats"])
        return [row for row in rows if "needs" in row or "answered" in row]
