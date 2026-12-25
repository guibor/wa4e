#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Local wa4e bridge. One worker reads a local or SSH wacli archive into SQLite."""
import argparse
import base64
import contextlib
import fcntl
import hashlib
import json
import os
from pathlib import Path
import queue
import re
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import uuid

# Isolated Python omits the script directory. Use the installed siblings only.
if sys.flags.isolated or getattr(sys.flags, "safe_path", False):
    sys.path.insert(0, str(Path(__file__).resolve().parent))

from wa4e_cache import Cache

WRITE = {"message.send", "message.react", "chat.read", "chat.unread", "chat.mark_batch"}
REMOTE = WRITE | {"contacts.search", "media.download"}
MAX_MEDIA = 25 * 1024 * 1024
MAX_FRAME = 40 * 1024 * 1024
SERVER = Path(__file__).resolve().with_name("wa4e_server.py")


class Rejected(Exception):
    """A request was refused. The transport is still usable."""


def encode(obj):
    return (json.dumps(obj, ensure_ascii=False, separators=(",", ":")) + "\n").encode()


def command(args, private):
    """Build an argv. User input and message content never enter a remote shell."""
    if args.local:
        argv = [sys.executable, "-I", "-B", str(SERVER), "--local"]
        for name in ("wacli", "store"):
            value = getattr(args, name, None)
            if value is not None:
                if not value:
                    raise ValueError("Empty local path")
                argv += ["--" + name, str(value)]
    else:
        if getattr(args, "wacli", None) is not None or getattr(args, "store", None) is not None:
            raise ValueError("Local wacli options require --local")
        if not re.fullmatch(r"(?:[A-Za-z0-9_][\w.-]*@)?[A-Za-z0-9_][\w.-]*",
                            args.host, re.ASCII):
            raise ValueError("Invalid SSH destination")
        argv = ["ssh", "-T", "-a", "-x", "-C", "-S", "none",
                "-oBatchMode=yes", "-oStrictHostKeyChecking=yes",
                "-oClearAllForwardings=yes", "-oConnectTimeout=12",
                "-oServerAliveInterval=15", "-oServerAliveCountMax=2"]
        if args.host_key:
            if not re.fullmatch(r"ssh-ed25519 [A-Za-z0-9+/]+=*", args.host_key):
                raise ValueError("Invalid host public key")
            known = Path(private) / "known_hosts"
            known.write_text("wa4e-pinned " + args.host_key + "\n", encoding="ascii")
            argv += ["-oHostKeyAlias=wa4e-pinned", "-oCheckHostIP=no",
                     "-oHostKeyAlgorithms=ssh-ed25519", "-oVerifyHostKeyDNS=no",
                     "-oGlobalKnownHostsFile=/dev/null", "-oUpdateHostKeys=no",
                     f"-oUserKnownHostsFile={known}"]
        if getattr(args, "identities_only", False):
            argv.append("-oIdentitiesOnly=yes")
        if args.identity:
            argv += ["-i", str(Path(args.identity).expanduser())]
        argv += [args.host, ".local/bin/wa4e-server"]
    if args.allow_writes:
        argv.append("--allow-writes")
    return argv


def backup_route(args, argv):
    """Change only OpenSSH's network hostname, retaining the login and pin."""
    name = args.fallback_hostname
    if not name:
        return None
    if (args.local or not args.host_key or
            not re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9.-]*", name)):
        raise ValueError("A backup hostname requires a pinned SSH profile")
    primary = args.host.rsplit("@", 1)[-1]
    return primary, [argv[0], "-oHostName=" + name, *argv[1:]]


class Link:
    """One ordered, bounded, newline-delimited RPC stream for a single account."""
    def __init__(self, argv):
        self.serial = 0
        self.received = False
        self.ssh_error = None
        self.drain = None
        self.proc = subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                     stderr=(subprocess.PIPE if Path(argv[0]).name == "ssh"
                                             else subprocess.DEVNULL))
        if self.proc.stderr:
            self.drain = threading.Thread(target=self._drain_ssh, daemon=True)
            self.drain.start()

    def _drain_ssh(self):
        # Keep draining even after a match, so stderr never blocks the RPC
        # stream. Only fixed descriptions may reach Emacs, never SSH output.
        tail = b""
        with self.proc.stderr as stream:
            while chunk := stream.read1(4096):
                if self.received:
                    tail = b""
                    continue
                data = tail + chunk.lower()
                if b"host key verification failed" in data or b"remote host identification has changed" in data:
                    self.ssh_error = "SSH host key verification failed. Verify the server key"
                elif not self.ssh_error and (b"permission denied (publickey" in data
                                              or b"too many authentication failures" in data):
                    self.ssh_error = "SSH login denied. Check the authorized key and ssh-add"
                tail = data[-64:]

    def close(self):
        p = self.proc
        if p.poll() is None:
            p.terminate()
            try:
                p.wait(timeout=2)
            except subprocess.TimeoutExpired:
                p.kill()
                p.wait()
        p.stdout.close()
        if self.drain:
            self.drain.join(timeout=0.25)
        # A broken write may leave buffered bytes. Never let flush-on-close
        # stop the worker from reconnecting to perform a fresh sync.
        with contextlib.suppress(OSError):
            p.stdin.close()

    def call(self, method, params, on_part=None):
        self.serial += 1
        p = self.proc
        # Bound a silent peer even on a half-open TCP connection. Discard
        # the whole connection on timeout, never reuse it for a later action.
        timer = threading.Timer(180 if method == "sync" else 70, p.kill)
        timer.daemon = True
        timer.start()
        try:
            p.stdin.write(encode({"id": self.serial, "method": method, "params": params}))
            p.stdin.flush()
            while True:
                line = p.stdout.readline(MAX_FRAME + 1)
                if line:
                    self.received = True
                if len(line) > MAX_FRAME or not line.endswith(b"\n"):
                    raise ConnectionError("Server connection lost")
                frame = json.loads(line)
                if frame.get("id") != self.serial:
                    raise ConnectionError("Unexpected server reply")
                if frame.get("error"):
                    raise Rejected(str(frame["error"])[:240])
                if "part" not in frame:
                    return frame["result"]
                if on_part is None:
                    raise ConnectionError("Unexpected streaming response")
                on_part(frame["part"])
        except ConnectionError:
            if self.drain and not self.received:
                self.drain.join(timeout=0.25)
                if self.ssh_error:
                    raise Rejected(self.ssh_error) from None
            raise
        finally:
            timer.cancel()


class Client:
    """A local reader, a separate SQLite writer and a long-lived sync process."""
    def __init__(self, directory, argv, interval, allow_writes, emit, backup=None, *, local=False):
        self.directory = directory
        self.local = local
        self.cache = Cache(directory)
        self.argv = argv
        self.backup = backup
        self.on_backup = False
        self.interval = interval
        self.allow_writes = allow_writes
        self.emit = emit
        self.stop = threading.Event()
        self.jobs = queue.Queue(maxsize=1)
        # Request numbers are ephemeral and must never cross a restart.
        # All durable reconciliation data lives in the private SQLite cache.
        self.checks = {}
        self.check_offset = 0
        self.image_send = False
        self.send_receipts = False
        self.guard = threading.Lock()
        self.online = False
        self.writable = False
        self.last_ok = None
        self.detail = "Connecting"
        self.link = None
        self.worker = threading.Thread(target=self._run, daemon=True, name="wa4e-sync")

    def start(self):
        self.emit({"event": "ready", "data": {"cache": True, "paired": True}})
        self.worker.start()

    def close(self):
        self.stop.set()
        self.refresh()
        link = self.link
        if link and link.proc.poll() is None:
            link.proc.terminate()
        self.worker.join(timeout=4)
        self.cache.close()

    def refresh(self):
        try:
            self.jobs.put_nowait(None)
        except queue.Full:
            pass

    def status(self):
        with self.guard:
            return {"cache": True, "connected": self.online, "writable": self.writable,
                    "synced": self.last_ok is not None, "last_ok": self.last_ok,
                    "updated": self.cache.last_update(), "detail": self.detail,
                    "paired": self.cache.state()["store_id"] is not None}

    def request(self, req):
        """Always serve navigation, pagination and search from this machine."""
        method = req["method"]
        params = req.get("params") or {}
        if method == "status":
            result = self.status()
        elif method == "chats.list":
            result = self.cache.chats()
        elif method == "messages.list":
            result = self.cache.messages(params["jid"], params.get("limit", 60),
                                         params.get("before_id"), params.get("through_id"),
                                         params.get("after_id"))
        elif method == "messages.search":
            result = self.cache.search(params["query"])
        elif method == "attention.list":
            from wa4e_attention import attention_rows
            result = attention_rows(self.cache.db, params)
        elif method == "outbox.list":
            result = self.cache.sends(offset=max(0, int(params.get("offset", 0))))
        elif method == "message.status":
            result = self.cache.receipt(params["attempt_id"], params["jid"])
            # A restored cache may predate an Outbox snapshot. Only look up
            # the ID on demand, never submit another message as a probe.
            if result["status"] == "unknown":
                with self.guard:
                    if self.online and self.send_receipts:
                        try:
                            self.jobs.put_nowait((req, self.link, time.monotonic()))
                            return
                        except queue.Full:
                            pass
        elif method == "drafts.check":
            # Old drafts have no reliable dispatch time. Only suggest matches
            # to the user, never use these results as automatic receipts.
            now = int(time.time())
            result = []
            for draft in params["drafts"]:
                hit = self.cache.sent_match(draft["jid"], draft["digest"],
                                            draft.get("reply_to"), now - 7 * 86400, now + 5)
                if hit:
                    result.append(hit)
        elif method == "cache.sync":
            self.refresh()
            result = True
        elif method in REMOTE:
            if method == "media.download":
                path = self.cache.cached_path(params["jid"], params["id"])
                if path:
                    self.emit({"id": req["id"], "result": {"path": str(path)}})
                    return
            with self.guard:
                if not self.online:
                    raise Rejected("Offline. This action was not submitted")
                if method in WRITE and not self.writable:
                    raise Rejected("Read-only session. Check wa4e-status")
                # Never spool a send for a later connection.
                try:
                    self.jobs.put_nowait((req, self.link, time.monotonic()))
                except queue.Full:
                    raise Rejected("Server busy. Action not submitted") from None
            return
        else:
            raise Rejected("Unsupported operation for the wacli backend")
        self.emit({"id": req["id"], "result": result})

    def _sync(self, db):
        previous = db.state()
        pending = db.sends(pending=True, offset=self.check_offset)
        if not pending and self.check_offset:
            self.check_offset = 0
            pending = db.sends(pending=True)
        if pending:
            # A single read-only batch piggybacks on each snapshot. Older
            # helpers ignore the extra parameter and still return the archive.
            self.check_offset = self.check_offset + 128 if len(pending) == 128 else 0
            previous["attempts"] = [r["attempt_id"] for r in pending]
        started = False
        total = 0
        def accept(part):
            nonlocal started, total
            if not started:
                if not isinstance(part.get("full"), bool) or not part.get("store_id"):
                    raise ConnectionError("Missing snapshot header")
                db.begin(part["store_id"], part["full"])
                started = True
                if part["full"]:
                    self.emit({"event": "cache.loading", "data": {"count": 0}})
            else:
                db.apply(part)
                n = len(part.get("messages", []))
                if n and total // 5000 != (total + n) // 5000:
                    self.emit({"event": "cache.loading", "data": {"count": total + n}})
                total += n
        try:
            result = self.link.call("sync", previous, accept)
            if not started or not result.get("authenticated"):
                raise Rejected("Server archive unavailable or unpaired")
            changed = db.finish(result)
        except Exception:
            if started:
                db.rollback()
            raise
        writable = bool(result.get("writable") and self.allow_writes)
        full = bool(result["full"])
        headers = previous["headers_hash"] != result["headers_hash"]
        with self.guard:
            announce = not self.online or self.writable != writable
            self.online = True
            self.last_ok = int(time.time())
            self.writable = writable
            self.image_send = result.get("image_send") is True
            self.send_receipts = result.get("send_receipts") is True
            self.detail = "Synced" if writable else "Synced (read only)"
            if self.local and self.allow_writes and not writable:
                self.detail += (" via WACLI_READONLY" if result.get("read_only_env") else
                                ". For writes, run wacli sync --follow for this store")
            if self.on_backup:
                self.detail += " via backup hostname"
        if full or headers or changed or announce or total >= 5000:
            self.emit({"event": "cache.synced",
                       "data": {"writable": writable, "full": full,
                                "headers": headers or full, "changed": sorted(changed or [])}})
        if pending:
            self._reconcile(db, pending, result.get("receipts", []))

    def _reconcile(self, db, pending, receipts):
        """After commit, recover even if the previous process died after sync."""
        by_id = {r["attempt_id"]: r for r in receipts}
        for check in pending:
            attempt = check["attempt_id"]
            remote = by_id.get(attempt)
            mid = error = ts = None
            if remote:
                if any(remote.get(k) != check[k] for k in
                       ("jid", "digest", "reply_to", "image_digest")):
                    continue  # Attempt ID collision. Never consume another receipt.
                if remote.get("status") == "sent":
                    mid = remote.get("id")
                    if not isinstance(mid, str) or not mid.strip():
                        continue
                elif remote.get("status") == "failed":
                    error = remote.get("error") or "Not sent. Refused before dispatch"
            if not mid and not error:
                hit = db.sent_copy(check)
                if not hit:
                    continue
                mid, ts = hit["id"], hit["ts"]
            db.finish_send(attempt, mid=mid, error=error)
            data = db.receipt(attempt, check["jid"])
            if ts:
                data["ts"] = ts
            if attempt in self.checks:
                rid, legacy = self.checks.pop(attempt)
                data["request_id"] = rid
                if legacy and mid:
                    # Old Emacs has no attempt ID. Its draft must still match
                    # the live request number, including remote-only receipts.
                    data = dict(jid=check["jid"], id=mid, request_id=rid)
                    if ts is not None:
                        data["ts"] = ts
            self.emit({"event": "message.confirmed" if mid else "message.failed",
                       "data": data})

    @staticmethod
    def _start_send(db, params):
        attempt = params.setdefault("attempt_id", uuid.uuid4().hex)
        if not isinstance(attempt, str) or not re.fullmatch(
                r"[a-fA-F0-9]{32,64}|[a-fA-F0-9]{8}(?:-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12}", attempt):
            raise Rejected("Not sent. Invalid send attempt ID")
        image = "image_png" in params
        text = params.get("caption", "") if image else params.get("text")
        if not isinstance(text, str) or (image and not isinstance(params["image_png"], str)):
            raise Rejected("Not sent. Invalid message")
        digest = hashlib.sha256(text.encode()).hexdigest()
        image_digest = hashlib.sha256(params["image_png"].encode()).hexdigest() if image else None
        try:
            accepted = db.start_send(attempt, params["jid"], digest,
                                     params.get("reply_to"), image_digest)
        except Exception:
            raise Rejected("Not sent. Could not save a local receipt") from None
        if not accepted:
            raise Rejected("Operation unconfirmed. Attempt already exists. Check the Outbox")
        return attempt

    def _action(self, job, db):
        req, link, when = job
        method = req["method"]
        params = dict(req.get("params") or {})
        params["store_id"] = db.state()["store_id"]
        attempt = None
        try:
            if link is not self.link or time.monotonic() - when > 8:
                raise Rejected("Request expired before dispatch. Action not submitted")
            if method in WRITE and not self.writable:
                raise Rejected("Read-only session. Action not submitted")
            if method == "message.send":
                legacy = "attempt_id" not in params
                attempt = self._start_send(db, params)
                # Old callers use transient request IDs. Modern callers can
                # always recover by durable attempt ID after an eviction.
                if len(self.checks) >= 256:
                    self.checks.pop(next(iter(self.checks)))
                self.checks[attempt] = req["id"], legacy
                if "image_png" in params and not self.image_send:
                    raise Rejected("Not sent. Update the wa4e server for image sending")
            result = link.call(method, params)
            if attempt:
                if (not isinstance(result, dict) or result.get("sent") is not True
                        or not isinstance(result.get("id"), str) or not result["id"].strip()
                        or result.get("chat_jid") != params["jid"]
                        or result.get("attempt_id", attempt) != attempt):
                    raise Rejected("Operation unconfirmed. Check WhatsApp before retrying")
                db.finish_send(attempt, mid=result["id"])
                self.checks.pop(attempt, None)
                result["attempt_id"] = attempt
            if method == "media.download":
                result = self._save_media(db, params, result)
        except Rejected as exc:
            if attempt and str(exc).startswith("Not sent."):
                db.finish_send(attempt, error=str(exc))
                self.checks.pop(attempt, None)
            self.emit({"id": req["id"], "error": str(exc)})
        except Exception:
            self.emit({"id": req["id"], "error": "Interrupted. Check WhatsApp before retrying"})
            raise
        else:
            self.emit({"id": req["id"], "result": result})

    @staticmethod
    def _save_media(db, params, result):
        body = base64.b64decode(result["data"], validate=True)
        if not body or len(body) > MAX_MEDIA:
            raise Rejected("Empty or oversized attachment")
        jid, mid = params["jid"], params["id"]
        path = db.media_path(jid, mid, result["filename"])
        with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as tmp:
            try:
                tmp.write(body)
                tmp.close()
                os.replace(tmp.name, path)
            finally:
                Path(tmp.name).unlink(missing_ok=True)
        db.set_cached(jid, mid, path)
        return {"path": str(path)}

    def _offline(self, detail):
        with self.guard:
            notify = self.online or self.detail != detail
            self.online = self.writable = False
            self.detail = detail
            try:
                job = self.jobs.get_nowait()
            except queue.Empty:
                job = None
        if notify:
            self.emit({"event": "cache.offline", "data": {"error": detail}})
        if job:
            self.emit({"id": job[0]["id"], "error": "Disconnected before dispatch"})

    def _connect(self, db):
        """Try a pinned alternate DNS name only during the initial read."""
        self.on_backup = False
        self.link = Link(self.argv)
        try:
            self._sync(db)
            return
        except ConnectionError:
            if not self.backup or self.link.received or self.stop.is_set():
                raise
            # No extra DNS check on healthy connections. If the primary
            # resolves, preserve SSH authentication and connectivity errors.
            primary, alternate = self.backup
            try:
                socket.getaddrinfo(primary, None, type=socket.SOCK_STREAM)
            except socket.gaierror:
                pass
            else:
                raise
            if self.stop.is_set():
                raise
        self.link.close()
        self.on_backup = True
        self.link = Link(alternate)
        self._sync(db)

    def _run(self):
        # SQLite connections belong to their creating thread.
        try:
            db = Cache(self.directory)
        except Exception:
            self._offline("Cannot open local cache for synchronization")
            return
        delay = 2
        try:
            while not self.stop.is_set():
                try:
                    self._connect(db)
                    delay = 2
                    due = time.monotonic() + self.interval
                    while not self.stop.is_set():
                        try:
                            job = self.jobs.get(timeout=max(0, due - time.monotonic()))
                        except queue.Empty:
                            job = None
                        if self.stop.is_set():
                            return
                        if job:
                            self._action(job, db)
                            if job[0]["method"] not in WRITE and time.monotonic() < due:
                                continue
                        self._sync(db)
                        due = time.monotonic() + self.interval
                except Rejected as exc:
                    self._offline(str(exc))
                except (ConnectionError, OSError):
                    self._offline("Connection lost. Check the local Python helper" if self.local else
                                  "Connection lost. Check SSH access and the server helper")
                except Exception:
                    self._offline("Sync failed. Check the local wacli store and cache" if self.local else
                                  "Sync failed. Check the server version and local cache")
                finally:
                    if self.link:
                        self.link.close()
                        self.link = None
                if not self.stop.is_set():
                    try:
                        self.jobs.get(timeout=delay)
                    except queue.Empty:
                        pass
                    delay = min(60, delay * 2)
        finally:
            db.close()


def main():
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cache", required=True, type=Path)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--host")
    mode.add_argument("--local", action="store_true")
    parser.add_argument("--wacli", help="Local wacli executable (default: wacli on PATH)")
    parser.add_argument("--store", help="Local archive directory (default: wacli's store)")
    parser.add_argument("--host-key")
    parser.add_argument("--fallback-hostname")
    parser.add_argument("--identity")
    parser.add_argument("--identities-only", action="store_true",
                        help="Limit SSH to explicitly configured identities")
    parser.add_argument("--interval", type=int, default=5)
    parser.add_argument("--allow-writes", action="store_true")
    args = parser.parse_args()
    output_lock = threading.Lock()

    def emit(data):
        with output_lock:
            sys.stdout.buffer.write(encode(data))
            sys.stdout.buffer.flush()

    with tempfile.TemporaryDirectory(prefix="wa4e-ssh-") as private:
        try:
            argv = command(args, private)
            client = Client(args.cache, argv, max(2, args.interval), args.allow_writes,
                            emit, backup_route(args, argv), local=args.local)
        except Exception:
            detail = ("Check Python, local wacli settings and private cache directory (0700)"
                      if args.local else "Check Python, SSH settings and private cache directory (0700)")
            emit({"event": "fatal", "data": {"error": detail}})
            return 1
        # One sync writer per profile. Prevent competing processes from
        # applying the same archive's updates in different orders.
        lock = os.open(args.cache / "sync.lock", os.O_CREAT | os.O_WRONLY | os.O_NOFOLLOW, 0o600)
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            emit({"event": "fatal", "data": {"error": "This cache is in use by another wa4e session"}})
            return 1

        def terminate(*_):
            raise SystemExit(0)

        signal.signal(signal.SIGTERM, terminate)
        client.start()
        try:
            for line in sys.stdin.buffer:
                req = {}
                try:
                    req = json.loads(line)
                    client.request(req)
                except Rejected as exc:
                    emit({"id": req["id"], "error": str(exc)})
                except (KeyError, TypeError, ValueError, AttributeError):
                    emit({"id": req.get("id") if isinstance(req, dict) else None,
                          "error": "Invalid local request"})
                except Exception:
                    emit({"id": req.get("id"), "error": "Local cache request failed"})
        finally:
            client.close()
            os.close(lock)
    return 0


if __name__ == "__main__":
    sys.exit(main())
