"""Offline checks for the local Python bridge. SPDX-License-Identifier: MIT"""

import json
import os
from pathlib import Path
import select
import socket
import sqlite3
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

from test_server import SCHEMA
from wa4e_server import Server, local_store

PYTHON = Path(__file__).resolve().parents[1] / "python"

# Refuse everything except the version and read-only account check. PATH in
# the child contains only this fixture, even if wacli and ssh are installed.
STUB = """#!/bin/sh
set -eu
printf '%s\\n' "$*" >> "$HOME/calls"
if [ "$#" -eq 1 ] && [ "$1" = --version ]; then
    echo 'wacli 0.26.1'
elif [ "$#" -eq 6 ] && [ "$1" = --store ] && [ "$2" = "$EXPECTED_STORE" ] &&
    [ "$3" = --read-only ] && [ "$4" = --json ] && [ "$5" = auth ] && [ "$6" = status ]; then
    echo "$ACCOUNT"
else
    echo 'private diagnostic' >&2
    exit 1
fi
"""


class LocalTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name)
        self.store = self.home / "paired store"
        self.store.mkdir()
        self.cli = self.home / "wacli"
        self.cli.write_text(STUB)
        self.cli.chmod(0o700)
        self.env = dict(HOME=tmp.name, PATH=tmp.name, WACLI_STORE_DIR=str(self.store),
                        EXPECTED_STORE=str(self.store),
                        ACCOUNT=json.dumps(dict(success=True, data=dict(
                            authenticated=True, linked_jid="10@s.whatsapp.net"))))
        db = sqlite3.connect(self.store / "wacli.db")
        try:
            db.executescript(SCHEMA)
        finally:
            db.close()

    def test_default_store_matches_wacli(self):
        legacy = self.home / ".wacli"
        linux = self.home / ".local/state/wacli"
        with patch.dict(os.environ, {"HOME": str(self.home)}, clear=True), \
                patch.object(sys, "platform", "linux"):
            self.assertEqual(local_store(), linux)
            legacy.mkdir()
            os.environ["XDG_STATE_HOME"] = "relative"
            self.assertEqual(local_store(), legacy)
            linux.mkdir(parents=True)
            self.assertEqual(local_store(), linux)
            os.environ["XDG_STATE_HOME"] = str(self.home / "custom")
            self.assertEqual(local_store(), self.home / "custom/wacli")
            with patch.object(sys, "platform", "darwin"):
                self.assertEqual(local_store(), legacy)
                os.environ["WACLI_STORE_DIR"] = str(self.store)
                self.assertEqual(local_store(), self.store)

    def start(self, *options):
        argv = [sys.executable, "-I", "-B", str(PYTHON / "wa4e_client.py"), "--local",
                "--cache", str(self.home / "cache"), "--allow-writes", *options]
        self.proc = subprocess.Popen(argv, env=self.env, bufsize=0,
                                     stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        self.addCleanup(self.stop)
        self.frame("ready")

    def stop(self):
        self.proc.stdin.close()
        self.proc.stdout.close()
        self.assertEqual(self.proc.wait(timeout=8), 0)

    def frame(self, event=None):
        self.assertTrue(select.select([self.proc.stdout], [], [], 8)[0], event)
        result = json.loads(self.proc.stdout.readline())
        if event:
            self.assertEqual(result.get("event"), event, result)
            return result["data"]
        return result["result"]

    def status(self):
        self.proc.stdin.write(b'{"id":1,"method":"status"}\n')
        return self.frame()

    def test_path_lookup_with_no_sync_owner_reads_archive(self):
        self.start()
        self.frame("cache.loading")
        self.assertFalse(self.frame("cache.synced")["writable"])
        self.assertIn("wacli sync --follow", self.status()["detail"])
        self.proc.stdin.write(b'{"id":2,"method":"chats.list"}\n')
        self.assertIn("Alice", [c["name"] for c in self.frame()])
        self.assertEqual((self.home / "calls").read_text().splitlines(),
                         ["--version", f"--store {self.store} --read-only --json auth status"])

    def test_explicit_paths_win_and_environment_blocks_writes(self):
        custom = self.home / "custom cli"
        self.cli.rename(custom)
        self.env.update(WACLI_STORE_DIR="/unused", WACLI_READONLY="1")
        with socket.socket(socket.AF_UNIX) as owner:
            path = self.store / ".send.sock"
            owner.bind(str(path))
            path.chmod(0o600)
            self.start("--wacli", str(custom), "--store", str(self.store))
            self.frame("cache.loading")
            self.assertFalse(self.frame("cache.synced")["writable"])
            self.assertIn("WACLI_READONLY", self.status()["detail"])
            for value in ("1", " True ", "ON", "yes", "0"):
                with patch.dict(os.environ, WACLI_READONLY=value):
                    local = Server(self.store, custom, True, local=True)
                    self.assertEqual(local._can_write(), value == "0")
                    self.assertTrue(Server(self.store, custom, True)._can_write())

    def test_missing_executable(self):
        self.start("--wacli", str(self.home / "missing"))
        self.assertIn("wa4e-wacli-program", self.frame("cache.offline")["error"])

    def test_missing_archive(self):
        missing = self.home / "other"
        self.start("--store", str(missing))
        self.assertIn("wa4e-wacli-store-directory", self.frame("cache.offline")["error"])
        self.assertFalse(missing.exists())

    def test_unpaired(self):
        self.env["ACCOUNT"] = '{"success":true,"data":{"authenticated":false}}'
        self.start()
        self.assertIn("wacli auth", self.frame("cache.offline")["error"])
        self.assertFalse(self.status()["paired"])

    def test_unreadable_account_hides_raw_diagnostics(self):
        self.env["ACCOUNT"] = "private diagnostic"
        self.start()
        error = self.frame("cache.offline")["error"]
        self.assertIn("wacli doctor", error)
        self.assertNotIn("private diagnostic", error)
        self.assertNotIn(str(self.store), error)

    def test_remote_defaults_and_rpc_paths_are_fixed(self):
        cli = self.home / ".local/bin/wacli"
        cli.parent.mkdir(parents=True)
        self.cli.rename(cli)
        store = self.home / ".local/state/wacli"
        store.parent.mkdir(parents=True)
        self.store.rename(store)
        self.env["EXPECTED_STORE"] = str(store)
        req = dict(id=7, method="sync", params=dict(local=True, wacli="/unused", store="/unused"))
        result = subprocess.run([sys.executable, "-I", "-B", str(PYTHON / "wa4e_server.py")],
                                input=json.dumps(req) + "\n", text=True, capture_output=True,
                                env=self.env, check=True, timeout=8)
        self.assertTrue(json.loads(result.stdout.splitlines()[-1])["result"]["authenticated"])


if __name__ == "__main__":
    unittest.main()
