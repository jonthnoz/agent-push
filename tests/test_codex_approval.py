"""Exercise the installed hook against a local Codex metadata endpoint, never a phone."""

import json
import os
from pathlib import Path
import subprocess
import tempfile
import threading
import time
import uuid

import pytest
from websockets.sync.server import unix_serve


ROOT = Path(__file__).resolve().parents[1]
THREAD = str(uuid.uuid4())
OTHER = str(uuid.uuid4())
ACTIVE = {"type": "active", "activeFlags": []}
WAITING = {"type": "active", "activeFlags": ["waitingOnApproval"]}
IDLE = {"type": "idle"}


def wait_for(predicate, timeout=8):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if predicate():
            return
        time.sleep(0.03)
    assert predicate(), "timed out waiting for hook outcome"


class Endpoint:
    def __init__(self, path):
        self.started = time.monotonic()
        self.status = lambda _thread, _elapsed: ACTIVE
        self.requests = []
        self.reads = []
        self.connections = 0
        self.fault = None
        self.server = unix_serve(self.handle, str(path))
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()

    def handle(self, ws):
        self.connections += 1
        try:
            for raw in ws:
                request = json.loads(raw)
                self.requests.append(request)
                method = request["method"]
                if method == "initialized":
                    continue
                if method == "initialize":
                    ws.send(json.dumps({"id": request["id"], "result": {}}))
                    continue
                assert method == "thread/read", request
                tid = request["params"]["threadId"]
                elapsed = time.monotonic() - self.started
                self.reads.append((tid, elapsed))
                if self.fault == "disconnect":
                    return
                if self.fault == "unsupported":
                    ws.send(json.dumps({"id": request["id"], "error": {"code": -32601}}))
                    continue
                if self.fault == "noise":
                    while True:
                        ws.send(json.dumps({"method": "irrelevant", "params": {}}))
                        time.sleep(0.01)
                thread = {
                    "id": OTHER if self.fault == "wrong-id" else tid,
                    "cwd": "/projects/actual-thread",
                    "status": self.status(tid, elapsed),
                }
                if self.fault == "malformed":
                    thread["status"] = {"type": "active", "activeFlags": "waitingOnApproval"}
                ws.send(json.dumps({"id": request["id"], "result": {"thread": thread}}))
        except Exception:
            # Disconnects are expected when a detached observer finishes or times out.
            pass

    def close(self):
        self.server.shutdown()
        self.thread.join(timeout=3)


@pytest.fixture
def hook(tmp_path):
    config = tmp_path / "config.env"
    config.write_text('BARK_URL="https://example.invalid/device"\nNOTIFY_DELAY=1\n')
    binary = tmp_path / "bin"
    binary.mkdir()
    curl = binary / "curl"
    curl.write_text(
        "#!/usr/bin/env bash\nset -euo pipefail\n"
        "while [ \"$#\" -gt 0 ]; do\n"
        "  if [ \"$1\" = -d ]; then printf '%s\\n' \"$2\" >> \"$PUSH_LOG\"; exit 0; fi\n"
        "  shift\ndone\n"
    )
    curl.chmod(0o755)
    # Unix sockets have a short path limit; pytest's per-test path is too long.
    socket_home = tempfile.TemporaryDirectory(prefix="ap-socket-")
    codex = Path(socket_home.name)
    socket_dir = codex / "app-server-control"
    socket_dir.mkdir(parents=True)
    endpoint = Endpoint(socket_dir / "app-server-control.sock")
    log = tmp_path / "pushes"
    env = os.environ | {
        "AGENT_NOTIFY_CONFIG": str(config),
        "CODEX_HOME": str(codex),
        "HOME": str(tmp_path),
        "XDG_CACHE_HOME": str(tmp_path / "cache"),
        "PATH": f"{binary}:{os.environ['PATH']}",
        "PUSH_LOG": str(log),
    }

    class Hook:
        server = endpoint

        def delay(self, seconds):
            config.write_text(f'BARK_URL="https://example.invalid/device"\nNOTIFY_DELAY={seconds}\n')

        def start(self, tid=THREAD, **fields):
            payload = {"hook_event_name": "PermissionRequest", "session_id": tid,
                       "cwd": "/misleading-hook", "tool_name": "Bash",
                       "tool_input": {"command": "not the pending request"}} | fields
            begin = time.monotonic()
            result = subprocess.run([str(ROOT / "notify.sh"), json.dumps(payload)], env=env,
                                    capture_output=True, timeout=2, check=True)
            assert time.monotonic() - begin < 2
            assert result.stdout == b""

        def pushes(self):
            return [json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []

    yield Hook()
    endpoint.status = lambda *_: IDLE
    time.sleep(1.2)
    endpoint.close()
    socket_home.cleanup()


def test_auto_review_stays_silent(hook):
    hook.delay(0)
    hook.server.status = lambda _tid, elapsed: ACTIVE if elapsed < 1.5 else IDLE
    hook.start()
    time.sleep(2.5)
    assert len(hook.pushes()) == 0


def test_sustained_human_wait_notifies_once_per_episode(hook):
    hook.server.status = lambda *_: WAITING
    hook.start()
    wait_for(lambda: len(hook.pushes()) == 1)
    hook.start()
    time.sleep(2)
    assert len(hook.pushes()) == 1
    assert hook.pushes()[0]["body"] == "Waiting for your approval in Codex."
    assert "actual-thread" in hook.pushes()[0]["title"]
    hook.server.status = lambda *_: ACTIVE
    time.sleep(1.2)
    hook.server.status = lambda *_: WAITING
    wait_for(lambda: len(hook.pushes()) == 2)


def test_quick_human_answer_stays_silent(hook):
    hook.delay(2)
    hook.server.status = lambda _tid, elapsed: WAITING if elapsed < 0.6 else IDLE
    hook.start()
    time.sleep(3)
    assert hook.pushes() == []


def test_late_escalation_has_no_automatic_review_cap(hook):
    hook.delay(0)
    hook.server.status = lambda _tid, elapsed: ACTIVE if elapsed < 31 else WAITING
    hook.start()
    time.sleep(30.2)
    assert hook.pushes() == []
    wait_for(lambda: len(hook.pushes()) == 1, timeout=5)


def test_parallel_requests_keep_human_wait_and_single_observer(hook):
    hook.server.status = lambda *_: WAITING
    starts = [threading.Thread(target=hook.start) for _ in range(8)]
    for start in starts:
        start.start()
    for start in starts:
        start.join()
    wait_for(lambda: len(hook.pushes()) == 1)
    time.sleep(1.2)
    assert len(hook.pushes()) == 1
    assert hook.server.connections == 1


def test_threads_are_isolated_and_agent_id_selects_actual_worker(hook):
    hook.delay(0)
    hook.server.status = lambda tid, _elapsed: WAITING if tid == OTHER else ACTIVE
    hook.start()
    hook.start(agent_id=OTHER)
    wait_for(lambda: len(hook.pushes()) == 1)
    assert {tid for tid, _ in hook.server.reads} == {THREAD, OTHER}
    time.sleep(1.2)
    assert len(hook.pushes()) == 1


@pytest.mark.parametrize("fault", ["wrong-id", "malformed", "unsupported", "disconnect", "noise"])
def test_unverified_status_warns_with_bounded_retries(hook, fault):
    hook.delay(0)
    hook.server.fault = fault
    hook.start()
    wait_for(lambda: len(hook.pushes()) == 1, timeout=15)
    assert "Could not verify" in hook.pushes()[0]["body"]
    assert "terminal" in hook.pushes()[0]["body"]


def test_metadata_only_protocol_and_private_cache(hook):
    hook.delay(0)
    hook.server.status = lambda *_: WAITING
    hook.start()
    wait_for(lambda: len(hook.pushes()) == 1)
    requests = hook.server.requests
    assert {r["method"] for r in requests} == {"initialize", "initialized", "thread/read"}
    assert requests[0]["params"] == {"clientInfo": {"name": "codex-backend", "version": "1.0"}}
    assert all(r["params"] == {"threadId": THREAD, "includeTurns": False}
               for r in requests if r["method"] == "thread/read")


def test_invalid_thread_warns(hook):
    hook.delay(0)
    hook.start(tid="not-a-thread")
    wait_for(lambda: len(hook.pushes()) == 1)
    assert "Could not verify" in hook.pushes()[0]["body"]
    assert hook.server.requests == []
