"""Loopback-only tests for active HTTP source changes and one-shot verification skips.

Run python scripts/http_skip_remote_test.py after building the release engine,
or set CLEAR_DOWNLOAD_HTTP_ENGINE_PATH to the binary under test.
"""
import hashlib
import http.server
from pathlib import Path
import re
import tempfile
import threading
import time
import unittest

if __package__:
    from .http_partial_test import DATA, engine
else:
    from http_partial_test import DATA, engine


PREFIX = 512 * 1024
DIGEST = hashlib.sha256(DATA).hexdigest()
OLD = '/old/model.gguf'
NEW = '/new/model.gguf'
TAG = '"new-version"'


class Gate:
    """Hold a response at a known point, then optionally send stale bytes."""

    def __init__(self, poison=False):
        self.entered = threading.Event()
        self.release = threading.Event()
        self.exited = threading.Event()
        self.poison = poison

    def wait(self, stream):
        self.entered.set()
        try:
            if not self.release.wait(30):
                return False
            if self.poison:
                # An invalidated request must neither commit these bytes nor
                # turn its deliberately truncated body into a new task error.
                stream.write(b'!' * 262144)
                return False
            return True
        finally:
            self.exited.set()


class Model(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        server = self.server
        match = re.fullmatch(r'bytes=(\d+)-(\d+)', self.headers.get('Range', ''))
        if not match or self.path not in (OLD, NEW):
            self.send_error(400)
            return
        first, last = map(int, match.groups())
        end = last + 1
        if not 0 <= first < end <= len(DATA):
            self.send_error(416)
            return
        old = self.path == OLD
        probe = (first, last) == (0, 0)
        tag = '"old-version"' if old else server.tag
        if not old and not probe:
            # Intervals are half-open. Request order is deterministic with
            # one lane, and the prefix fits in one verification block.
            server.requests.append((first, end, self.headers.get('If-Range')))
        total = len(DATA) + int(not old and server.wrong_length)
        start = first + int(not old and not probe and server.wrong_range)
        self.send_response(206)
        self.send_header('Content-Range', f'bytes {start}-{last}/{total}')
        self.send_header('Content-Length', str(end - first))
        if tag:
            self.send_header('ETag', tag)
        self.end_headers()
        try:
            if old and end > PREFIX:
                if first < PREFIX:
                    self.wfile.write(DATA[first:PREFIX])
                server.old.wait(self.wfile)
                return
            if not old and not probe:
                if first < PREFIX and server.verify is not None:
                    # Enter a real body read in both the comparison and
                    # single-stream paths; do not rely on a fixed delay.
                    next_byte = min(first + server.verify_bytes, end)
                    self.wfile.write(DATA[first:next_byte])
                    first = next_byte
                    if not server.verify.wait(self.wfile):
                        return
                elif first >= PREFIX and server.gap is not None:
                    if not server.gap.wait(self.wfile):
                        return
                if server.corrupt_gap and first == PREFIX:
                    self.wfile.write(bytes([DATA[first] ^ 1]))
                    first += 1
            self.wfile.write(memoryview(DATA)[first:end])
        except OSError:
            pass  # A replaced, skipped or paused response is allowed to close.


class SkipRemote(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name).resolve()
        server = self.server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Model)
        self.addCleanup(server.server_close)
        server.requests = []
        server.tag = TAG
        server.wrong_length = server.wrong_range = server.corrupt_gap = False
        server.old = Gate(poison=True)
        server.verify = server.gap = None
        server.verify_bytes = 65536
        threading.Thread(target=server.serve_forever, kwargs={'poll_interval': .05},
                         daemon=True).start()
        self.addCleanup(server.shutdown)
        manager = engine(self.root)
        self.rpc = manager.__enter__()
        self.addCleanup(manager.__exit__, None, None, None)
        self.addCleanup(self.release_all)
        origin = f'http://127.0.0.1:{server.server_port}'
        self.url = origin + NEW
        self.gid = self.rpc('addUri', [origin + OLD], {
            'dir': str(self.root), 'out': 'model.gguf', 'split': '1', 'sha256': DIGEST,
        })
        self.part = self.root / f'{self.gid}.clear-part'
        self.wait(lambda s: server.old.entered.is_set() and int(s['completedLength']) == PREFIX)

    def release_all(self):
        for gate in (self.server.old, self.server.verify, self.server.gap):
            if gate is not None:
                gate.release.set()

    def wait(self, predicate):
        deadline = time.monotonic() + 30
        while True:
            status = self.rpc('tellStatus', self.gid)
            if predicate(status):
                return status
            if status['status'] in ('error', 'complete') or time.monotonic() > deadline:
                self.fail((status, self.server.requests))
            time.sleep(.015)

    def release(self, gate):
        gate.release.set()
        self.assertTrue(gate.exited.wait(5), 'old response was still blocked')

    def pause_original(self):
        self.rpc('pause', self.gid)
        self.release(self.server.old)
        status = self.rpc('tellStatus', self.gid)
        self.assertEqual(status['status'], 'paused')
        self.assertEqual(int(status['completedLength']), PREFIX)

    def assert_complete(self):
        s = self.wait(lambda s: s['status'] == 'complete')
        self.assertEqual(s['sourceUrl'], self.url)
        self.assertEqual(s['expectedSha256'], DIGEST)
        self.assertEqual(Path(s['files'][0]['path']).read_bytes(), DATA)

    def assert_only_gaps(self, requests):
        pos = PREFIX
        for start, end, condition in sorted(requests):
            self.assertEqual(start, pos, requests)
            self.assertEqual(condition, self.server.tag)
            pos = end
        self.assertEqual(pos, len(DATA), requests)

    def test_active_switch_stops_old_writer_and_compares_by_default(self):
        self.server.verify = Gate()
        self.rpc('replaceHttpSource', self.gid, self.url)
        self.release(self.server.old)
        s = self.wait(lambda s: self.server.verify.entered.is_set()
                      and s['verificationPhase'] == 'remote')
        self.assertEqual(int(s['completedLength']), PREFIX)
        self.assertFalse(s['remoteVerificationSkipped'])
        self.assertEqual(self.server.requests, [(0, PREFIX, TAG)])
        self.release(self.server.verify)
        self.assert_complete()
        self.assert_only_gaps(self.server.requests[1:])

    def test_explicit_skip_on_new_url_and_new_etag(self):
        self.pause_original()
        self.rpc('replaceHttpSource', self.gid, self.url, True)
        self.assert_complete()
        self.assert_only_gaps(self.server.requests)

    def skip_in_progress(self, phase):
        self.pause_original()
        self.server.verify = Gate(poison=True)
        self.server.gap = Gate()
        self.rpc('replaceHttpSource', self.gid, self.url)
        s = self.wait(lambda s: self.server.verify.entered.is_set()
                      and s['verificationPhase'] == phase)
        self.assertTrue(s['canSkipRemoteVerification'])
        self.assertFalse(s['remoteVerificationSkipped'])
        generation = s['verificationGeneration']
        self.assertIsInstance(generation, int)
        # A delayed click from another run must not authorize this run.
        try:
            self.rpc('skipHttpVerification', self.gid, generation + 1)
        except RuntimeError:
            pass
        current = self.rpc('tellStatus', self.gid)
        self.assertEqual(current['verificationGeneration'], generation)
        self.assertTrue(current['canSkipRemoteVerification'])
        self.assertFalse(current['remoteVerificationSkipped'])
        self.rpc('skipHttpVerification', self.gid, generation)
        self.release(self.server.verify)
        skipped = self.wait(lambda s: self.server.gap.entered.is_set())
        self.assertFalse(skipped['canSkipRemoteVerification'])
        self.assertTrue(skipped['remoteVerificationSkipped'])
        self.assertEqual(int(skipped['completedLength']), PREFIX)
        end = PREFIX if phase == 'remote' else len(DATA)
        self.assertEqual(self.server.requests[0], (0, end, self.server.tag))
        self.release(self.server.gap)
        self.assert_complete()
        self.assert_only_gaps(self.server.requests[1:])

    def test_skip_remote_comparison_once(self):
        self.skip_in_progress('remote')

    def test_skip_stream_without_strong_etag(self):
        self.server.tag = None
        self.skip_in_progress('stream')

    def test_pause_revokes_one_shot_skip(self):
        self.pause_original()
        gate = self.server.gap = Gate(poison=True)
        self.rpc('replaceHttpSource', self.gid, self.url, True)
        skipped = self.wait(lambda s: gate.entered.is_set())
        self.assertTrue(skipped['remoteVerificationSkipped'])
        self.rpc('pause', self.gid)
        self.release(gate)
        self.assertEqual(self.rpc('tellStatus', self.gid)['status'], 'paused')
        self.assertIsNone(self.rpc('inspectPartial', str(self.part))['validator'])
        self.server.gap = None
        self.server.verify = Gate()
        self.server.requests.clear()
        self.rpc('unpause', self.gid)
        s = self.wait(lambda s: self.server.verify.entered.is_set()
                      and s['verificationPhase'] == 'remote')
        self.assertFalse(s['remoteVerificationSkipped'])
        self.assertEqual(self.server.requests, [(0, PREFIX, TAG)])
        self.release(self.server.verify)
        self.assert_complete()
        self.assert_only_gaps(self.server.requests[1:])

    def reject_invalid_source(self):
        self.pause_original()
        self.rpc('replaceHttpSource', self.gid, self.url, True)
        status = self.wait(lambda s: s['status'] == 'error')
        self.assertEqual(int(status['completedLength']), PREFIX)
        self.assertFalse(Path(status['files'][0]['path']).exists())
        with self.part.open('rb') as saved:
            self.assertEqual(saved.read(PREFIX), DATA[:PREFIX])

    def test_skip_still_checks_length(self):
        self.server.wrong_length = True
        self.reject_invalid_source()
        self.assertEqual(self.server.requests, [])

    def test_skip_still_checks_each_content_range(self):
        self.server.wrong_range = True
        self.reject_invalid_source()
        self.assertTrue(self.server.requests)

    def test_skip_does_not_disable_final_sha256(self):
        self.pause_original()
        self.server.corrupt_gap = True
        self.rpc('replaceHttpSource', self.gid, self.url, True)
        status = self.wait(lambda s: s['status'] == 'error')
        self.assertIn('SHA256', status['errorMessage'].replace('-', '').upper())
        self.assertFalse(Path(status['files'][0]['path']).exists())
        self.assert_only_gaps(self.server.requests)
        self.assertEqual(int(status['completedLength']), PREFIX)
        with self.part.open('rb') as partial:
            self.assertEqual(partial.read(PREFIX), DATA[:PREFIX])
        with self.assertRaises(RuntimeError):
            self.rpc('replaceHttpSource', self.gid, self.url, True)


if __name__ == '__main__':
    unittest.main(verbosity=2)
