"""Exercise the installed hook against a local Codex metadata endpoint, never a phone."""

import fcntl
import json
import os
import subprocess
import tempfile
import threading
import time
import uuid
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import pytest
from websockets.exceptions import ConnectionClosed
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
        self.before_reply = None
        self.loaded = [THREAD, OTHER]
        self.clients = set()
        self.stopped = threading.Event()
        self.server = unix_serve(self.handle, str(path))
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        self.broadcaster = threading.Thread(target=self.broadcast_changes, daemon=True)
        self.broadcaster.start()

    def broadcast(self, tid, status):
        message = json.dumps(
            {
                "method": "thread/status/changed",
                "params": {"threadId": tid, "status": status},
                "emittedAtMs": 123,
            }
        )
        for ws in list(self.clients):
            try:
                ws.send(message)
            except ConnectionClosed:
                continue

    def broadcast_changes(self):
        previous = {}
        while not self.stopped.wait(0.02):
            for tid in list(self.loaded):
                status = self.status(tid, time.monotonic() - self.started)
                if previous.get(tid) != status:
                    self.broadcast(tid, status)
                    previous[tid] = status

    def handle(self, ws):
        self.connections += 1
        try:
            for raw in ws:
                request = json.loads(raw)
                self.requests.append(request)
                method = request["method"]
                if method == "initialized":
                    self.clients.add(ws)
                    continue
                if method == "initialize":
                    ws.send(json.dumps({"id": request["id"], "result": {}}))
                    continue
                if method == "thread/loaded/list":
                    ws.send(
                        json.dumps(
                            {
                                "id": request["id"],
                                "result": {"data": self.loaded, "nextCursor": None},
                            }
                        )
                    )
                    continue
                assert method == "thread/read", request
                tid = request["params"]["threadId"]
                elapsed = time.monotonic() - self.started
                self.reads.append((tid, elapsed))
                if self.fault == "disconnect":
                    return
                if self.fault == "unsupported":
                    ws.send(
                        json.dumps({"id": request["id"], "error": {"code": -32601}})
                    )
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
                    thread["status"] = {
                        "type": "active",
                        "activeFlags": "waitingOnApproval",
                    }
                if self.before_reply is not None:
                    self.before_reply(ws, tid)
                ws.send(json.dumps({"id": request["id"], "result": {"thread": thread}}))
        except ConnectionClosed:
            # Disconnects are expected when a detached observer finishes or times out.
            return
        finally:
            self.clients.discard(ws)

    def close(self):
        if self.stopped.is_set():
            return
        self.stopped.set()
        for ws in list(self.clients):
            ws.close()
        self.server.shutdown()
        self.thread.join(timeout=3)
        self.broadcaster.join(timeout=3)


@pytest.fixture
def hook(tmp_path):
    config = tmp_path / "config.env"
    config.write_text('BARK_URL="https://example.invalid/device"\nNOTIFY_DELAY=1\n')
    binary = tmp_path / "bin"
    binary.mkdir()
    curl = binary / "curl"
    curl.write_text(
        "#!/usr/bin/env bash\nset -euo pipefail\n"
        'while [ "$#" -gt 0 ]; do\n'
        '  if [ "$1" = -d ]; then printf \'%s\\n\' "$2" >> "$PUSH_LOG"; exit 0; fi\n'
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
        cache = tmp_path / "cache" / "agent-notify" / "codex-approvals"
        script = ROOT / "notify.sh"
        environment = env
        directory = tmp_path

        def delay(self, seconds):
            config.write_text(
                f'BARK_URL="https://example.invalid/device"\nNOTIFY_DELAY={seconds}\n'
            )

        def start(self, tid=THREAD, **fields):
            payload = {
                "hook_event_name": "PermissionRequest",
                "session_id": tid,
                "cwd": "/misleading-hook",
                "tool_name": "Bash",
                "tool_input": {"command": "not the pending request"},
            } | fields
            begin = time.monotonic()
            result = subprocess.run(
                [str(self.script), json.dumps(payload)],
                env=env,
                capture_output=True,
                timeout=2,
                check=True,
            )
            assert time.monotonic() - begin < 2
            assert result.stdout == b""

        def pushes(self):
            return (
                [json.loads(line) for line in log.read_text().splitlines()]
                if log.exists()
                else []
            )

    yield Hook()
    endpoint.close()

    # The persistent observer must exit after bounded reconnect failure before fixture cleanup.
    def stopped():
        for path in (tmp_path / "cache").rglob("*.lock"):
            with path.open("r+") as lock:
                try:
                    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                except BlockingIOError:
                    return False
        return True

    wait_for(stopped, timeout=12)
    socket_home.cleanup()


def test_auto_review_stays_silent(hook):
    hook.delay(0)
    hook.server.status = lambda _tid, elapsed: ACTIVE if elapsed < 1.5 else IDLE
    hook.start()
    time.sleep(2.5)
    assert len(hook.pushes()) == 0


def test_sustained_human_wait_notifies_once_per_episode(hook):
    hook.server.status = lambda tid, _elapsed: WAITING if tid == THREAD else ACTIVE
    hook.start()
    wait_for(lambda: len(hook.pushes()) == 1)
    hook.start()
    time.sleep(2)
    assert len(hook.pushes()) == 1
    assert hook.pushes()[0]["body"] == "Waiting for your approval in Codex."
    assert "actual-thread" in hook.pushes()[0]["title"]
    hook.server.status = lambda *_: ACTIVE
    time.sleep(1.2)
    hook.server.status = lambda tid, _elapsed: WAITING if tid == THREAD else ACTIVE
    wait_for(lambda: len(hook.pushes()) == 2)


def test_quick_human_answer_stays_silent(hook):
    hook.delay(2)
    hook.server.status = lambda tid, elapsed: (
        WAITING if tid == THREAD and elapsed < 0.6 else IDLE
    )
    hook.start()
    time.sleep(3)
    assert hook.pushes() == []


def test_late_escalation_has_no_automatic_review_cap(hook):
    hook.delay(0)
    hook.server.status = lambda tid, elapsed: (
        WAITING if tid == THREAD and elapsed >= 31 else ACTIVE
    )
    hook.start()
    time.sleep(30.2)
    assert hook.pushes() == []
    wait_for(lambda: len(hook.pushes()) == 1, timeout=5)


def test_parallel_requests_keep_human_wait_and_single_observer(hook):
    hook.server.status = lambda tid, _elapsed: WAITING if tid == THREAD else ACTIVE
    with ThreadPoolExecutor(max_workers=8) as starts:
        list(starts.map(lambda _: hook.start(), range(8)))
    wait_for(lambda: len(hook.pushes()) == 1)
    time.sleep(1.2)
    assert len(hook.pushes()) == 1
    wait_for(lambda: len(hook.server.clients) == 1)


def test_threads_are_isolated_and_agent_id_selects_actual_worker(hook):
    hook.delay(0)
    hook.server.status = lambda tid, _elapsed: WAITING if tid == OTHER else ACTIVE
    hook.start()
    hook.start(agent_id=OTHER)
    wait_for(lambda: len(hook.pushes()) == 1)
    assert {tid for tid, _ in hook.server.reads} == {THREAD, OTHER}
    time.sleep(1.2)
    assert len(hook.pushes()) == 1


@pytest.mark.parametrize(
    "fault", ["wrong-id", "malformed", "unsupported", "disconnect", "noise"]
)
def test_unverified_status_warns_with_bounded_retries(hook, fault):
    hook.delay(0)
    hook.server.fault = fault
    hook.start()
    wait_for(lambda: len(hook.pushes()) == 1, timeout=15)
    assert "Could not verify" in hook.pushes()[0]["body"]
    assert "terminal" in hook.pushes()[0]["body"]


def test_metadata_only_protocol_and_private_cache(hook):
    hook.delay(0)
    hook.server.status = lambda tid, _elapsed: WAITING if tid == THREAD else ACTIVE
    hook.start()
    wait_for(lambda: len(hook.pushes()) == 1)
    requests = hook.server.requests
    assert {r["method"] for r in requests} == {
        "initialize",
        "initialized",
        "thread/loaded/list",
        "thread/read",
    }
    assert requests[0]["params"] == {
        "clientInfo": {"name": "codex-backend", "version": "1.0"}
    }
    assert all(
        r["params"]
        in (
            {"threadId": THREAD, "includeTurns": False},
            {"threadId": OTHER, "includeTurns": False},
        )
        for r in requests
        if r["method"] == "thread/read"
    )
    assert hook.cache.stat().st_mode & 0o777 == 0o700
    locks = list(hook.cache.iterdir())
    assert len(locks) == 1
    assert locks[0].stat().st_mode & 0o777 == 0o600
    assert locks[0].read_bytes() == b""


def test_invalid_thread_warns(hook):
    hook.delay(0)
    hook.start(tid="not-a-thread")
    wait_for(lambda: len(hook.pushes()) == 1)
    assert "Could not verify" in hook.pushes()[0]["body"]
    assert hook.server.requests == []


def test_initial_idle_and_background_wait_after_turn_idle(hook):
    hook.delay(0)
    hook.server.status = lambda *_: IDLE
    hook.start()
    wait_for(lambda: len(hook.server.reads) >= 2)
    time.sleep(0.2)
    hook.server.status = lambda tid, _elapsed: WAITING if tid == THREAD else IDLE
    wait_for(lambda: len(hook.pushes()) == 1)
    hook.server.status = lambda *_: IDLE
    time.sleep(0.1)
    hook.server.status = lambda tid, _elapsed: WAITING if tid == THREAD else IDLE
    wait_for(lambda: len(hook.pushes()) == 2)
    assert hook.server.connections == 1


def test_clear_rearm_broadcast_between_snapshots(hook):
    hook.server.status = lambda tid, _elapsed: WAITING if tid == THREAD else ACTIVE
    hook.start()
    wait_for(lambda: len(hook.pushes()) == 1)
    hook.server.broadcast(THREAD, ACTIVE)
    hook.server.broadcast(THREAD, WAITING)
    time.sleep(0.25)
    assert len(hook.pushes()) == 1
    wait_for(lambda: len(hook.pushes()) == 2)


def test_clear_hint_during_fresh_read_restarts_debounce(hook):
    cleared = []

    def before_reply(ws, tid):
        reads = sum(read_tid == THREAD for read_tid, _ in hook.server.reads)
        if tid == THREAD and reads == 2 and not cleared:
            cleared.append(time.monotonic())
            ws.send(
                json.dumps(
                    {
                        "method": "thread/status/changed",
                        "params": {"threadId": THREAD, "status": ACTIVE},
                    }
                )
            )

    hook.server.before_reply = before_reply
    hook.server.status = lambda tid, _elapsed: WAITING if tid == THREAD else ACTIVE
    hook.start()
    wait_for(lambda: bool(cleared))
    time.sleep(0.25)
    assert hook.pushes() == []
    wait_for(lambda: len(hook.pushes()) == 1)
    assert time.monotonic() - cleared[0] >= 1


def test_broadcast_cannot_authorize_push_without_current_wait(hook):
    hook.delay(0)
    hook.start()
    wait_for(lambda: len(hook.server.reads) >= 2)
    hook.server.broadcast(THREAD, WAITING)
    time.sleep(0.5)
    assert hook.pushes() == []


def test_missing_trigger_thread_warns(hook):
    hook.delay(0)
    hook.server.loaded = [OTHER]
    hook.start()
    wait_for(lambda: len(hook.pushes()) == 1)
    assert "Could not verify" in hook.pushes()[0]["body"]


def test_missing_helper_warns_without_blocking(hook):
    hook.delay(0)
    hook.script = hook.directory / "notify.sh"
    hook.script.write_bytes((ROOT / "notify.sh").read_bytes())
    hook.script.chmod(0o755)
    hook.start()
    wait_for(lambda: len(hook.pushes()) == 1)
    assert "Could not verify" in hook.pushes()[0]["body"]


def test_unavailable_uv_warns_without_blocking(hook):
    hook.delay(0)
    uv = hook.directory / "bin" / "uv"
    uv.write_text("#!/usr/bin/env bash\nset -euo pipefail\nexit 127\n")
    uv.chmod(0o755)
    hook.start()
    wait_for(lambda: len(hook.pushes()) == 1)
    assert "Could not verify" in hook.pushes()[0]["body"]


def test_unavailable_socket_warns(hook):
    hook.delay(0)
    hook.server.close()
    hook.start()
    wait_for(lambda: len(hook.pushes()) == 1)
    assert "Could not verify" in hook.pushes()[0]["body"]


def test_reconnect_after_origin_unloads_keeps_other_threads(hook):
    hook.delay(0)
    hook.start()
    wait_for(lambda: len(hook.server.reads) >= 2)
    hook.server.loaded = [OTHER]
    for ws in list(hook.server.clients):
        ws.close()
    wait_for(lambda: hook.server.connections >= 2)
    hook.server.status = lambda tid, _elapsed: WAITING if tid == OTHER else IDLE
    wait_for(lambda: len(hook.pushes()) == 1)
    assert hook.pushes()[0]["body"] == "Waiting for your approval in Codex."


def test_missing_trigger_warns_while_global_observer_is_running(hook):
    hook.delay(0)
    hook.start()
    wait_for(lambda: len(hook.server.reads) >= 2)
    hook.start(tid=str(uuid.uuid4()))
    wait_for(lambda: len(hook.pushes()) == 1)
    assert "Could not verify" in hook.pushes()[0]["body"]
    assert len(hook.server.clients) == 1


def test_unrelated_system_error_keeps_human_wait_observable(hook):
    hook.delay(0)
    hook.server.status = lambda tid, _elapsed: (
        WAITING if tid == THREAD else {"type": "systemError"}
    )
    hook.start()
    wait_for(lambda: len(hook.pushes()) == 1)
    assert hook.pushes()[0]["body"] == "Waiting for your approval in Codex."
    hook.server.broadcast(OTHER, {"type": "systemError"})
    time.sleep(0.1)
    assert len(hook.server.clients) == 1


def test_server_request_id_collision_is_ignored_without_reply(hook):
    hook.delay(0)
    sent = []

    def before_reply(ws, _tid):
        if not sent:
            sent.append(True)
            ws.send(
                json.dumps(
                    {
                        "id": hook.server.requests[-1]["id"],
                        "method": "some/server/request",
                        "params": {},
                    }
                )
            )

    hook.server.before_reply = before_reply
    hook.server.status = lambda tid, _elapsed: WAITING if tid == THREAD else ACTIVE
    hook.start()
    wait_for(lambda: len(hook.pushes()) == 1)
    assert hook.pushes()[0]["body"] == "Waiting for your approval in Codex."
    assert all("method" in request for request in hook.server.requests)


def test_reconnect_rearms_wait_that_may_have_changed_during_outage(hook):
    hook.delay(0)
    hook.server.status = lambda tid, _elapsed: WAITING if tid == THREAD else ACTIVE
    hook.start()
    wait_for(lambda: len(hook.pushes()) == 1)
    for ws in list(hook.server.clients):
        ws.close()
    # A clear/new wait can occur while disconnected; the snapshot cannot prove continuity.
    hook.server.status = lambda *_: ACTIVE
    time.sleep(0.1)
    hook.server.status = lambda tid, _elapsed: WAITING if tid == THREAD else ACTIVE
    wait_for(lambda: len(hook.pushes()) == 2)
    assert all(
        push["body"] == "Waiting for your approval in Codex." for push in hook.pushes()
    )


def test_distinct_codex_endpoints_do_not_share_observer_lock(hook):
    hook.delay(0)
    hook.start()
    wait_for(lambda: len(hook.server.reads) >= 2)
    with tempfile.TemporaryDirectory(prefix="ap-socket-") as directory:
        socket_dir = Path(directory) / "app-server-control"
        socket_dir.mkdir()
        second = Endpoint(socket_dir / "app-server-control.sock")
        second.status = lambda tid, _elapsed: WAITING if tid == THREAD else ACTIVE
        try:
            hook.environment["CODEX_HOME"] = directory
            hook.start()
            wait_for(lambda: len(hook.pushes()) == 1)
            assert len(hook.server.clients) == 1
            assert len(second.clients) == 1
            assert len(list(hook.cache.iterdir())) == 2
        finally:
            second.close()


def test_initial_not_loaded_status_warns(hook):
    hook.delay(0)
    hook.server.status = lambda *_: {"type": "notLoaded"}
    hook.start()
    wait_for(lambda: len(hook.pushes()) == 1)
    assert "Could not verify" in hook.pushes()[0]["body"]
