"""Synthetic local-only tests for reply detection and watched questions."""
# SPDX-License-Identifier: MIT

import hashlib
from pathlib import Path
import sys
import tempfile
from types import SimpleNamespace
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "python"))
from wa4e_attention import attention_rows  # noqa: E402
from wa4e_cache import Cache  # noqa: E402
from wa4e_client import Client  # noqa: E402


class AttentionTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.cache = Cache(Path(tmp.name) / "private")
        self.addCleanup(self.cache.close)
        self.digest = hashlib.sha256(b"question").hexdigest()

    def evaluate(self, *messages, group=False, watch=False):
        rows = [dict({"chat_jid": "team", "id": str(index), "ts": 100 + index,
                      "row_order": index, "text": "hello", "from_me": False}, **msg)
                for index, msg in enumerate(messages)]
        self.cache.begin("demo", True)
        self.cache.apply({"chats": [{"jid": "team"}], "messages": rows})
        self.cache.finish(dict(store_id="demo", checkpoint=1, headers_hash="h", full=True))
        params = {"since": 100, "chats": [["team", group, self.digest if watch else "", 100]]}
        return attention_rows(self.cache.db, params)

    def test_offline_dispatch_uses_only_the_local_cache(self):
        self.evaluate({})
        calls = []
        client = SimpleNamespace(cache=self.cache, emit=calls.append)
        Client.request(client, {"id": 42, "method": "attention.list",
                                "params": {"since": 100, "chats": [["team", False, "", 0]]}})
        self.assertEqual(calls, [{"id": 42, "result": [{"jid": "team", "needs": 100}]}])

    def test_direct_meaningful_only_and_latest_answer(self):
        self.assertFalse(self.evaluate({"ts": 90}, {"text": " "}, {"is_reaction": True}))
        self.assertEqual(self.evaluate({"text": "", "media_type": "voice"},
                                       {"is_reaction": True, "from_me": True}),
                         [{"jid": "team", "needs": 100}])
        self.assertFalse(self.evaluate({}, {"from_me": True}))

    def test_group_needs_explicit_reply_not_a_name_match(self):
        parent = {"id": "question", "from_me": True, "ts": 20}
        reply = {"quoted_id": "question"}
        self.assertFalse(self.evaluate(parent, {}, group=True))
        self.assertFalse(self.evaluate(dict(parent, chat_jid="another"), reply, group=True))
        self.assertFalse(self.evaluate(dict(parent, from_me=False, sender_name="me"), reply,
                                       group=True))
        self.assertEqual(self.evaluate(parent, reply, {}, group=True),
                         [{"jid": "team", "needs": 101}])
        self.assertFalse(self.evaluate(parent, reply, {"from_me": True}, group=True))

    def test_only_the_correct_incoming_group_quote_closes_a_watch(self):
        question = {"id": "question", "from_me": True}
        reply = {"quoted_id": "question"}
        self.assertFalse(self.evaluate(question, {}, {"quoted_id": "unrelated"},
                                       dict(reply, is_reaction=True), dict(reply, from_me=True),
                                       group=True, watch=True))
        self.assertEqual(self.evaluate(question, reply, {}, group=True, watch=True),
                         [{"jid": "team", "needs": 101, "answered": self.digest}])
        self.assertEqual(self.evaluate(question, reply, {"from_me": True}, group=True, watch=True),
                         [{"jid": "team", "answered": self.digest}])

    def test_direct_watch_respects_ties_and_conflicting_quotes(self):
        question = {"id": "question", "from_me": True, "ts": 100}
        self.assertFalse(self.evaluate({}, question, watch=True))
        self.assertEqual(self.evaluate(question, {"ts": 100}, watch=True),
                         [{"jid": "team", "needs": 100, "answered": self.digest}])
        self.assertEqual(self.evaluate(question, {"quoted_id": "else"}, watch=True),
                         [{"jid": "team", "needs": 101}])

    def test_bound_and_parent_lookup_outside_recent_page(self):
        question = {"id": "question", "from_me": True}
        reply = {"quoted_id": "question"}
        self.assertFalse(self.evaluate(question, reply, *([{}] * 64), group=True))
        self.assertEqual(self.evaluate(question, *([{}] * 70), reply, group=True, watch=True),
                         [{"jid": "team", "needs": 171, "answered": self.digest}])
