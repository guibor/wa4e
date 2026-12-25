"""Synthetic tests for the private, local wa4e cache."""
# SPDX-License-Identifier: MIT
import hashlib
from pathlib import Path
import sqlite3
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "python"))
from wa4e_cache import Cache  # noqa: E402


def msg(mid, text, jid="A", ts=100, row_order=1, **extra):
    return dict(chat_jid=jid, id=mid, ts=ts, text=text, row_order=row_order,
                sender_name="Ori", from_me=False, **extra)


def mark(cp=1, full=False, h="hash", store="demo"):
    return dict(store_id=store, checkpoint=cp, headers_hash=h, full=full)


class CacheTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.path = Path(tmp.name) / "private"
        self.cache = self.open_cache()

    def open_cache(self):
        cache = Cache(self.path)
        self.addCleanup(cache.close)
        return cache

    def snapshot(self, *messages, cp=1):
        self.cache.begin("demo", True)
        self.cache.apply({"chats": [{"jid": "A", "name": "Work", "is_group": True},
                                    {"jid": "B", "name": "Home", "unread": 3}]})
        self.cache.apply({"messages": messages})
        self.assertIsNone(self.cache.finish(mark(cp, full=True)))

    def test_snapshot_atomicity_and_crash_rollback(self):
        self.assertEqual(self.cache.state(), dict(store_id=None, checkpoint=None, headers_hash=None))
        self.snapshot(msg("1", "accepted"))
        reader = self.open_cache()
        self.cache.begin("demo", True)
        self.cache.apply({"chats": [{"jid": "A", "name": "New"}]})
        self.cache.apply({"messages": [msg("1", "replacement")]})
        # Both a pre-existing and newly opened reader must see the old
        # snapshot while a potentially slow network transfer is underway.
        for current in (reader, self.open_cache()):
            self.assertEqual(current.chat("A")["name"], "Work")
            self.assertEqual(current.messages("A")[0]["text"], "accepted")
            self.assertEqual(current.state()["checkpoint"], 1)
            self.assertFalse(current.search("replacement"))
        self.cache.finish(mark(2, full=True, h="hash2"))
        self.assertEqual(reader.messages("A")[0]["text"], "replacement")
        self.assertIsNone(reader.chat("B"))
        self.assertFalse(reader.search("accepted"))
        self.cache.begin("demo", False)
        self.cache.apply({"deletes": [["A", "1"]]})
        self.cache.close()  # no finish()
        reopened = self.open_cache()
        self.assertEqual(reopened.state()["checkpoint"], 2)
        self.assertEqual(reopened.messages("A")[0]["text"], "replacement")

    def test_interrupted_rebuild_preserves_previous_index_and_triggers(self):
        self.snapshot(msg("a", "original"))
        reader = self.open_cache()
        self.cache.begin("demo", True)
        self.cache.apply({"chats": [dict(jid="A")], "messages": [msg("b", "partial")]})
        self.assertTrue(reader.search("original"))
        self.assertFalse(reader.search("partial"))
        self.cache.rollback()
        self.cache.begin("demo", False)
        self.cache.apply({"messages": [msg("a", "edited")]})
        self.cache.finish(mark(2))
        self.assertTrue(reader.search("edited"))
        self.assertFalse(reader.search("original"))
        self.assertFalse(reader.search("partial"))

    def test_last_update_survives_idle_poll_and_restart(self):
        self.assertIsNone(self.cache.last_update())
        with patch("time.time", return_value=100):
            self.snapshot(msg("1", "initial"))
        self.cache.begin("demo", False)
        self.cache.finish(mark(1))
        self.assertEqual(self.open_cache().last_update(), 100)
        self.cache.begin("demo", False)
        self.cache.apply({"chat_updates": [{"jid": "A", "name": "Changed"}]})
        with patch("time.time", return_value=200):
            self.cache.finish(mark(1, h="headers changed"))
        self.assertEqual(self.cache.last_update(), 200)

    def test_sent_match_requires_a_new_exact_outgoing_text_and_quote(self):
        text = "  שלום\nReady? 👍"
        digest = hashlib.sha256(text.encode()).hexdigest()
        candidate = dict(msg("copy", text, ts=100, row_order=51, quoted_id="q"), from_me=True)
        for change in ({"chat_jid": "B"}, {"from_me": False}, {"text": text.strip()},
                       {"quoted_id": None}, {"quoted_id": "other"}, {"edited": True},
                       {"media_type": "image"}, {"is_reaction": True},
                       {"ts": 99}, {"ts": 171}, {"row_order": 49}, {"row_order": 50}):
            with self.subTest(change=change):
                self.snapshot(dict(candidate, **change))
                self.assertIsNone(self.cache.sent_match("A", digest, "q", 100, 170, 50))
        self.snapshot(candidate)
        self.assertIsNone(self.cache.sent_match("A", digest, None, 100, 170, 50))
        self.assertEqual(self.cache.sent_match("A", digest, "q", 100, 170, 50),
                         {"id": "copy", "jid": "A", "ts": 100})

    def test_repeated_text_requires_unique_post_dispatch_copy(self):
        digest = hashlib.sha256(b"OK").hexdigest()
        self.assertEqual(self.cache.send_watermark(), 0)
        previous = dict(msg("old", "OK", row_order=12), from_me=True)
        self.snapshot(previous, msg("other", "unrelated", jid="B", row_order=24))
        after = self.cache.send_watermark()
        self.assertEqual(after, 24)
        self.assertIsNone(self.cache.sent_match("A", digest, None, 100, 170, after))
        self.cache.begin("demo", False)
        self.cache.apply({"messages": [dict(previous, id="sent", row_order=25)]})
        self.cache.finish(mark(2))
        self.assertEqual(self.cache.sent_match("A", digest, None, 100, 170, after),
                         {"id": "sent", "jid": "A", "ts": 100})
        self.cache.begin("demo", False)
        self.cache.apply({"messages": [dict(previous, id="another", row_order=26)]})
        self.cache.finish(mark(3))
        self.assertIsNone(self.cache.sent_match("A", digest, None, 100, 170, after))
        # Without a watermark this is a manual review suggestion only.
        self.assertEqual(self.cache.sent_match("A", digest, None, 100, 170),
                         {"id": "another", "jid": "A", "ts": 100})

    def test_rejects_foreign_and_malformed_batches(self):
        with self.assertRaises(ValueError):
            self.cache.begin("demo", False)
        self.snapshot(msg("x", "retained"), cp=5)
        for full in (True, False):
            with self.assertRaises(ValueError):
                self.cache.begin("other", full)
        for result in (mark(4), mark(6, store="other"), mark(6, h="changed"), mark(6, full=True)):
            self.cache.begin("demo", False)
            self.cache.apply({"deletes": [["A", "x"]]})
            with self.assertRaises(ValueError):
                self.cache.finish(result)
            self.assertEqual(self.cache.messages("A")[0]["text"], "retained")
        self.cache.begin("demo", True)
        self.cache.apply({"messages": [msg("2", "incomplete")]})
        with self.assertRaises(ValueError):
            self.cache.finish(mark(6, full=True))
        self.cache.begin("demo", False)
        with self.assertRaises((ValueError, KeyError)):
            self.cache.apply({"messages": [msg("3", "partial"), msg("", "bad")]})
        self.cache.rollback()
        self.assertFalse(self.cache.search("partial"))
        self.assertEqual(self.cache.state()["checkpoint"], 5)

    def test_roster_changes_replace_cached_group_size_without_new_messages(self):
        self.snapshot(msg("x", "earlier"))
        reader = self.open_cache()
        for count in (10, 11, None):
            self.cache.begin("demo", False)
            self.cache.apply({"chat_updates": [dict(jid="A", is_group=True, group_size=count)]})
            self.cache.finish(mark(1, h=f"header-{count}"))
            self.assertEqual(reader.chat("A")["group_size"], count)
            self.assertEqual(next(c["group_size"] for c in reader.chats() if c["jid"] == "A"),
                             count)

    def test_incremental_header_patch_and_noop_replay(self):
        self.snapshot(msg("x", "older"))
        patch = {"chat_updates": [dict(jid="A", name="Renamed", archived=True, unread=2),
                                  dict(jid="C", name="New", last_ts=500)],
                 "chat_deletes": ["B"]}
        for attempt in range(2):
            self.cache.begin("demo", False)
            self.cache.apply(patch)
            self.cache.apply({"messages": [msg("x", "edited", edited=True)]})
            self.assertEqual(self.cache.finish(mark(2, h="new")), {"A"})
            self.assertEqual(self.cache.chat("A")["unread"], 2)
            self.assertEqual(self.cache.chat("A")["last_text"], "edited")
            self.assertTrue(self.cache.chat("A")["archived"])
            self.assertIsNone(self.cache.chat("B"))
            self.assertEqual([c["jid"] for c in self.cache.chats()], ["C", "A"])
            self.assertEqual(len(self.cache.messages("A")), 1)
            self.assertFalse(self.cache.search("older"))
        self.cache.begin("demo", False)
        self.assertFalse(self.cache.finish(mark(2, h="new")))
        self.cache.begin("demo", False)
        self.cache.apply({"chat_updates": [dict(jid="A", pinned=True, name="Pinned")]})
        self.cache.finish(mark(2, h="pinned"))
        self.assertEqual([c["jid"] for c in self.cache.chats()], ["A", "C"])

    def test_inbox_media_matches_latest_visible_message(self):
        self.snapshot(msg("i", "caption", row_order=2, media_type="image"),
                      msg("s", "", row_order=3, media_type="sticker"),
                      msg("t", "hello", row_order=1))
        chat = self.cache.chats()[0]
        self.assertEqual((chat["last_id"], chat["last_media_type"], chat["last_text"]),
                         ("s", "sticker", "[sticker]"))
        self.cache.begin("demo", False)
        self.cache.apply({"deletes": [["A", "s"]], "chat_updates": [
            dict(jid="A", is_group=True, is_community=True, community_name="Club")]})
        self.cache.finish(mark(2, h="new"))
        chat = self.cache.chat("A")
        self.assertTrue(chat["is_community"])
        self.assertEqual(chat["community_name"], "Club")
        self.assertEqual((chat["last_id"], chat["last_media_type"], chat["last_text"]),
                         ("i", "image", "caption"))
        self.cache.begin("demo", False)
        self.cache.apply({"deletes": [["A", "i"]]})
        self.cache.finish(mark(3, h="new"))
        chat = self.cache.chat("A")
        self.assertEqual(chat["last_text"], "hello")
        self.assertEqual(chat["last_id"], "t")
        self.assertNotIn("last_media_type", chat)

    def test_same_second_paging_uses_source_order(self):
        self.snapshot(msg("b", "third", row_order=3),
                      msg("c", "second", row_order=2),
                      msg("a", "first", row_order=1),
                      msg("c", "other conversation", jid="B", row_order=9))
        self.assertEqual(self.cache.chat("A")["last_text"], "third")
        cases = (({"limit": 2}, ["c", "b"]),
                 ({"before_id": "c"}, ["a"]),
                 ({"through_id": "c"}, ["a", "c"]),
                 ({"after_id": "a", "limit": 1}, ["c"]),
                 ({"after_id": "a"}, ["c", "b"]),
                 ({"after_id": "b"}, []),
                 ({"before_id": "a"}, []),
                 ({"before_id": "missing"}, []))
        for kwargs, expected in cases:
            self.assertEqual([m["id"] for m in self.cache.messages("A", **kwargs)], expected)
        with self.assertRaises(ValueError):
            self.cache.messages("A", before_id="b", after_id="a")

    def test_quotes_follow_edits_deletions_and_identity_moves(self):
        self.snapshot(msg("q", "original", media_type="image", filename="photo.jpg"),
                      msg("q", "unrelated", jid="B"),
                      msg("r", "reply", quoted_id="q", quoted_text="stale", ts=102))
        reply = self.cache.messages("A", limit=1)[0]
        self.assertEqual(reply["quoted_text"], "original")
        self.assertEqual(reply["quoted_sender"], "Ori")
        self.assertEqual(reply["quoted_media_type"], "image")
        self.cache.begin("demo", False)
        self.cache.apply({"messages": [msg("q", "corrected")]})
        self.cache.finish(mark(2))
        self.assertEqual(self.cache.messages("A")[-1]["quoted_text"], "corrected")
        self.cache.begin("demo", False)
        self.cache.apply({"deletes": [["A", "q"]], "messages": [msg("q", "moved", jid="C")]})
        self.assertEqual(self.cache.finish(mark(3)), {"A", "C"})
        self.assertNotIn("quoted_text", self.cache.messages("A")[-1])
        self.assertEqual(self.cache.search("moved")[0]["chat_jid"], "C")
        self.assertFalse(self.cache.search("corrected"))

    def test_search_is_literal_in_fts_and_fallback(self):
        self.snapshot(msg("one", 'Blue "OR" 30% off שלום אבג'),
                      msg("two", "blue 30x off", ts=105))
        if sqlite3.sqlite_version_info >= (3, 34, 0):
            available = self.cache.db.execute(
                "SELECT sqlite_compileoption_used('ENABLE_FTS5')").fetchone()[0]
            if available:
                self.assertTrue(self.cache._fts)
        for use_fts in (self.cache._fts, False):
            self.cache._fts = use_fts
            for q in ("30%", "לום", "אב", '"OR"', "0% o", "ה", "%", "off", "bluE", "*"):
                expected = [m["id"] for m in reversed(self.cache.messages("A"))
                            if q.lower() in m["text"].lower()]
                self.assertEqual([hit["id"] for hit in self.cache.search(q)], expected)
            with self.assertRaises(ValueError):
                self.cache.search(" \n ")

    def test_search_is_bounded(self):
        self.snapshot(*(msg(str(n), "x" * 200 + "query" + "x" * 200, ts=n)
                        for n in range(150)))
        hits = self.cache.search("query")
        self.assertEqual(len(hits), 100)
        self.assertEqual([m["ts"] for m in hits], list(range(149, 49, -1)))
        self.assertIn("query", hits[0]["text"])
        self.assertLessEqual(len(hits[0]["text"]), 160)

    def test_media_paths_and_cached_status(self):
        self.snapshot(msg("m", "caption", media_type="image", cached=True))
        self.assertFalse(self.cache.messages("A")[0].get("cached"))
        self.assertEqual(self.cache.media_path("../", "a/b", "bad.command").suffix, ".bin")
        dest = self.cache.media_path("A", "m", "../../a.JpG")
        self.assertEqual(dest.suffix, ".jpg")
        self.assertTrue(dest.is_relative_to(self.path / "media"))
        dest.write_bytes(b"SYNTHETIC")
        self.cache.set_cached("A", "m", dest)
        self.assertTrue(self.cache.messages("A")[0]["cached"])
        self.cache.begin("demo", False)
        self.cache.apply({"messages": [msg("m", "new caption", media_type="image")]})
        self.cache.finish(mark(2))
        self.assertEqual(self.cache.cached_path("A", "m"), dest)
        with self.assertRaises(ValueError):
            self.cache.set_cached("B", "m", dest)
        dest.unlink()
        dest.symlink_to(self.path / "wa4e.sqlite3")
        self.assertIsNone(self.cache.cached_path("A", "m"))
        self.assertFalse(self.cache.messages("A")[0].get("cached"))
        with self.assertRaises(PermissionError):
            self.cache.media_path("A", "m", "a.jpg")

    def test_restored_full_snapshot_discards_stale_media_references(self):
        self.snapshot(msg("x", "before", media_type="image"), cp=30)
        path = self.cache.media_path("A", "x", "image.jpg")
        path.write_bytes(b"SYNTHETIC")
        self.cache.set_cached("A", "x", path)
        self.snapshot(msg("x", "after", media_type="image"), cp=2)
        self.assertEqual(self.cache.state()["checkpoint"], 2)
        self.assertIsNone(self.cache.cached_path("A", "x"))
        self.assertFalse(self.cache.search("before"))

    def test_private_cache_permissions(self):
        self.assertEqual(self.path.stat().st_mode & 0o777, 0o700)
        self.assertEqual((self.path / "wa4e.sqlite3").stat().st_mode & 0o777, 0o600)
        bad = self.path / "public"
        bad.mkdir()
        bad.chmod(0o755)
        with self.assertRaises(PermissionError):
            Cache(bad)
        self.assertEqual(bad.stat().st_mode & 0o777, 0o755)
        link = self.path / "link"
        link.symlink_to(self.path)
        with self.assertRaises(PermissionError):
            Cache(link)


if __name__ == "__main__":
    unittest.main()
