"""Offline tests for clipboard images. SPDX-License-Identifier: MIT"""
import base64
import hashlib
from pathlib import Path
import stat
import struct
import sys
import unittest
from unittest.mock import Mock, patch
import zlib

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "python"))
import wa4e_media as media  # noqa: E402


def chunk(kind, data):
    return (struct.pack(">I", len(data)) + kind + data
            + struct.pack(">I", zlib.crc32(kind + data)))


def image(width=1, height=1):
    return (media.PNG + chunk(b"IHDR", struct.pack(">II5B", width, height, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(b"\0\1\2\3")) + chunk(b"IEND", b""))


class ImageTests(unittest.TestCase):
    def setUp(self):
        self.request = {"to": "1@g.us", "message": "שלום", "reply_to": "source",
                        "reply_to_sender": "5@s.whatsapp.net"}
        self.params = {"image_png": base64.b64encode(image()).decode(),
                       "file": "/untrusted", "filename": "../../a", "jid": "other"}
        self.server = Mock(RequestError=ValueError, Unconfirmed=RuntimeError)
        self.sent = {"sent": True, "id": "new", "chat_jid": self.request["to"]}

    def test_private_stage_and_safe_request(self):
        def write(req, *, previous_row, image_sha256):
            file = Path(req.pop("file"))
            self.assertEqual(file.read_bytes(), image())
            self.assertEqual(stat.S_IMODE(file.stat().st_mode), 0o600)
            self.assertEqual(stat.S_IMODE(file.parent.stat().st_mode), 0o700)
            self.assertEqual(previous_row, 42)
            self.assertEqual(image_sha256, hashlib.sha256(image()).digest())
            self.assertEqual(req, {"kind": "file", "to": "1@g.us", "caption": "שלום",
                                   "filename": "image.png", "mime": "image/png", "as": "image",
                                   "max_size_bytes": 8388608, "reply_to": "source",
                                   "reply_to_sender": "5@s.whatsapp.net"})
            self.staged = file
            return self.sent

        self.server._write.side_effect = write
        self.assertIs(media.send_image(self.server, self.params, self.request, 42), self.sent)
        self.server._write.assert_called_once()
        self.assertFalse(self.staged.parent.exists())

    def test_interruption_does_not_authorize_retry(self):
        self.server._write.side_effect = OSError("broken pipe")
        with self.assertRaisesRegex(RuntimeError, "unconfirmed"):
            media.send_image(self.server, self.params, self.request, 42)
        self.assertFalse(Path(self.server._write.call_args.args[0]["file"]).exists())
        self.server._write.assert_called_once()

    def test_refuse_malformed_large_and_unknown_data(self):
        samples = [None, {}, "=", "A", "/private.png"]
        for bad in (image()[:-1], image() + b"x", image(8193), image(8192, 8192),
                    image(0), image().replace(b"IDAT", b"text"), b"JPEG"):
            samples.append(base64.b64encode(bad).decode())
        for sample in samples:
            with self.subTest(sample=sample), self.assertRaisesRegex(ValueError, "PNG"):
                media.send_image(self.server, {"image_png": sample}, self.request, 42)
        with patch.object(media, "MAX_IMAGE", 64), self.assertRaisesRegex(ValueError, "PNG"):
            media.send_image(self.server, self.params, self.request, 42)
        self.server._write.assert_not_called()


class BridgeImageTests(unittest.TestCase):
    """Exercise the actual client cache, server guards and receipt journal."""

    def setUp(self):
        import sqlite3
        import tempfile
        from test_server import FakeServer, SCHEMA
        from wa4e_client import Client

        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        store = Path(tmp.name)
        archive = sqlite3.connect(store / "wacli.db")
        self.addCleanup(archive.close)
        archive.executescript(SCHEMA)
        self.server = FakeServer(store)
        self.server.allow_writes = True
        self.server._can_write = lambda: True
        self.server._write = Mock(return_value=dict(sent=True, id="new", chat_jid="23@g.us"))
        self.frames = []
        self.client = Client(store / "local", [], 60, True, self.frames.append)
        self.addCleanup(self.client.cache.close)
        self.client.link = Mock()
        self.client.link.call.side_effect = self.rpc
        self.client._sync(self.client.cache)
        self.params = dict(attempt_id="1" * 32, jid="23@g.us", reply_to="a",
                           caption="", image_png=base64.b64encode(image()).decode())

    def rpc(self, method, params, on_part=None):
        return self.server.dispatch(method, params, on_part)

    def test_image_only_preserves_group_quote_reconciles_without_resend(self):
        import time

        job = dict(id=5, method="message.send", params=self.params)
        self.client._action((job, self.client.link, time.monotonic()), self.client.cache)
        self.assertTrue(self.frames[-1]["result"]["sent"])
        req = self.server._write.call_args.args[0]
        self.assertEqual((req["kind"], req["reply_to"], req["reply_to_sender"], req["caption"]),
                         ("file", "a", "11@s.whatsapp.net", ""))
        self.assertFalse(Path(req["file"]).exists())
        self.assertEqual(self.server.action("message.send", self.params)["id"], "new")
        self.server._write.assert_called_once()
        receipt = self.server.action("message.status", self.params)
        self.assertEqual(receipt["image_digest"],
                         hashlib.sha256(self.params["image_png"].encode()).hexdigest())
        self.assertNotIn(self.params["image_png"], str(receipt))

    def test_unconfirmed_group_and_read_only_never_reach_owner(self):
        from wa4e_server import RequestError
        with self.assertRaisesRegex(RequestError, "Group size"):
            self.server.action("message.send", dict(self.params, max_unconfirmed_group_size=10))
        self.server.allow_writes = False
        with self.assertRaisesRegex(RequestError, "read-only"):
            self.server.action("message.send", self.params)
        self.server._write.assert_not_called()
