"""Local two-profile test for portable HTTP checkpoints, corruption and repair."""
import hashlib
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
from contextlib import contextmanager

BASE = Path(__file__).resolve().parents[1]
ENGINE = Path(os.environ.get('CLEAR_DOWNLOAD_HTTP_ENGINE_PATH') or
              BASE / 'rust-http-engine' / 'target' / 'release' /
              ('clear_http_engine.exe' if os.name == 'nt' else 'clear_http_engine'))
DATA = bytes(range(251)) * 100000
RANGES = []
GATE = threading.Event()


class Download(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        first, last = map(int, re.fullmatch(r'bytes=(\d+)-(\d+)', self.headers['Range']).groups())
        if last:
            RANGES.append((first, last))
        self.send_response(206)
        self.send_header('Content-Range', f'bytes {first}-{last}/{len(DATA)}')
        self.send_header('Content-Length', str(last - first + 1))
        self.send_header('ETag', '"stable"')
        self.end_headers()
        try:
            for i in range(first, last + 1, 65536):
                if i >= first + 262144 and not GATE.wait(20):
                    return
                self.wfile.write(DATA[i:min(i+65536, last+1)])
        except OSError:
            pass  # Expected when the first device pauses.


@contextmanager
def engine(folder):
    with socket.socket() as sock:
        sock.bind(('127.0.0.1', 0))
        port = sock.getsockname()[1]
    key = secrets.token_hex(24)
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    env = dict(os.environ, APPDATA=str(folder), LOCALAPPDATA=str(folder), NO_PROXY='127.0.0.1')
    process = subprocess.Popen([str(ENGINE), str(port), key, str(folder/'state'), '2'],
                               env=env, creationflags=getattr(subprocess, 'CREATE_NO_WINDOW', 0))

    def rpc(method, *args):
        req = urllib.request.Request(f'http://127.0.0.1:{port}/jsonrpc',
            data=json.dumps({'method': 'clear.'+method, 'params': ['token:'+key, *args]}).encode(),
            headers={'Content-Type': 'application/json'})
        with opener.open(req, timeout=10) as response:
            result = json.load(response)
        if 'error' in result:
            raise RuntimeError(result['error'])
        return result['result']

    try:
        deadline = time.monotonic() + 30
        while True:
            try:
                rpc('getVersion')
                break
            except OSError:
                if process.poll() is not None or time.monotonic() > deadline:
                    raise
                time.sleep(.1)
        yield rpc
    finally:
        if process.poll() is None:
            try:
                rpc('shutdown')
                process.wait(timeout=8)
            finally:
                if process.poll() is None:
                    process.terminate()
                    process.wait()


def wait_for(rpc, gid, predicate):
    deadline = time.monotonic() + 30
    while True:
        status = rpc('tellStatus', gid)
        if status['status'] == 'error' or time.monotonic() > deadline:
            raise RuntimeError((status['status'], status['errorMessage'], status['integrityStatus']))
        if predicate(status):
            return status
        time.sleep(.04)


def exercise(root, url):
    source = root / 'original'
    source.mkdir()
    with engine(source) as rpc:
        gid = rpc('addUri', [url], {'dir': str(source), 'split': '4',
                   'sha256': hashlib.sha256(DATA).hexdigest()})
        wait_for(rpc, gid, lambda s: int(s['completedLength']) >= 4*262144)
        rpc('pause', gid)
        original = source / f'{gid}.clear-part'
        manifest = rpc('inspectPartial', str(original))
        assert len(manifest['ranges']) == 4
        snapshot = original.read_bytes()
    GATE.set()

    for damaged in [False, True]:
        target = root / ('damaged' if damaged else 'clean')
        target.mkdir()
        copy = target / 'model.CLEAR-PART'
        shutil.copyfile(original, copy)
        corrupt = 0
        if damaged:
            offset, (corrupt, _) = sorted((int(k), v) for k,v in manifest['checksums'].items())[1]
            with copy.open('r+b') as f:
                f.seek(offset)
                value = f.read(1)[0]
                f.seek(offset)
                f.write(bytes([value ^ 1]))
        RANGES.clear()
        with engine(target) as rpc:
            m = rpc('inspectPartial', str(copy))
            assert m == manifest
            gid = rpc('addPortable', [m['source']], {
                'partialPath': str(copy), 'portable': m, 'dir': str(target),
                'out': m['name'], 'sha256': m['sha256'], 'submissionId': secrets.token_hex(16),
                'split': '4'})
            status = wait_for(rpc, gid, lambda s:s['status']=='complete')
            assert Path(status['files'][0]['path']).read_bytes() == DATA
            assert status['damagedBytes'] == corrupt, status['damagedBytes']
            fetched = sum(b-a+1 for a,b in RANGES)
            assert fetched == len(DATA) - m['completed'] + corrupt, (fetched, RANGES)
            assert original.read_bytes() == snapshot
            print(f'PASS: reused {len(DATA)-fetched}, repaired {corrupt}, fetched {fetched}')


if __name__ == '__main__':
    with http.server.ThreadingHTTPServer(('127.0.0.1', 0), Download) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            with tempfile.TemporaryDirectory() as root:
                exercise(Path(root), f'http://127.0.0.1:{server.server_port}/model.gguf')
        finally:
            GATE.set()
            server.shutdown()
