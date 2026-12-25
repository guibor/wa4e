"""Install the release tarball in a temporary HOME. SPDX-License-Identifier: MIT"""

from contextlib import closing
import os
from pathlib import Path
import shutil
import sqlite3
import subprocess
import sys
import tarfile
import tempfile

from test_local import STUB
from test_server import SCHEMA


def smoke(archive, emacs, home):
    with tarfile.open(archive) as package:
        forbidden = {"wa4e-profile.json", "load-live.el", "reload.el", "wa-bridge"}
        for entry in package:
            if entry.uname or entry.gname or entry.uid or entry.gid or not entry.isfile():
                raise AssertionError(f"Unexpected release metadata: {entry.name}")
            if Path(entry.name).name in forbidden or entry.name.endswith((".elc", ".pyc")):
                raise AssertionError(f"Unexpected file in generic package: {entry.name}")

    store = home / "synthetic store"
    store.mkdir()
    with closing(sqlite3.connect(store / "wacli.db")) as db:
        db.executescript(SCHEMA)

    # No inherited Emacs, XDG, Python or wacli settings. Never run SSH or Go.
    tools = home / "bin"
    tools.mkdir()
    (tools / "python3").symlink_to(sys.executable)
    blocked = '#!/bin/sh\necho "$0" >> "$HOME/blocked"\nexit 1\n'
    for name, script in (("ssh", blocked), ("go", blocked), ("wacli", STUB)):
        program = tools / name
        program.write_text(script)
        program.chmod(0o700)

    env = {
        "HOME": str(home), "PATH": str(tools) + os.pathsep + os.defpath, "LANG": "C.UTF-8",
        "WA4E_TAR": str(archive), "WACLI_STORE_DIR": str(store), "EXPECTED_STORE": str(store),
        "ACCOUNT": '{"success":true,"data":{"authenticated":true,"linked_jid":"10@s.whatsapp.net"}}',
    }
    command = [emacs, "-Q", "--batch", "--eval",
               "(progn (require 'package) (setq package-archives nil) (package-initialize))"]
    subprocess.run([*command, "--eval", '(package-install-file (getenv "WA4E_TAR"))'],
                   env=env, cwd=home, check=True, timeout=60)

    # Restart with only the installed package available to the autoloader.
    test = Path(__file__).resolve().with_name("wa4e-package-smoke.el")
    subprocess.run([*command, "-l", test, "-f", "ert-run-tests-batch-and-exit"],
                   env=env, cwd=home, check=True, timeout=30)
    calls = (home / "calls").read_text().splitlines()
    if f"--store {store} --read-only --json auth status" not in calls:
        raise AssertionError(f"Missing read-only wacli auth status check: {calls}")
    if (home / "blocked").exists():
        raise AssertionError((home / "blocked").read_text())


if __name__ == "__main__":
    archive, emacs = sys.argv[1:]
    program = shutil.which(emacs)
    if not program:
        sys.exit(f"Emacs executable not found: {emacs}")
    with tempfile.TemporaryDirectory(prefix="wa4e-package-") as directory:
        smoke(Path(archive).resolve(), Path(program).absolute(), Path(directory).resolve())
