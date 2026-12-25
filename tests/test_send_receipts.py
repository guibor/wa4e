"""Crash boundaries in the synthetic bridge, no real IPC or account."""
# SPDX-License-Identifier: MIT
import hashlib
from pathlib import Path
import sqlite3
import sys
import tempfile
import time
import unittest
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "python"))
from wa4e_client import Client  # noqa: E402
from wa4e_server import RequestError, Unconfirmed  # noqa: E402
from test_server import FakeServer, SCHEMA  # noqa: E402


JID = "11@s.whatsapp.net"
TEXT = "unique synthetic draft שלום"
PARAMS = dict(attempt_id="1" * 32, jid=JID, reply_to="a", text=TEXT)


class ReceiptTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.store = Path(tmp.name)
        self.journal = self.store / ".wa4e-sends.sqlite3"
        self.archive = sqlite3.connect(self.store / "wacli.db")
        self.addCleanup(self.archive.close)
        self.archive.executescript(SCHEMA)
        self.start()

    def start(self):
        # A fresh SSH server and Python client each time. Only SQLite survives.
        self.server = FakeServer(self.store)
        self.server.allow_writes = True
        self.server._can_write = lambda: True
        self.server._write = Mock(return_value=dict(sent=True, id="new", chat_jid=JID))
        self.frames = []
        self.client = Client(self.store / "local", [], 60, True, self.frames.append)
        self.db = self.client.cache
        self.addCleanup(self.db.close)
        self.client.link = Mock()
        self.client.link.call.side_effect = self.rpc
        self.sync()

    def rpc(self, method, params, on_part=None):
        if method == "sync":
            return self.server.sync(params, on_part)
        if method == "message.status":
            return self.server.action(method, params)
        try:
            return self.server.action(method, params)
        finally:
            # Drop both positive acknowledgements and refusals after dispatch.
            raise ConnectionError("interrupted")

    def sync(self):
        self.client._sync(self.db)

    def dispatch(self, **changes):
        request = dict(id=7, method="message.send", params=dict(PARAMS, **changes))
        self.client._action((request, self.client.link, time.monotonic()), self.db)

    def interrupt(self, **changes):
        with self.assertRaises(ConnectionError):
            self.dispatch(**changes)
        self.assertEqual(self.status()["status"], "pending")

    def status(self):
        self.client.request(dict(id=8, method="message.status",
                                 params=dict(jid=JID, attempt_id=PARAMS["attempt_id"])))
        return self.frames.pop()["result"]

    def test_recovery_without_copy_or_original_request_number(self):
        def inspect(*args, **kwargs):
            self.assertEqual(self.status()["status"], "pending")
            self.assertEqual(self.server.action("message.status", PARAMS)["status"], "pending")
            return dict(sent=True, id="new", chat_jid=JID)

        self.server._write.side_effect = inspect
        self.interrupt()
        self.server._write.assert_called_once()
        self.assertEqual(self.journal.stat().st_mode & 0o777, 0o600)
        self.assertNotIn(TEXT.encode(), self.journal.read_bytes())
        self.db.close()
        self.start()
        event = self.frames[-1]
        self.assertEqual(event["event"], "message.confirmed")
        self.assertNotIn("request_id", event["data"])
        receipt = self.status()
        self.assertEqual((receipt["status"], receipt["id"]), ("sent", "new"))
        self.assertEqual(receipt["digest"], hashlib.sha256(TEXT.encode()).hexdigest())
        self.client.request(dict(method="outbox.list", id=9))
        self.assertEqual(self.frames.pop()["result"], [receipt])
        self.assertNotIn(TEXT, str(receipt))
        self.sync()
        self.assertEqual(sum(f.get("event") == "message.confirmed" for f in self.frames), 1)
        # Explicit duplicate RPCs cannot reach the delegate either.
        self.assertEqual(self.server.action("message.send", PARAMS)["id"], "new")
        with self.assertRaisesRegex(RequestError, "different"):
            self.server.action("message.send", dict(PARAMS, text="collision"))
        self.dispatch()
        self.assertIn("already exists", self.frames[-1]["error"])
        self.server._write.assert_not_called()
        self.assertEqual(self.status()["status"], "sent")

    def test_outbox_can_query_remote_after_local_cache_restore(self):
        self.server.action("message.send", PARAMS)
        self.client.request(dict(id=9, method="message.status",
                                 params=dict(jid=JID, attempt_id=PARAMS["attempt_id"])))
        self.client._action(self.client.jobs.get_nowait(), self.db)
        self.assertEqual(self.frames[-1]["result"]["id"], "new")
        self.server._write.assert_called_once()

    def test_refusal_survives_disconnect_and_stays_scoped(self):
        self.interrupt(reply_to="missing")
        self.start()
        self.assertEqual(self.frames[-1]["event"], "message.failed")
        self.assertIn("Not sent.", self.status()["error"])
        self.assertEqual(self.status()["status"], "failed")
        self.assertEqual(self.server.action(
            "message.status", dict(PARAMS, jid="23@g.us"))["status"], "unknown")
        other = FakeServer(self.store)
        other.account = "44@s.whatsapp.net"
        other.sync({}, lambda _: None)
        self.assertEqual(other.action("message.status", PARAMS)["status"], "unknown")

    def test_checkpoints_are_paged_even_when_all_attempts_stay_pending(self):
        for number in range(130):
            self.assertTrue(self.db.start_send(f"{number:032x}", JID, "x" * 64, None, None))
        first = self.db.sends(pending=True)
        tail = self.db.sends(pending=True, offset=128)
        self.assertEqual(len(first), 128)
        self.assertEqual(len(tail), 2)
        self.assertEqual(len({row["attempt_id"] for row in first + tail}), 130)

    def test_pending_never_replays_and_can_use_already_committed_copy(self):
        self.server._write.side_effect = Unconfirmed("Operation unconfirmed")
        self.interrupt()
        self.start()
        self.assertEqual(self.status()["status"], "pending")
        with self.assertRaises(Unconfirmed):
            self.server.action("message.send", PARAMS)
        self.server._write.assert_not_called()
        # Simulate a crash between cache commit and notification.
        previous = self.db.state()
        self.db.begin(previous["store_id"], False)
        copy = dict(chat_jid=JID, from_me=True, id="copy", text=TEXT, quoted_id="a",
                    row_order=10, ts=self.status()["started"])
        self.db.apply({"messages": [copy]})
        self.db.finish(dict(previous, full=False))
        self.start()  # Empty delta still sees the copy in the previous snapshot.
        self.assertEqual(self.status()["id"], "copy")
        self.server._write.assert_not_called()

    def test_identical_pending_attempts_cannot_both_claim_one_message(self):
        self.server._write.side_effect = Unconfirmed("Operation unconfirmed")
        self.interrupt()
        self.interrupt(attempt_id="2" * 32)
        self.archive.execute("""INSERT INTO messages(chat_jid,msg_id,ts,from_me,text,quoted_msg_id)
                             VALUES(?,'copy',?,1,?,'a')""", (JID, int(time.time()), TEXT))
        self.archive.execute("INSERT INTO message_changes(sequence,chat_jid,msg_id) VALUES(4,?,'copy')",
                             (JID,))
        self.archive.commit()
        self.sync()
        self.assertEqual(len(self.db.sends(pending=True)), 2)

    def test_unsafe_journal_and_local_failure_prevent_dispatch(self):
        self.journal.symlink_to(self.store / "wacli.db")
        with self.assertRaisesRegex(RequestError, "Not sent"):
            self.server.action("message.send", PARAMS)
        self.server._write.assert_not_called()
        with patch.object(self.db, "start_send", side_effect=sqlite3.Error("disk")):
            self.dispatch()
        self.assertIn("Not sent", self.frames[-1]["error"])
        self.assertEqual(self.client.link.call.call_count, 1)  # initial sync only

    def test_image_cannot_fall_back_to_caption_on_old_peer(self):
        self.client.image_send = False
        self.dispatch(image_png="abcd", caption=TEXT)
        self.assertEqual(self.status()["status"], "failed")
        self.assertEqual(self.client.link.call.call_count, 1)
        self.server._write.assert_not_called()
