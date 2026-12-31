# /// script
# requires-python = ">=3.14"
# dependencies = ["websockets==17.4"]
# ///
"""Observe human approval waits through Codex's existing metadata-only endpoint."""

import fcntl
import hashlib
import json
import os
import re
import subprocess
import sys
import time
from pathlib import Path

from websockets.exceptions import WebSocketException
from websockets.sync.client import unix_connect

RPC_TIMEOUT = 2.0
UUID = re.compile(r"[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}\Z")


class StatusUnavailable(Exception):
    pass


class Client:
    def __init__(self, path, on_status):
        self.on_status = on_status
        self.ws = unix_connect(
            str(path),
            uri="ws://localhost",
            open_timeout=RPC_TIMEOUT,
            close_timeout=0.2,
            ping_interval=None,
            max_size=1_048_576,
            max_queue=16,
        )
        self.sequence = 0
        try:
            self.request(
                "initialize",
                {"clientInfo": {"name": "codex-backend", "version": "1.0"}},
            )
            self.ws.send(json.dumps({"method": "initialized"}))
        except Exception:
            self.close()
            raise

    def close(self):
        self.ws.close()

    def request(self, method, params):
        self.sequence += 1
        deadline = time.monotonic() + RPC_TIMEOUT
        self.ws.send(
            json.dumps({"id": self.sequence, "method": method, "params": params})
        )
        while True:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise StatusUnavailable("metadata request timed out")
            response = self.receive(remaining)
            if "method" in response:
                continue
            if type(response.get("id")) is not int or response["id"] != self.sequence:
                continue
            result = response.get("result")
            if "error" in response or not isinstance(result, dict):
                raise StatusUnavailable("unsupported metadata request")
            return result

    def receive(self, timeout):
        response = json.loads(self.ws.recv(timeout=timeout))
        if not isinstance(response, dict):
            raise StatusUnavailable("invalid metadata response")
        if response.get("method") == "thread/status/changed":
            params = response.get("params")
            if not isinstance(params, dict) or not valid_thread(params.get("threadId")):
                raise StatusUnavailable("invalid status notification")
            status = params.get("status")
            waiting = False if status == {"type": "notLoaded"} else parse_status(status)
            self.on_status(params["threadId"], waiting)
        return response

    def loaded(self):
        ids = set()
        cursor = None
        cursors = set()
        while True:
            params = {} if cursor is None else {"cursor": cursor}
            result = self.request("thread/loaded/list", params)
            data = result.get("data")
            if not isinstance(data, list) or not all(valid_thread(tid) for tid in data):
                raise StatusUnavailable("invalid loaded thread list")
            ids.update(data)
            cursor = result.get("nextCursor")
            if cursor is None:
                return ids
            if not isinstance(cursor, str) or not cursor or cursor in cursors:
                raise StatusUnavailable("invalid loaded thread cursor")
            cursors.add(cursor)

    def status(self, thread_id):
        result = self.request(
            "thread/read", {"threadId": thread_id, "includeTurns": False}
        )
        thread = result.get("thread")
        if not isinstance(thread, dict) or thread.get("id") != thread_id:
            raise StatusUnavailable("wrong thread in metadata response")
        waiting = parse_status(thread.get("status"))
        cwd = thread.get("cwd", "")
        if not isinstance(cwd, str):
            raise StatusUnavailable("invalid thread directory")
        return waiting, cwd


def valid_thread(value):
    return isinstance(value, str) and UUID.fullmatch(value) is not None


def parse_status(status):
    if not isinstance(status, dict):
        raise StatusUnavailable("missing thread status")
    kind = status.get("type")
    if kind in ("idle", "systemError"):
        return False
    if kind == "active":
        flags = status.get("activeFlags")
        if isinstance(flags, list) and all(
            flag in ("waitingOnApproval", "waitingOnUserInput") for flag in flags
        ):
            return "waitingOnApproval" in flags
    raise StatusUnavailable("thread status is unavailable or unsupported")


def notify(script, event, cwd=""):
    subprocess.run(
        [script, json.dumps({"type": event, "cwd": cwd})],
        check=False,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        timeout=3,
    )


def warn(script, delay, started, cwd=""):
    time.sleep(max(0, started + delay - time.monotonic()))
    notify(script, "codex-approval-unverified", cwd)


def lock_file(path):
    fd = os.open(path, os.O_CREAT | os.O_RDWR | os.O_CLOEXEC | os.O_NOFOLLOW, 0o600)
    os.fchmod(fd, 0o600)
    return fd


class Observer:
    def __init__(self, script, delay):
        self.script = script
        self.delay = delay
        self.pending = {}

    def read(self, client, thread_id):
        previous = self.pending.get(thread_id)
        waiting, cwd = client.status(thread_id)
        if self.pending.get(thread_id) is previous or waiting:
            self.on_status(thread_id, waiting)
        return waiting, cwd

    def on_status(self, thread_id, waiting):
        if waiting:
            self.pending.setdefault(
                thread_id, {"since": time.monotonic(), "notified": False}
            )
        else:
            # Clear even during an RPC so a later wait receives its own debounce.
            self.pending.pop(thread_id, None)

    def snapshot(self, client, required_thread=None):
        loaded = client.loaded()
        if required_thread is not None and required_thread not in loaded:
            raise StatusUnavailable("hook thread is not loaded in this Codex server")
        for thread_id in loaded:
            try:
                self.read(client, thread_id)
            except StatusUnavailable:
                if thread_id == required_thread or thread_id in client.loaded():
                    raise
                self.on_status(thread_id, False)
                continue

    def run(self, client):
        resync = time.monotonic() + 30
        while True:
            now = time.monotonic()
            if now >= resync:
                self.snapshot(client)
                resync = time.monotonic() + 30
            for tid, episode in list(self.pending.items()):
                if (
                    episode["notified"]
                    or time.monotonic() < episode["since"] + self.delay
                ):
                    continue
                try:
                    waiting, cwd = self.read(client, tid)
                except StatusUnavailable:
                    if tid in client.loaded():
                        raise
                    self.on_status(tid, False)
                    continue
                # A clear/rearm broadcast received during the RPC invalidates this episode.
                if waiting and self.pending.get(tid) is episode:
                    notify(self.script, "codex-approval-needed", cwd)
                    episode["notified"] = True
            deadlines = [
                episode["since"] + self.delay
                for episode in self.pending.values()
                if not episode["notified"]
            ]
            timeout = max(0, min([resync, *deadlines]) - time.monotonic())
            try:
                client.receive(timeout)
            except TimeoutError:
                pass


def observe(socket, thread_id, script, delay):
    observer = Observer(script, delay)
    started = time.monotonic()
    failures = 0
    established = False
    while True:
        client = None
        healthy_since = None
        try:
            client = Client(socket, observer.on_status)
            observer.snapshot(client, thread_id if not established else None)
            established = True
            healthy_since = time.monotonic()
            observer.run(client)
        except (
            OSError,
            ValueError,
            StatusUnavailable,
            WebSocketException,
            subprocess.SubprocessError,
        ):
            if client is not None:
                client.close()
            if healthy_since is not None and time.monotonic() - healthy_since >= 30:
                failures = 0
            failures += 1
            if failures >= 3:
                warn(script, delay, started)
                return
            # A gap can hide a resolved prompt and a new one. Rebuild every observed episode.
            observer.pending.clear()
            time.sleep(1)


def verify_trigger(socket, thread_id, script, delay):
    started = time.monotonic()
    for attempt in range(3):
        client = None
        try:
            client = Client(socket, lambda *_: None)
            if thread_id not in client.loaded():
                raise StatusUnavailable(
                    "hook thread is not loaded in this Codex server"
                )
            client.status(thread_id)
            return
        except (
            OSError,
            ValueError,
            StatusUnavailable,
            WebSocketException,
            subprocess.SubprocessError,
        ):
            if attempt == 2:
                warn(script, delay, started)
                return
            time.sleep(1)
        finally:
            if client is not None:
                client.close()


def main():
    thread_id, script, raw_delay = sys.argv[1:]
    delay = float(raw_delay)
    started = time.monotonic()
    if not valid_thread(thread_id):
        warn(script, delay, started)
        return
    cache = Path(os.environ.get("XDG_CACHE_HOME", str(Path.home() / ".cache")))
    cache = cache / "agent-notify" / "codex-approvals"
    cache.mkdir(mode=0o700, parents=True, exist_ok=True)
    if cache.is_symlink() or cache.stat().st_uid != os.getuid():
        raise StatusUnavailable("unsafe cache directory")
    cache.chmod(0o700)
    socket = Path(os.environ.get("CODEX_HOME", str(Path.home() / ".codex")))
    socket = socket.resolve() / "app-server-control" / "app-server-control.sock"
    endpoint = hashlib.sha256(os.fsencode(socket)).hexdigest()
    worker = lock_file(cache / f"{endpoint}.lock")
    try:
        try:
            fcntl.flock(worker, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            verify_trigger(socket, thread_id, script, delay)
            return
        observe(socket, thread_id, script, delay)
    finally:
        os.close(worker)


if __name__ == "__main__":
    main()
