"""Exercise the release engine's adaptive HTTP scheduler using loopback only.

Run python scripts/http_scheduler_test.py after cargo build --release, or
set CLEAR_DOWNLOAD_HTTP_ENGINE_PATH to the installed clear_http_engine binary.
"""
import http.server
import json
import os
from pathlib import Path
import re
import secrets
import shutil
import socket
import subprocess
import tempfile
import threading
import time
import urllib.request


ROOT = Path(__file__).resolve().parents[1]
NAME = "clear_http_engine.exe" if os.name == "nt" else "clear_http_engine"
BINARY = os.environ.get(
    "CLEAR_DOWNLOAD_HTTP_ENGINE_PATH", ROOT / "rust-http-engine" / "target" / "release" / NAME
)
DATA = bytes(range(251)) * (32 * 1024 * 1024 // 251)
MAX_LANES = 8


class RangeServer(http.server.ThreadingHTTPServer):
    request_queue_size = 64

    def __init__(self):
        super().__init__(("127.0.0.1", 0), Handler)
        self.requests = []
        self.lock = threading.Lock()


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        start, end = map(int, re.fullmatch(r"bytes=(\d+)-(\d+)", self.headers["Range"]).groups())
        first_block = start == 0 and end > 0
        slow = self.path == "/slow.bin" and first_block
        with self.server.lock:
            request = self.path, start, end
            reject = self.path == "/busy.bin" and first_block and request not in self.server.requests
            self.server.requests.append(request)
        if reject:
            self.send_error(503)
            return
        self.send_response(206)
        self.send_header("Content-Range", f"bytes {start}-{end}/{len(DATA)}")
        self.send_header("Content-Length", str(end - start + 1))
        self.send_header("ETag", '"scheduler-test"')
        self.end_headers()
        size = 8192 if slow else 65536
        delay = 0.125 if slow else (0.004 if self.path in ("/slow.bin", "/limit.bin") else 0.08)
        try:
            for offset in range(start, end + 1, size):
                self.wfile.write(DATA[offset:min(offset + size, end + 1)])
                self.wfile.flush()
                time.sleep(delay)
        except OSError:
            # A reassigned slow segment closes its original response early.
            pass


def exercise(server, folder, rpc, case):
    url = f"http://127.0.0.1:{server.server_port}/{case}.bin"
    gid = rpc("addUri", [url], {"dir": str(folder), "split": str(MAX_LANES)})
    targets = []
    peak = 0
    started = time.monotonic()
    limited = released = False
    while time.monotonic() - started < 60:
        report = rpc("tellStatus", gid)
        active, target = report["activeConnections"], report["targetConnections"]
        assert 0 <= active <= MAX_LANES and 0 <= target <= MAX_LANES, (active, target)
        peak = max(peak, active)
        if target and (not targets or targets[-1] != target):
            targets.append(target)
        if report["status"] == "error":
            raise AssertionError(report["errorMessage"])
        if report["status"] == "complete":
            break
        if case == "limit":
            if not limited and active >= 2:
                rpc("setHttpDownloadLimit", 256 * 1024)
                limited = True
            elif limited and not released and target == 1 and active == 1:
                rpc("setHttpDownloadLimit", 0)
                released = True
        time.sleep(0.1)
    else:
        raise AssertionError(f"Timeout for {case}: {targets}, {report['completedLength']} bytes")

    assert Path(report["files"][0]["path"]).read_bytes() == DATA, case
    if case == "slow":
        assert report["slowReassignments"] >= 1
        with server.lock:
            ranges = [(a, b) for path, a, b in server.requests if path == "/slow.bin" and b > 0]
        end = next(b for a, b in ranges if a == 0)
        # A replacement starts inside the abandoned range, never at byte zero.
        assert any(0 < a < end for a, b in ranges), ranges
        assert sum(a == 0 for a, b in ranges) == 1
    elif case == "grow":
        assert 4 in targets and 8 in targets and peak >= 6, (targets, peak)
    elif case == "busy":
        assert 2 in targets and max(targets[targets.index(2):]) >= 4, targets
    elif case == "limit":
        assert limited and released, targets
    print(f"PASS {case}: targets {targets}, peak {peak}, all {len(DATA)} bytes verified", flush=True)


def run(server, folder):
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    secret = secrets.token_hex(24)
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))

    def rpc(method, *args):
        body = json.dumps({"method": "clear." + method, "params": ["token:" + secret, *args]})
        request = urllib.request.Request(
            f"http://127.0.0.1:{port}/jsonrpc",
            data=body.encode(),
            headers={"Content-Type": "application/json"},
        )
        with opener.open(request, timeout=8) as response:
            answer = json.load(response)
        if "error" in answer:
            raise RuntimeError(answer["error"])
        return answer["result"]

    binary = shutil.copy2(BINARY, folder / NAME)
    process = subprocess.Popen(
        [str(binary), str(port), secret, str(folder / "state"), "3"],
        env=dict(os.environ, APPDATA=str(folder), LOCALAPPDATA=str(folder),
                 HOME=str(folder), NO_PROXY="127.0.0.1", no_proxy="127.0.0.1"),
        creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
    )
    try:
        for _ in range(100):
            try:
                rpc("getVersion")
                break
            except OSError:
                if process.poll() is not None:
                    raise RuntimeError("Engine exited before becoming ready")
                time.sleep(0.1)
        else:
            raise RuntimeError("Engine did not start")
        for case in ("slow", "grow", "busy", "limit"):
            exercise(server, folder, rpc, case)
    finally:
        if process.poll() is None:
            try:
                rpc("shutdown")
                process.wait(5)
            finally:
                if process.poll() is None:
                    process.terminate()
                    process.wait()


if __name__ == "__main__":
    with RangeServer() as server, tempfile.TemporaryDirectory() as tmp:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            run(server, Path(tmp).resolve())
        finally:
            server.shutdown()
