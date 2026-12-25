"""Exercise the real wa4e worker and pipe protocol with an offline peer."""
# SPDX-License-Identifier: MIT
import hashlib
import json
from pathlib import Path
import queue
import socket
import sys
import tempfile
import time
from types import SimpleNamespace
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "python"))
from wa4e_client import Client, Rejected, backup_route, command  # noqa: E402

OUTGOING = "שלום\nAll set 👍"


def peer(log, scenario):
    """Simulate a snapshot, an update, and optional mid-response disconnects."""
    for line in sys.stdin:
        req = json.loads(line)
        with log.open("a", encoding="utf-8") as output:
            output.write(line)

        def emit(**body):
            print(json.dumps(dict(id=req["id"], **body)), flush=True)

        if req["method"] == "chat.mark_batch" and scenario != "drop-batch":
            emit(result=dict(results=[dict(jid=m["jid"], ok=True)
                                      for m in req["params"]["marks"]]))
            continue
        if req["method"] == "message.send" and scenario == "delayed-copy":
            emit(error="Operation unconfirmed. Check WhatsApp before retrying")
            continue
        if req["method"] in ("message.send", "chat.mark_batch"):
            # Record receipt and drop the connection before acknowledgement.
            return
        if req["method"] == "media.download":
            emit(result=dict(filename="tiny.jpg", data="YWJj"))
            continue
        if req["method"] != "sync":
            emit(error="Unknown request")
            continue

        previous = req["params"]["checkpoint"]
        full = previous is None
        emit(part=dict(store_id="synthetic", full=full))
        if full:
            emit(part=dict(chats=[dict(jid="A", name="Demo")]))
            emit(part=dict(messages=[dict(chat_jid="A", id="one", ts=10,
                                          text="first", media_type="image")]))
        elif previous == 1:
            emit(part=dict(chat_updates=[dict(jid="A", name="Updated")]))
            emit(part=dict(messages=[dict(chat_jid="A", id="two", ts=11,
                                          text="second")]))
            if scenario == "truncate":
                return
        checkpoint = 1 if full else max(2, previous)
        if (scenario, previous) in (("dropped-copy", 1), ("delayed-copy", 2)):
            emit(part=dict(chat_updates=[dict(jid="A", name="Demo", last_text=OUTGOING)]))
            emit(part=dict(messages=[dict(chat_jid="A", id="sent", ts=int(time.time()),
                                          row_order=2, from_me=True, text=OUTGOING,
                                          quoted_id="one")]))
            checkpoint = previous + 1
        emit(result=dict(store_id="synthetic", full=full, checkpoint=checkpoint,
                         headers_hash=str(checkpoint), authenticated=True, writable=True))


class ClientTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.directory = Path(tmp.name)
        self.log = self.directory / "calls.jsonl"
        self.events = queue.Queue()

    def calls(self):
        return [json.loads(line) for line in self.log.read_text().splitlines()]

    def event(self, name):
        frame = self.events.get(timeout=5)
        self.assertEqual(frame.get("event"), name, frame)
        return frame["data"]

    def start(self, scenario="normal", writable=True):
        argv = [sys.executable, "-B", __file__, "--peer", str(self.log), scenario]
        self.client = Client(self.directory / "cache", argv, 600, writable, self.events.put)
        self.client.start()
        self.addCleanup(self.client.close)
        self.event("ready")
        self.event("cache.loading")
        self.assertTrue(self.event("cache.synced")["full"])

    def request(self, method, **params):
        self.client.request(dict(id=41, method=method, params=params))
        frame = self.events.get(timeout=5)
        self.assertEqual(frame.get("id"), 41, frame)
        return frame

    def test_delta_uses_one_connection_and_local_navigation(self):
        self.start()
        self.client.refresh()
        data = self.event("cache.synced")
        self.assertFalse(data["full"])
        self.assertTrue(data["headers"])
        self.assertEqual(data["changed"], ["A"])
        self.assertEqual(self.request("chats.list")["result"][0]["name"], "Updated")
        page = self.request("messages.list", jid="A", before_id="two")["result"]
        self.assertEqual([m["id"] for m in page], ["one"])
        self.assertEqual(self.request("messages.search", query="second")["result"][0]["id"], "two")
        calls = self.calls()
        self.assertEqual([(r["method"], r["id"]) for r in calls], [("sync", 1), ("sync", 2)])
        self.assertEqual(calls[1]["params"], dict(store_id="synthetic",
                                                 checkpoint=1, headers_hash="1"))

    def test_interrupted_delta_preserves_offline_reads_and_media(self):
        self.start("truncate")
        media = self.request("media.download", jid="A", id="one")["result"]
        self.assertEqual(Path(media["path"]).read_bytes(), b"abc")
        self.client.refresh()
        self.event("cache.offline")
        self.assertFalse(self.client.status()["connected"])
        self.assertEqual(self.client.cache.state()["checkpoint"], 1)
        self.assertEqual(self.request("chats.list")["result"][0]["name"], "Demo")
        self.assertFalse(self.request("messages.search", query="second")["result"])
        self.assertEqual(self.request("messages.list", jid="A")["result"][0]["text"], "first")
        self.assertEqual(self.request("media.download", jid="A", id="one")["result"], media)
        with self.assertRaisesRegex(Rejected, "Offline"):
            self.request("message.send", jid="A", text="never queued")

    def test_disconnect_after_submission_does_not_replay_send(self):
        self.start()
        error = self.request("message.send", jid="A", text="only once")["error"]
        self.assertIn("Check WhatsApp", error)
        self.event("cache.offline")
        self.client.refresh()
        self.event("cache.synced")
        # A second successful request acts as a barrier after reconnect.
        self.request("media.download", jid="A", id="one")
        calls = self.calls()
        self.assertEqual([r["method"] for r in calls],
                         ["sync", "message.send", "sync", "media.download"])
        self.assertEqual(calls[1]["params"]["store_id"], "synthetic")
        self.assertEqual(calls[2]["params"]["checkpoint"], 1)

    def test_dropped_ack_confirmed_by_committed_copy_on_reconnect(self):
        self.start("dropped-copy")
        error = self.request("message.send", jid="A", text=OUTGOING, reply_to="one")["error"]
        self.assertIn("Check WhatsApp", error)
        self.event("cache.offline")
        self.client.refresh()
        self.assertEqual(self.event("cache.synced")["changed"], ["A"])
        self.assert_confirmed_once()

    def test_rejected_uncertain_send_can_be_confirmed_by_later_sync(self):
        self.start("delayed-copy")
        error = self.request("message.send", jid="A", text=OUTGOING, reply_to="one")["error"]
        self.assertIn("unconfirmed", error)
        self.event("cache.synced")  # first sync contains unrelated text
        self.assertEqual(self.client.cache.state()["checkpoint"], 2)
        self.client.refresh()
        self.event("cache.synced")
        self.assert_confirmed_once()

    def assert_confirmed_once(self):
        data = self.event("message.confirmed")
        sent = self.client.cache.messages("A", limit=1)[0]
        self.assertEqual(sent["id"], "sent")
        self.assertEqual(data, {"id": "sent", "jid": "A", "ts": sent["ts"], "request_id": 41})
        self.assertNotIn("A", self.client.checks)
        self.assertEqual([req["method"] for req in self.calls()].count("message.send"), 1)

    def test_drafts_check_returns_only_recent_local_suggestions_offline(self):
        self.client = Client(self.directory / "cache", [], 600, False, self.events.put)
        self.addCleanup(self.client.cache.close)  # no worker or transport is started
        db = self.client.cache
        now = int(time.time())
        copy = dict(chat_jid="A", id="found", ts=now, row_order=1, text=OUTGOING,
                    quoted_id="q", from_me=True)
        db.begin("synthetic", True)
        db.apply({"chats": [dict(jid="A"), dict(jid="B")],
                  "messages": [copy, dict(copy, chat_jid="B", ts=now - 8 * 86400)]})
        db.finish(dict(store_id="synthetic", full=True, checkpoint=1, headers_hash="1"))
        draft = dict(jid="A", digest=hashlib.sha256(OUTGOING.encode()).hexdigest(), reply_to="q")
        result = self.request("drafts.check", drafts=[draft, dict(draft, jid="B"),
                                                      dict(draft, reply_to="wrong")])
        self.assertEqual(result["result"], [{"jid": "A", "id": "found", "ts": now}])
        self.assertTrue(self.client.jobs.empty())
        self.assertTrue(self.events.empty())

    def test_full_mark_batch_uses_one_rpc_and_one_delta(self):
        self.start()
        marks = [dict(jid=f"{i}@g.us", read=i % 2 == 0) for i in range(12)]
        result = self.request("chat.mark_batch", marks=marks)["result"]
        self.assertEqual(result["results"], [dict(jid=m["jid"], ok=True) for m in marks])
        self.assertFalse(self.event("cache.synced")["full"])
        self.request("media.download", jid="A", id="one")  # worker barrier
        calls = self.calls()
        self.assertEqual([r["method"] for r in calls],
                         ["sync", "chat.mark_batch", "sync", "media.download"])
        self.assertEqual(calls[1]["params"], dict(store_id="synthetic", marks=marks))

    def test_lost_batch_ack_is_never_replayed(self):
        self.start("drop-batch")
        marks = [dict(jid="A", read=True), dict(jid="B", read=False)]
        self.assertIn("Check WhatsApp", self.request("chat.mark_batch", marks=marks)["error"])
        self.event("cache.offline")
        self.client.refresh()
        self.event("cache.synced")
        self.request("media.download", jid="A", id="one")
        self.assertEqual([r["method"] for r in self.calls()],
                         ["sync", "chat.mark_batch", "sync", "media.download"])

    def test_local_read_only_wins_even_when_peer_accepts_writes(self):
        self.start(writable=False)
        self.assertFalse(self.client.status()["writable"])
        for method in ("message.send", "message.react", "chat.read", "chat.unread",
                       "chat.mark_batch"):
            with self.assertRaisesRegex(Rejected, "Read-only"):
                self.request(method, jid="A")
        self.assertEqual(len(self.calls()), 1)

    def test_lookup_failure_starts_with_sync_on_alternate(self):
        bad = [sys.executable, "-c", "raise SystemExit(255)"]
        alternate = [sys.executable, "-B", __file__, "--peer", str(self.log), "normal"]
        self.client = Client(self.directory / "cache", bad, 600, False, self.events.put,
                             ("primary.example", alternate))
        with patch("socket.getaddrinfo", side_effect=socket.gaierror()) as lookup:
            self.client.start()
            self.addCleanup(self.client.close)
            self.event("ready")
            self.event("cache.loading")
            self.event("cache.synced")
            lookup.assert_called_once_with("primary.example", None, type=socket.SOCK_STREAM)
        self.assertIn("backup hostname", self.client.status()["detail"])
        self.client.refresh()
        self.assertFalse(self.event("cache.synced")["full"])
        self.assertEqual([req["method"] for req in self.calls()], ["sync", "sync"])

    def test_resolvable_primary_does_not_try_alternate_after_ssh_failure(self):
        bad = [sys.executable, "-c", "raise SystemExit(255)"]
        alternate = [sys.executable, "-B", __file__, "--peer", str(self.log), "normal"]
        self.client = Client(self.directory / "cache", bad, 600, False, self.events.put,
                             ("primary.example", alternate))
        with patch("socket.getaddrinfo", return_value=[object()]):
            self.client.start()
            self.addCleanup(self.client.close)
            self.event("ready")
            self.event("cache.offline")
        self.assertFalse(self.log.exists())

    def test_backup_changes_only_hostname_and_requires_pin(self):
        args = SimpleNamespace(local=False, host="test@primary.example", allow_writes=True,
                               host_key="ssh-ed25519 YWJj", identity="/tmp/demo key",
                               fallback_hostname="backup.example")
        argv = command(args, self.directory)
        primary, alternate = backup_route(args, argv)
        self.assertEqual(primary, "primary.example")
        self.assertEqual(alternate, ["ssh", "-oHostName=backup.example", *argv[1:]])
        for args.fallback_hostname in ("some@email", "-option", "a b", "name\noption"):
            with self.assertRaises(ValueError):
                backup_route(args, argv)
        args.fallback_hostname = "backup.example"
        args.host_key = None
        with self.assertRaises(ValueError):
            backup_route(args, argv)

    def test_ssh_startup_errors_are_bounded_private_and_never_retry_login(self):
        ssh = self.directory / "ssh"
        for diagnostic, expected in [
                ("Permission denied (publickey).", "SSH login denied"),
                ("Host key verification failed.", "SSH host key verification failed"),
                ("Connection timed out", "Connection lost")]:
            with self.subTest(expected):
                ssh.write_text(f"#!{sys.executable}\nimport sys\n"
                               "sys.stderr.write('x' * 1048576)\n"
                               f"sys.stderr.write('secret@example: {diagnostic}\\n')\n"
                               "sys.exit(255)\n")
                ssh.chmod(0o700)
                backup = ("primary.example", [str(ssh)]) if expected.startswith("SSH") else None
                client = Client(self.directory / "cache", [str(ssh)], 600, False,
                                self.events.put, backup)
                with patch("socket.getaddrinfo") as lookup:
                    client.start()
                    try:
                        self.event("ready")
                        detail = self.event("cache.offline")["error"]
                        self.assertTrue(detail.startswith(expected), detail)
                        self.assertNotIn("secret", detail)
                        self.assertLess(len(detail), 100)
                        self.assertEqual(client.status()["detail"], detail)
                        lookup.assert_not_called()
                    finally:
                        client.close()

    def test_ssh_rejects_local_executable_and_store_overrides(self):
        for option in ("wacli", "store"):
            with self.subTest(option=option), self.assertRaisesRegex(ValueError, "--local"):
                command(SimpleNamespace(local=False, **{option: "/unused"}), self.directory)

    def test_ssh_argv_pins_host_and_rejects_option_injection(self):
        args = SimpleNamespace(local=False, host="test@host.example", allow_writes=False,
                               host_key="ssh-ed25519 YWJj", identity="/tmp/demo key")
        argv = command(args, self.directory)
        self.assertEqual(argv[-2:], [args.host, ".local/bin/wa4e-server"])
        self.assertIn("-oStrictHostKeyChecking=yes", argv)
        self.assertIn("-oBatchMode=yes", argv)
        self.assertIn("-oClearAllForwardings=yes", argv)
        self.assertIn("-oHostKeyAlias=wa4e-pinned", argv)
        self.assertIn(args.identity, argv)
        self.assertNotIn("-oIdentitiesOnly=yes", argv)
        args.identities_only = True
        self.assertIn("-oIdentitiesOnly=yes", command(args, self.directory))
        self.assertNotIn("--allow-writes", argv)
        known = self.directory / "known_hosts"
        self.assertEqual(known.read_text(), f"wa4e-pinned {args.host_key}\n")
        for args.host in ("-p123", "user@host echo", "host;command", "host\nnext"):
            with self.assertRaises(ValueError):
                command(args, self.directory)
        args.host = "alias"
        args.host_key += "\nhost ssh-ed25519 YWJj"
        with self.assertRaises(ValueError):
            command(args, self.directory)


if __name__ == "__main__":
    if sys.argv[1:2] == ["--peer"]:
        peer(Path(sys.argv[2]), sys.argv[3])
    else:
        unittest.main()
