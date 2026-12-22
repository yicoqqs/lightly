"""Loopback regression for smart/strict verification and portable HTTP resumes.

Run python scripts/http_verification_test.py after cargo build --release, or
point CLEAR_DOWNLOAD_HTTP_ENGINE_PATH at the engine to exercise.
"""
import hashlib
import http.server
import os
from pathlib import Path
import re
import secrets
import shutil
import tempfile
import threading
import time

if __package__:
    from .http_partial_test import DATA, engine
else:
    from http_partial_test import DATA, engine


PREFIX = 16 * 1024 * 1024
DIGEST = hashlib.sha256(DATA).hexdigest()


class Round:
    """A single lane makes request order observable even on a fast SSD."""

    def __init__(self, stop=None):
        self.stop = stop
        self.requests = []  # Half-open intervals, excluding the bytes=0-0 probe.
        self.blocked = threading.Event()
        self.release = threading.Event()
        self.exited = threading.Event()


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        step = self.server.step
        match = re.fullmatch(r'bytes=(\d+)-(\d+)', self.headers.get('Range', ''))
        if not match:
            self.send_error(400)
            return
        start, last = map(int, match.groups())
        if not 0 <= start <= last < len(DATA):
            self.send_error(416)
            return
        if last:
            step.requests.append((start, last + 1))
        self.send_response(206)
        self.send_header('ETag', '"stable-model"')
        self.send_header('Content-Range', f'bytes {start}-{last}/{len(DATA)}')
        self.send_header('Content-Length', str(last + 1 - start))
        self.end_headers()
        try:
            if step.stop is not None and last >= step.stop:
                # No sleep-based race between network throughput and pause.
                if start < step.stop:
                    self.wfile.write(memoryview(DATA)[start:step.stop])
                step.blocked.set()
                step.release.wait(30)
                step.exited.set()
                return
            self.wfile.write(memoryview(DATA)[start:last + 1])
        except OSError:
            pass  # The client can close an in-flight response on pause.


def observe(rpc, gid, mode, until):
    deadline = time.monotonic() + 45
    while True:
        s = rpc('tellStatus', gid)
        if s['status'] == 'error' or time.monotonic() > deadline:
            raise AssertionError((s['status'], s['errorMessage'], s['integrityStatus']))
        if s['status'] != 'waiting':
            assert s['verificationMode'] == mode, s
            phase = s['verificationPhase']
            assert phase in ('', 'local', 'background', 'final'), phase
            checked = int(s['verificationCheckedBytes'])
            total = int(s['verificationTotalBytes'])
            assert checked >= 0 and total >= 0 and (not phase or checked <= total), s
            assert int(s['verificationBytesPerSecond']) >= 0, s
            eta = s['verificationEtaSeconds']
            assert eta is None or int(eta) >= 0, s
            if until(s):
                return s
            assert s['status'] != 'complete', 'transfer bypassed pause barrier'
        time.sleep(.005)


def pause_at_prefix(server, rpc, folder, mode, name, gid=None):
    """Create or re-pause a checkpoint with exactly the same saved prefix."""
    step = server.step = Round(PREFIX)
    try:
        if gid is None:
            gid = rpc('addUri', [server.url], {
                'dir': str(folder), 'out': name, 'split': '1', 'sha256': DIGEST,
            })
        else:
            rpc('unpause', gid)
        observe(rpc, gid, mode, lambda s: (
            step.blocked.is_set() and int(s['completedLength']) == PREFIX))
        rpc('pause', gid)
        paused = rpc('tellStatus', gid)
        assert paused['status'] == 'paused' and int(paused['completedLength']) == PREFIX, paused
    finally:
        step.release.set()
    assert step.exited.wait(5), 'the old response did not stop'
    path = folder / f'{gid}.clear-part'
    m = rpc('inspectPartial', str(path))
    assert m['ranges'] == [[0, PREFIX]] and m['validator'] == '"stable-model"', m
    return gid, path, m


def flip_one_block(path, manifest):
    # Use the recorded extents, not an assumption about the worker block size.
    start, length = sorted((int(k), v[0]) for k, v in manifest['checksums'].items())[1]
    assert 0 < start < start + length < PREFIX
    stamp = path.stat().st_mtime_ns
    with path.open('r+b') as f:
        offset = start + length // 2
        f.seek(offset)
        value = f.read(1)[0]
        f.seek(offset)
        f.write(bytes([value ^ 1]))
    # Avoid timestamp granularity hiding an edit on a very fast volume.
    os.utime(path, ns=(stamp, stamp - 10_000_000_000))
    return start, start + length


def finish(server, rpc, gid, mode, label, damaged=None, background=False):
    status = observe(rpc, gid, mode, lambda s: s['status'] == 'complete')
    reuse = PREFIX if mode == 'smart' and not background else 0
    assert int(status['verificationReusedBytes']) == reuse, (label, status)
    assert int(status['verificationBackgroundBytes']) == (PREFIX if background else 0), (label, status)
    assert int(status['completedLength']) == len(DATA)
    assert int(status['damagedBytes']) == (damaged[1] - damaged[0] if damaged else 0), status
    assert Path(status['files'][0]['path']).read_bytes() == DATA, label

    # Strict detects corruption first. Background repair can start later,
    # but the original hole must be scheduled before the corrupt extent.
    requests = server.step.requests
    first = damaged[0] if damaged and mode == 'strict' else PREFIX
    assert requests and requests[0][0] == first, (label, requests)
    # Exact coverage rules out re-fetching good bytes, overlaps and gaps.
    merged = []
    for start, end in sorted(requests):
        if merged and merged[-1][1] == start:
            merged[-1] = merged[-1][0], end
        else:
            merged.append((start, end))
    expected = ([damaged] if damaged else []) + [(PREFIX, len(DATA))]
    assert merged == expected, (label, requests, expected)
    print(f'PASS {label}: reused {reuse}, background {status["verificationBackgroundBytes"]}, '
          f'repaired {status["damagedBytes"]}, fetched {sum(b - a for a, b in requests)}', flush=True)


def exercise(root, server):
    local = root / 'local'
    local.mkdir()
    template = root / 'copy.clear-part'
    # Restart the engine with an intact paused task. Neither mode selection
    # nor the local verification cache should be lost between processes.
    restarted = root / 'restart'
    restarted.mkdir()
    with engine(restarted) as rpc:
        gid, _, _ = pause_at_prefix(server, rpc, restarted, 'smart', 'restart.gguf')
    with engine(restarted) as rpc:
        server.step = Round()
        rpc('unpause', gid)
        finish(server, rpc, gid, 'smart', 'unchanged after restart')
        rpc('setHttpVerification', 'strict')
        gid, part, manifest = pause_at_prefix(server, rpc, restarted, 'strict', 'persist.gguf')
    with engine(restarted) as rpc:
        bad = flip_one_block(part, manifest)
        server.step = Round()
        rpc('unpause', gid)
        finish(server, rpc, gid, 'strict', 'strict persists after restart', bad)

    with engine(local) as rpc:
        # Default smart mode must work before the UI sends any preferences.
        gid, path, _ = pause_at_prefix(server, rpc, local, 'smart', 'normal.gguf')
        shutil.copyfile(path, template)
        pause_at_prefix(server, rpc, local, 'smart', 'normal.gguf', gid)
        server.step = Round()
        rpc('unpause', gid)
        finish(server, rpc, gid, 'smart', 'unchanged pause/resume')

        rpc('setHttpVerification', 'strict')
        gid, path, m = pause_at_prefix(server, rpc, local, 'strict', 'strict.gguf')
        bad = flip_one_block(path, m)
        server.step = Round()
        rpc('unpause', gid)
        finish(server, rpc, gid, 'strict', 'strict repair before gaps', bad)

        rpc('setHttpVerification', 'smart')
        gid, path, m = pause_at_prefix(server, rpc, local, 'smart', 'edited.gguf')
        bad = flip_one_block(path, m)
        server.step = Round()
        rpc('unpause', gid)
        finish(server, rpc, gid, 'smart', 'edited local file', bad, background=True)

    for damage in (False, True):
        folder = root / ('portable-damaged' if damage else 'portable-clean')
        folder.mkdir()
        path = folder / template.name
        shutil.copy2(template, path)
        with engine(folder) as rpc:
            m = rpc('inspectPartial', str(path))
            bad = flip_one_block(path, m) if damage else None
            server.step = Round()
            gid = rpc('addPortable', [m['source']], {
                'partialPath': str(path), 'portable': m, 'dir': str(folder),
                'out': m['name'], 'sha256': m['sha256'], 'split': '1',
                'submissionId': secrets.token_hex(16),
            })
            finish(server, rpc, gid, 'smart', folder.name, bad, background=True)


if __name__ == '__main__':
    with http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler) as server:
        server.url = f'http://127.0.0.1:{server.server_port}/model.gguf'
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            with tempfile.TemporaryDirectory() as temp:
                exercise(Path(temp).resolve(), server)
        finally:
            server.shutdown()
