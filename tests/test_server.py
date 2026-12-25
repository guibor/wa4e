"""Offline tests for the stdio adapter. SPDX-License-Identifier: MIT"""

import base64
import hashlib
import io
import json
from pathlib import Path
import socket
import sqlite3
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "python"))
from wa4e_server import MAX_MEDIA, RequestError, Server, encode, serve  # noqa: E402


# Minimal v0.26.1 fixture. No credentials, personal account, or WhatsApp session.
SCHEMA = """
CREATE TABLE retrieval_state(id INTEGER PRIMARY KEY, store_id TEXT);
CREATE TABLE change_state(id INTEGER PRIMARY KEY, floor INTEGER);
CREATE TABLE message_changes(sequence INTEGER PRIMARY KEY, chat_jid TEXT, msg_id TEXT,
                             new_chat_jid TEXT, new_msg_id TEXT);
CREATE TABLE chats(jid TEXT PRIMARY KEY, name TEXT, kind TEXT, archived INTEGER DEFAULT 0,
                   pinned INTEGER DEFAULT 0, unread INTEGER DEFAULT 0,
                   unread_count INTEGER DEFAULT 0, last_message_ts INTEGER);
CREATE TABLE contacts(jid TEXT PRIMARY KEY, full_name TEXT, push_name TEXT, business_name TEXT);
CREATE TABLE contact_aliases(jid TEXT PRIMARY KEY, alias TEXT);
CREATE TABLE groups(jid TEXT PRIMARY KEY, name TEXT, is_parent INTEGER, linked_parent_jid TEXT,
                    left_at INTEGER);
CREATE TABLE group_participants(group_jid TEXT, user_jid TEXT,
                                PRIMARY KEY(group_jid, user_jid));
CREATE TABLE messages(chat_jid TEXT, msg_id TEXT, ts INTEGER, from_me INTEGER DEFAULT 0,
                      sender_jid TEXT, sender_name TEXT, text TEXT, display_text TEXT,
                      quoted_msg_id TEXT, reaction_to_id TEXT, reaction_emoji TEXT,
                      media_type TEXT, media_caption TEXT, filename TEXT, mime_type TEXT,
                      file_length INTEGER, file_sha256 BLOB, media_key BLOB, edited INTEGER DEFAULT 0,
                      deleted_at INTEGER, payload_purged_at INTEGER, revoked INTEGER DEFAULT 0,
                      deleted_for_me INTEGER DEFAULT 0, UNIQUE(chat_jid,msg_id));
INSERT INTO retrieval_state VALUES(1,'sandbox');
INSERT INTO change_state VALUES(1,0);
INSERT INTO chats(jid,name,kind,unread,last_message_ts)
    VALUES('11@s.whatsapp.net','Alice','dm',1,10),('23@g.us','Group','group',0,10);
INSERT INTO contacts(jid,full_name) VALUES('11@s.whatsapp.net','Alice');
INSERT INTO messages(chat_jid,msg_id,ts,text) VALUES
    ('11@s.whatsapp.net','a',10,'same second'),('11@s.whatsapp.net','b',10,'שלום');
INSERT INTO messages(chat_jid,msg_id,ts,sender_jid,text)
    VALUES('23@g.us','a',10,'11@s.whatsapp.net','same id in a group');
INSERT INTO message_changes(sequence,chat_jid,msg_id) SELECT rowid,chat_jid,msg_id FROM messages;
"""


class RestrictedEntryTests(unittest.TestCase):
    def test_only_known_commands_are_accepted(self):
        entry = Path(__file__).resolve().parents[1] / "wa4e-ssh"
        with tempfile.TemporaryDirectory() as home:
            stub = Path(home) / ".local/bin/wa4e-server"
            stub.parent.mkdir(parents=True)
            stub.write_text("import sys; print(sys.argv[1:])\n")

            def run(command):
                return subprocess.run([str(entry)], capture_output=True, text=True,
                                      env={"HOME": home, "SSH_ORIGINAL_COMMAND": command})

            command = ".local/bin/wa4e-server"
            self.assertEqual(run("hostname").stdout.strip(), socket.gethostname())
            self.assertEqual(run(command).stdout.strip(), "[]")
            self.assertEqual(run(command + " --allow-writes").stdout.strip(), "['--allow-writes']")
            for other in ("", "pwd", command + " --store /tmp", command + " --local",
                          command + " --wacli /tmp/example", command + "; hostname"):
                denied = run(other)
                self.assertNotEqual(denied.returncode, 0)
                self.assertFalse(denied.stdout)


class FakeServer(Server):
    def __init__(self, location):
        super().__init__(location, "/unused/wacli")
        self.account = "10@s.whatsapp.net"
        self.media = b"verified"

    def _command(self, *args, timeout=10):
        if args == ("--version",):
            return b"wacli 0.26.1\n"
        if args[:4] != ("--store", str(self.store), "--read-only", "--json"):
            raise AssertionError("All subprocess calls must be read-only")
        if args[4:] == ("auth", "status"):
            return encode({"success": True, "data": {"authenticated": bool(self.account),
                                                      "linked_jid": self.account}})
        if args[4:6] == ("media", "download"):
            Path(args[-1]).write_bytes(self.media)
            return encode({"success": True, "data": {"downloaded": True,
                         "bytes": len(self.media), "chat": args[7], "id": args[9]}})
        raise AssertionError("Unexpected wacli command")


class ServerTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.db = sqlite3.connect(Path(tmp.name) / "wacli.db")
        self.addCleanup(self.db.close)
        self.db.executescript(SCHEMA)
        self.server = FakeServer(tmp.name)
        self.opts = {}

    def sync(self):
        self.db.commit()
        parts = []
        result = self.server.sync(self.opts, parts.append)
        self.assertEqual(parts[0], {"full": result["full"], "store_id": result["store_id"]})
        self.opts = {name: result[name] for name in ("store_id", "checkpoint", "headers_hash")}
        values = {}
        for part in parts[1:]:
            for key, records in part.items():
                values.setdefault(key, []).extend(records)
        return result, values

    def test_full_then_idle_and_metadata_only(self):
        result, parts = self.sync()
        self.assertTrue(result["full"])
        self.assertFalse(result["writable"])
        self.assertEqual(result["checkpoint"], 3)
        self.assertEqual([m["row_order"] for m in parts["messages"]], [1, 2, 3])
        chat = next(c for c in parts["chats"] if not c["is_group"])
        self.assertEqual((chat["last_text"], chat["unread"]), ("שלום", 1))
        self.assertEqual(self.sync()[1], {})
        self.db.execute("UPDATE chats SET unread=0,archived=1 WHERE kind='dm'")
        again, updates = self.sync()
        self.assertFalse(again["full"])
        self.assertEqual(again["checkpoint"], 3)
        self.assertEqual(len(updates["chat_updates"]), 1)
        self.assertTrue(updates["chat_updates"][0]["archived"])
        self.assertFalse(updates["chat_updates"][0]["unread"])
        self.assertNotIn("messages", updates)
        self.db.execute("DELETE FROM chats WHERE kind='dm'")
        self.assertEqual(self.sync()[1]["chat_deletes"], ["11@s.whatsapp.net"])

    def test_group_sizes_are_private_and_update_without_message_changes(self):
        self.db.executescript("""
            INSERT INTO chats(jid,kind) VALUES
                ('24@g.us','unknown'),('25@g.us','group'),('26@g.us','group');
            INSERT INTO groups(jid,left_at) VALUES
                ('23@g.us',NULL),('25@g.us',NULL),('26@g.us',100);
            INSERT INTO group_participants VALUES ('26@g.us','former-member');
        """)
        self.db.executemany("INSERT INTO group_participants VALUES ('23@g.us',?)",
                            [(f"private-member-{n}",) for n in range(10)])
        result, parts = self.sync()
        chats = {c["jid"]: c for c in parts["chats"]}
        self.assertEqual(chats["23@g.us"]["group_size"], 10)
        self.assertNotIn("private-member", json.dumps(parts))
        self.assertFalse(chats["11@s.whatsapp.net"]["is_group"])
        self.assertIsNone(chats["11@s.whatsapp.net"]["group_size"])
        for jid in ("24@g.us", "25@g.us", "26@g.us"):
            self.assertTrue(chats[jid]["is_group"])
            self.assertIsNone(chats[jid]["group_size"])
        self.db.execute("INSERT INTO group_participants VALUES ('23@g.us','another')")
        again, patch = self.sync()
        self.assertEqual(result["checkpoint"], again["checkpoint"])
        self.assertNotEqual(result["headers_hash"], again["headers_hash"])
        self.assertEqual([c["group_size"] for c in patch["chat_updates"]], [11])
        self.assertNotIn("messages", patch)
        self.db.execute("DELETE FROM group_participants WHERE group_jid='23@g.us'")
        self.assertIsNone(self.sync()[1]["chat_updates"][0]["group_size"])
        self.assertEqual(self.sync()[1], {})

    def test_community_parents_members_and_metadata_only_changes(self):
        self.db.executescript("""
            INSERT INTO chats(jid,name,kind) VALUES
                ('24@g.us','Club','group'),('25@g.us','Topic','group'),
                ('26@g.us','Announcements','group');
            INSERT INTO groups(jid,name,is_parent,linked_parent_jid) VALUES
                ('23@g.us','Group',0,''),('24@g.us','Club',1,NULL),
                ('25@g.us','Topic',0,'24@g.us'),('26@g.us','Announcements',0,'99@g.us');
        """)
        _, parts = self.sync()
        chats = {c["jid"]: c for c in parts["chats"]}
        for jid in ("11@s.whatsapp.net", "23@g.us"):
            self.assertIs(chats[jid]["is_community"], False)
        for jid in ("24@g.us", "25@g.us"):
            self.assertIs(chats[jid]["is_community"], True)
            self.assertEqual(chats[jid]["community_name"], "Club")
        self.assertIs(chats["26@g.us"]["is_community"], True)
        self.assertEqual(chats["26@g.us"]["community_name"], "")
        self.db.execute("UPDATE groups SET name='Society' WHERE is_parent")
        _, changes = self.sync()
        updates = changes["chat_updates"]
        self.assertEqual({c["jid"] for c in updates}, {"24@g.us", "25@g.us"})
        self.assertTrue(all(c["community_name"] == "Society" for c in updates))
        self.assertNotIn("messages", changes)
        self.db.execute("UPDATE groups SET linked_parent_jid=NULL WHERE jid='25@g.us'")
        self.assertIs(self.sync()[1]["chat_updates"][0]["is_community"], False)
        self.assertEqual(self.sync()[1], {})

    def test_edits_moves_tombstones_and_expired_checkpoint(self):
        self.sync()
        self.db.executescript("""
            UPDATE messages SET chat_jid='23@g.us',msg_id='c' WHERE rowid=1;
            UPDATE messages SET text='edited',edited=1 WHERE rowid=3;
            UPDATE messages SET revoked=1 WHERE rowid=2;
            INSERT INTO message_changes VALUES
                (4,'11@s.whatsapp.net','a','23@g.us','c'),
                (5,'23@g.us','a',NULL,NULL),(6,'23@g.us','a',NULL,NULL),
                (7,'11@s.whatsapp.net','b',NULL,NULL);
        """)
        _, data = self.sync()
        self.assertEqual(data["deletes"], [["11@s.whatsapp.net", "a"], ["11@s.whatsapp.net", "b"]])
        self.assertEqual({m["id"]: m["text"] for m in data["messages"]},
                         {"a": "edited", "c": "same second"})
        self.assertNotIn("שלום", str(data))
        self.db.executescript("""
            UPDATE change_state SET floor=8;
            DELETE FROM message_changes;
            UPDATE messages SET deleted_for_me=1 WHERE rowid=3;
        """)
        result, data = self.sync()
        self.assertTrue(result["full"])
        self.assertEqual(result["checkpoint"], 8)
        self.assertEqual([m["id"] for m in data["messages"]], ["c"])
        self.assertNotIn("edited", [m["text"] for m in data["messages"]])

    def test_quoted_content_is_a_reference_and_secrets_stay_local(self):
        self.db.execute("""UPDATE messages SET media_key='sensitive',text=NULL,
                         display_text='private old text',reaction_to_id='a',
                         reaction_emoji='👍' WHERE rowid=2""")
        _, data = self.sync()
        self.assertNotIn("sensitive", str(data))
        self.assertNotIn("private old text", str(data))
        self.assertEqual(data["messages"][1]["quoted_id"], "a")
        self.assertEqual(data["messages"][1]["text"], "👍")
        self.assertIs(data["messages"][1]["is_reaction"], True)
        self.assertNotIn("is_reaction", data["messages"][0])

    def test_delta_empty_move_fields_do_not_delete_an_empty_identifier(self):
        self.sync()
        self.db.execute("INSERT INTO message_changes VALUES(4,'11@s.whatsapp.net','a','','')")
        self.db.commit()
        _, data = self.sync()
        self.assertNotIn("deletes", data)
        self.assertEqual([row["id"] for row in data["messages"]], ["a"])

    def test_full_sync_rolls_over_and_closes_on_interruption(self):
        original = tempfile.SpooledTemporaryFile
        streams = []

        def capture(*args, **kwargs):
            streams.append(original(*args, **kwargs))
            return streams[-1]

        with patch("wa4e_server.SYNC_MEMORY_BYTES", 1), \
             patch("wa4e_server.SYNC_BATCH_BYTES", 1), \
             patch("wa4e_server.tempfile.SpooledTemporaryFile", capture):
            parts = []
            self.server.sync({}, parts.append)
            pages = [part["messages"] for part in parts if "messages" in part]
            self.assertEqual([len(page) for page in pages], [1, 1, 1])
            self.assertEqual([page[0]["row_order"] for page in pages], [1, 2, 3])
            self.assertTrue(streams[0]._rolled)
            self.assertTrue(streams[0].closed)

            def interrupt(part):
                if "messages" in part:
                    raise BrokenPipeError()

            with self.assertRaises(BrokenPipeError):
                self.server.sync({}, interrupt)
            self.assertTrue(streams[1].closed)

    def test_no_snapshot_lock_during_emission(self):
        self.db.execute("PRAGMA busy_timeout=10")

        def emit(part):
            if "store_id" in part:
                self.db.execute("UPDATE chats SET archived=1")
                self.db.commit()
            if "chats" in part:
                self.assertTrue(all(not c["archived"] for c in part["chats"]))

        self.server.sync({}, emit)

    def test_store_or_link_change_denies_reads_before_streaming(self):
        self.sync()
        emitted = []
        self.server.account = "22@s.whatsapp.net"
        with self.assertRaisesRegex(RequestError, "Store identity changed"):
            self.server.sync(self.opts, emitted.append)
        with self.assertRaisesRegex(RequestError, "Store identity changed"):
            self.server.action("contacts.search", {})
        self.server.account = None
        with self.assertRaisesRegex(RequestError, "not paired"):
            self.server.sync({}, emitted.append)
        self.assertEqual(emitted, [])

    def test_read_only_dispatch_and_wire_privacy(self):
        self.sync()
        params = {"jid": "23@g.us", "text": "secret"}
        for method in ("message.send", "message.react", "chat.read", "chat.unread",
                       "chat.mark_batch", "logout", "pair.start", "shell"):
            with self.assertRaises(RequestError):
                self.server.action(method, params)
        choices = self.server.action("contacts.search", {"query": "ali"})
        self.assertEqual(choices, [{"name": "Alice", "jid": "11@s.whatsapp.net"}])
        incoming = io.BytesIO(b"invalid\n" + encode({"id": 7, "method": "message.send",
                                                      "params": params}) + b"\n")
        output = io.BytesIO()
        serve(self.server, incoming, output)
        self.assertNotIn(b"secret", output.getvalue())
        self.assertNotIn(b"23@g.us", output.getvalue())
        self.assertEqual(json.loads(output.getvalue().splitlines()[-1])["id"], 7)

    def test_private_download_checks_bytes_and_extension(self):
        self.sync()
        self.db.execute("""UPDATE messages SET media_type='image', filename='../../photo.exe',
            mime_type='image/jpeg',file_length=8,file_sha256=? WHERE rowid=3""",
                        (hashlib.sha256(b"verified").digest(),))
        self.db.commit()
        params = {"jid": "23@g.us", "id": "a"}
        result = self.server.action("media.download", params)
        self.assertEqual(result["filename"], "photo.jpg")
        self.assertEqual(base64.b64decode(result["data"]), b"verified")
        self.server.media = b"forgery!"
        with self.assertRaisesRegex(RequestError, "verification"):
            self.server.action("media.download", params)
        self.db.execute("UPDATE messages SET file_length=?", (MAX_MEDIA + 1,))
        self.db.commit()
        with self.assertRaisesRegex(RequestError, "25 MiB"):
            self.server.action("media.download", params)

    def test_automatic_previews_are_bounded_and_image_only(self):
        self.sync()
        params = {"jid": "23@g.us", "id": "a", "preview": True}
        with patch.object(self.server, "_read", wraps=self.server._read) as read:
            for kind, mime, size, error in (
                    ("image", "image/jpeg", 4 * 1024 * 1024 + 1, "4 MiB"),
                    ("image", "image/svg+xml", 8, "Unsupported"),
                    ("document", "image/png", 8, "Unsupported"),
                    ("sticker", "image/webp", 8, None)):
                self.db.execute("""UPDATE messages SET media_type=?,mime_type=?,file_length=?,
                                   file_sha256=? WHERE rowid=3""",
                                (kind, mime, size, hashlib.sha256(b"verified").digest()))
                self.db.commit()
                if error:
                    with self.assertRaisesRegex(RequestError, error):
                        self.server.action("media.download", params)
                    self.assertFalse(any(c.args[0] == "media" for c in read.call_args_list))
                else:
                    self.assertEqual(self.server.action("media.download", params)["filename"],
                                     "attachment.webp")
            self.server.action("media.download", {"jid": "23@g.us", "id": "a"})
            self.assertEqual([c.kwargs["timeout"] for c in read.call_args_list
                              if c.args[0] == "media"], [6, 55])

    def test_unconfirmed_group_send_checks_latest_roster_before_delegating(self):
        self.db.execute("INSERT INTO groups(jid) VALUES ('23@g.us')")
        self.db.executemany("INSERT INTO group_participants VALUES ('23@g.us',?)",
                            [(f"member-{n}",) for n in range(10)])
        self.sync()
        self.server.allow_writes = True
        params = {"jid": "23@g.us", "text": "hello", "max_unconfirmed_group_size": 10}
        reaction = {"jid": "23@g.us", "id": "a", "emoji": "👍"}
        guarded = dict(reaction, max_unconfirmed_group_size=10)
        with patch.object(self.server, "_write") as write:
            self.server.action("message.send", params)
            self.server.action("message.react", guarded)
            self.assertEqual(write.call_count, 2)
            for call in write.call_args_list:
                self.assertNotIn("max_unconfirmed_group_size", call.args[0])
            write.reset_mock()
            for invalid in (True, -1, 10.5, "10", None):
                with self.assertRaisesRegex(RequestError, "Invalid group size limit"):
                    self.server.action("message.send", dict(params, max_unconfirmed_group_size=invalid))
            # The local headers still show ten members. An eleventh joined
            # before the send, then the roster became unavailable.
            for sql in ("INSERT INTO group_participants VALUES ('23@g.us','additional')",
                        "DELETE FROM group_participants", "DELETE FROM groups"):
                self.db.execute(sql)
                self.db.commit()
                with self.assertRaisesRegex(RequestError, "Not sent.*Refresh"):
                    self.server.action("message.send", dict(params, reply_to="a"))
                with self.assertRaisesRegex(RequestError, "Not sent.*Refresh"):
                    self.server.action("message.react", guarded)
            write.assert_not_called()
            self.server.action("message.send", dict(params, jid="11@s.whatsapp.net"))
            self.server.action("message.send", {"jid": "23@g.us", "text": "confirmed"})
            self.server.action("message.react", reaction)
            self.assertEqual(write.call_count, 3)

    def test_mark_batch_preflight_before_any_writes(self):
        self.sync()
        mark = dict(jid="11@s.whatsapp.net", read=True)
        other = dict(jid="23@g.us", read=False)
        params = {"marks": [mark, other], "store_id": self.opts["store_id"]}
        with self.assertRaisesRegex(RequestError, "read-only"):
            self.server.action("chat.mark_batch", params)
        self.server.allow_writes = True
        with self.assertRaisesRegex(RequestError, "sync owner"):
            self.server.action("chat.mark_batch", params)
        with patch.object(self.server, "_delegate_id", return_value=(1, 2, 3)), \
                patch.object(self.server, "_write") as write:
            for marks in (None, [], "chat.read", [mark, None], [mark, mark],
                          [mark, dict(other, jid="bad")], [mark, dict(other, read=0)],
                          [mark, dict(other, read="false")], [mark, dict(jid=other["jid"])],
                          [dict(jid=f"{i}@g.us", read=True) for i in range(13)]):
                with self.subTest(marks=marks), self.assertRaises(RequestError):
                    self.server.action("chat.mark_batch", {"marks": marks})
            with self.assertRaisesRegex(RequestError, "Store identity"):
                self.server.action("chat.mark_batch", dict(params, store_id="changed"))
            self.server.account = "22@s.whatsapp.net"
            with self.assertRaisesRegex(RequestError, "Store identity"):
                self.server.action("chat.mark_batch", params)
            write.assert_not_called()

    def test_mark_batch_one_account_check_mixed_actions_and_partial_errors(self):
        self.sync()
        self.server.allow_writes = True
        marks = [dict(jid="11@s.whatsapp.net", read=True, kind="text", message="ignore"),
                 dict(jid="34@g.us", read=True), dict(jid="23@g.us", read=False)]
        with patch.object(self.server, "_delegate_id", return_value=(1, 2, 3)), \
                patch.object(self.server, "_account", wraps=self.server._account) as account, \
                patch.object(self.server, "_write",
                             side_effect=[RequestError("Unconfirmed"), {"ok": True}]) as write:
            result = self.server.action("chat.mark_batch", {"marks": marks})
            account.assert_called_once_with()
            self.assertEqual([call.args[0] for call in write.call_args_list], [
                dict(kind="mark_read", to="11@s.whatsapp.net", read=True),
                dict(kind="mark_read", to="23@g.us", read=False)])
            self.assertEqual(result["results"], [
                dict(jid="11@s.whatsapp.net", error="Unconfirmed"),
                dict(jid="34@g.us", error="Unknown chat"), dict(jid="23@g.us", ok=True)])

    def test_mark_batch_does_not_cross_owner_restart_or_deadline(self):
        self.sync()
        self.server.allow_writes = True
        marks = [dict(jid="11@s.whatsapp.net", read=True), dict(jid="23@g.us", read=False)]
        with patch.object(self.server, "_delegate_id", side_effect=[1, 2, 2]), \
                patch("socket.socket") as connect:
            results = self.server.action("chat.mark_batch", {"marks": marks})["results"]
            self.assertTrue(all("owner changed" in m["error"] for m in results))
            connect.assert_not_called()
        with patch.object(self.server, "_delegate_id", side_effect=[1, 1, 2, 2]), \
                patch("socket.socket") as connect:
            results = self.server.action("chat.mark_batch", {"marks": marks})["results"]
            self.assertTrue(all("owner changed" in m["error"] for m in results))
            connect.return_value.__enter__.return_value.sendall.assert_not_called()
        with patch.object(self.server, "_delegate_id", return_value=(1, 2, 3)), \
                patch("wa4e_server.time.monotonic", side_effect=[0, 1, 51]), \
                patch.object(self.server, "_write") as write:
            results = self.server.action("chat.mark_batch", {"marks": marks})["results"]
            self.assertTrue(results[0]["ok"])
            self.assertIn("expired", results[1]["error"])
            self.assertEqual(write.call_count, 1)
            self.assertEqual(write.call_args.kwargs["timeout"], 49)

    def test_send_distinguishes_pre_dispatch_refusal_from_uncertain_send(self):
        self.sync()
        self.server.allow_writes = True
        params = {"jid": "11@s.whatsapp.net", "text": "hello"}
        with patch.object(self.server, "_delegate_id", return_value=1), \
                patch("socket.socket") as constructor:
            conn = constructor.return_value.__enter__.return_value
            stream = conn.makefile.return_value.__enter__.return_value
            stream.readline.return_value = encode({
                "ok": False, "error": "request timed out in the send queue before dispatch; it was not sent"})
            with self.assertRaisesRegex(RequestError, r"^Not sent\. .*before dispatch"):
                self.server.action("message.send", params)
            with self.assertRaisesRegex(RequestError, r"^Not sent\. Original message unavailable"):
                self.server.action("message.send", dict(params, reply_to="missing"))
            self.assertEqual(conn.sendall.call_count, 1)
            receipt = {"ok": True, "sent": True, "to": params["jid"], "id": "fresh"}
            for reply in ({"ok": False, "error": "failed after dispatch: secret"},
                          dict(receipt, id=True), dict(receipt, id=" "),
                          dict(receipt, sent="false"), dict(receipt, ok=1)):
                stream.readline.return_value = encode(reply)
                with self.assertRaisesRegex(RequestError, "^Operation unconfirmed") as err:
                    self.server.action("message.send", params)
                self.assertNotIn("secret", str(err.exception))
            self.assertEqual(conn.sendall.call_count, 6)

    def test_normalized_receipt_requires_new_exact_outbound_in_original_chat(self):
        self.sync()
        self.server.allow_writes = True
        jid = "11@s.whatsapp.net"
        params = {"jid": jid, "text": "hello שלום", "reply_to": "a"}
        receipt = {"ok": True, "sent": True, "to": "99@lid", "id": "new"}

        def archive_reply(**overrides):
            values = dict(chat_jid=jid, msg_id="new", from_me=1,
                          text=params["text"], quoted_msg_id="a")
            values.update(overrides)
            self.db.execute("""INSERT INTO messages(chat_jid,msg_id,ts,from_me,text,quoted_msg_id)
                                VALUES(:chat_jid,:msg_id,20,:from_me,:text,:quoted_msg_id)""", values)
            self.db.commit()
            return encode(receipt)

        with patch.object(self.server, "_delegate_id", return_value=1), \
                patch("socket.socket") as constructor:
            conn = constructor.return_value.__enter__.return_value
            stream = conn.makefile.return_value.__enter__.return_value
            for values in (dict(chat_jid="99@lid"), dict(chat_jid="99@s.whatsapp.net"),
                           dict(from_me=0), dict(quoted_msg_id="b"),
                           dict(msg_id="other"), dict(text="different")):
                stream.readline.side_effect = lambda _limit: archive_reply(**values)
                with self.assertRaisesRegex(RequestError, "^Operation unconfirmed"):
                    self.server.action("message.send", params)
                self.db.execute("DELETE FROM messages WHERE ts=20")
                self.db.commit()
            stream.readline.side_effect = lambda _limit: archive_reply()
            self.assertEqual(self.server.action("message.send", params),
                             {"id": "new", "chat_jid": jid, "sent": True})
            # A repeated, stale acknowledgement must not reuse the same row.
            stream.readline.side_effect = None
            stream.readline.return_value = encode(receipt)
            with self.assertRaisesRegex(RequestError, "^Operation unconfirmed"):
                self.server.action("message.send", params)
            self.assertEqual(conn.sendall.call_count, 8)

    def test_live_flag_and_delegate_allowlist_no_real_writes(self):
        self.sync()
        self.server.allow_writes = True
        params = {"jid": "23@g.us", "text": "hello\nשלום", "reply_to": "a",
                  "allow_self": True, "kind": "file", "file": "/not/allowed"}
        with self.assertRaisesRegex(RequestError, "sync owner"):
            self.server.action("message.send", params)
        # Create an inert socket path in a disposable directory. Every
        # connection is intercepted by the mock. There is no listening server.
        with socket.socket(socket.AF_UNIX) as dummy:
            dummy.bind(str(self.server.delegate))
        self.server.delegate.chmod(0o600)
        self.assertTrue(self.sync()[0]["writable"])
        with patch("socket.socket") as constructor:
            conn = constructor.return_value.__enter__.return_value
            stream = conn.makefile.return_value.__enter__.return_value
            stream.readline.return_value = encode({"ok": True, "to": "23@g.us",
                                                   "sent": True, "id": "opaque"})
            self.assertTrue(self.server.action("message.send", params)["sent"])
            sent = json.loads(conn.sendall.call_args.args[0])
            self.assertEqual(sent["kind"], "text")
            self.assertTrue(sent["no_preview"])
            self.assertEqual(sent["message"], params["text"])
            self.assertEqual(sent["reply_to_sender"], "11@s.whatsapp.net")
            self.assertNotIn("file", sent)
            self.assertNotIn("allow_self", sent)
            stream.readline.return_value = encode({"ok": True, "chat": "23@g.us",
                                                   "action": "mark-unread"})
            self.server.action("chat.unread", params)
            self.assertFalse(json.loads(conn.sendall.call_args.args[0])["read"])
            stream.readline.return_value = encode({"ok": True, "chat": "23@g.us",
                                                   "action": "mark-read"})
            self.server.action("chat.read", params)
            mark = json.loads(conn.sendall.call_args.args[0])
            self.assertEqual((mark["kind"], mark["read"]), ("mark_read", True))
            react = {"jid": "23@g.us", "id": "a", "emoji": "👍"}
            stream.readline.return_value = encode({"ok": True, "to": "23@g.us",
                                                   "id": "reply", "sent": True,
                                                   "target": "a", "reaction": "👍"})
            self.assertTrue(self.server.action("message.react", react)["sent"])
            stream.readline.return_value = encode({"ok": True, "to": "23@g.us",
                                                   "id": "reply", "sent": True,
                                                   "target": "wrong", "reaction": "👍"})
            with self.assertRaisesRegex(RequestError, "unconfirmed"):
                self.server.action("message.react", react)
            stream.readline.side_effect = TimeoutError
            with self.assertRaisesRegex(RequestError, "unconfirmed"):
                self.server.action("message.react", react)
            self.assertEqual(conn.sendall.call_count, 6)
            self.assertEqual(json.loads(conn.sendall.call_args.args[0])["sender"], "11@s.whatsapp.net")
            with self.assertRaisesRegex(RequestError, "Invalid chat"):
                self.server.action("chat.read", {"jid": "name with spaces"})


if __name__ == "__main__":
    unittest.main()
