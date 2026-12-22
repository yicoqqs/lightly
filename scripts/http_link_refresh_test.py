"""Exercise signed HTTP link renewal with a loopback Range server.

Run python scripts/http_link_refresh_test.py after a release engine build.
CLEAR_DOWNLOAD_HTTP_ENGINE_PATH selects a different binary.
"""
from contextlib import contextmanager
import http.server
from pathlib import Path
import re
import tempfile
import threading
import time
import unittest

from http_partial_test import DATA, engine, wait_for


OLD = '/model.gguf?Revision=main&Expires=1500000000&Signature=old'
NEW = '/model.gguf?Revision=main&Expires=2500000000&Signature=new'
TAG = '"same-strong-tag"'
PREFIX = 256 * 1024


class Model(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        server = self.server
        if self.path == OLD and server.expired.is_set():
            self.send_error(403)
            return
        match = re.fullmatch(r'bytes=(\d+)-(\d+)', self.headers.get('Range', ''))
        if not match:
            self.send_error(416)
            return
        first, last = map(int, match.groups())
        if not 0 <= first <= last < len(DATA):
            self.send_error(416)
            return
        if self.path != OLD and (first, last) != (0, 0):
            with server.lock:
                server.requests.append((first, last, self.headers.get('If-Range')))
        self.send_response(206)
        self.send_header('Content-Range', f'bytes {first}-{last}/{len(DATA)}')
        self.send_header('Content-Length', str(last - first + 1))
        if server.tag:
            self.send_header('ETag', server.tag)
        self.end_headers()
        try:
            if self.path == OLD:
                # Stop every initial connection after a fixed-size prefix so
                # the saved progress has holes, independent of machine speed.
                self.wfile.write(DATA[first:min(first + PREFIX, last + 1)])
                if last >= first + PREFIX:
                    server.expired.wait(30)
                return
            for offset in range(first, last + 1, 65536):
                block = DATA[offset:min(offset + 65536, last + 1)]
                if offset <= server.changed_byte < offset + len(block):
                    block = bytearray(block)
                    block[server.changed_byte - offset] ^= 1
                self.wfile.write(block)
        except OSError:
            pass  # A paused transfer or detected mismatch closes the socket.


@contextmanager
def paused(tag):
    with http.server.ThreadingHTTPServer(('127.0.0.1', 0), Model) as server:
        server.expired = threading.Event()
        server.tag = tag
        server.changed_byte = -1
        server.requests = []
        server.lock = threading.Lock()
        origin = f'http://127.0.0.1:{server.server_port}'
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            with tempfile.TemporaryDirectory() as root, engine(Path(root)) as rpc:
                gid = rpc('addUri', [origin + OLD], {'dir': root, 'split': '4'})
                wait_for(rpc, gid, lambda s: int(s['completedLength']) >= 4 * PREFIX)
                rpc('pause', gid)
                server.expired.set()
                part = Path(root) / f'{gid}.clear-part'
                manifest = rpc('inspectPartial', str(part))
                assert len(manifest['ranges']) >= 2, manifest['ranges']
                yield server, rpc, gid, origin, part, manifest
        finally:
            server.expired.set()
            server.shutdown()


def terminal(rpc, gid):
    deadline = time.monotonic() + 30
    while time.monotonic() < deadline:
        status = rpc('tellStatus', gid)
        if status['status'] in ('complete', 'error'):
            return status
        time.sleep(.04)
    raise AssertionError(f"Timeout: {status['status']} {status['integrityStatus']}")


class LinkRefresh(unittest.TestCase):
    def test_expired_signature_reuses_all_saved_ranges(self):
        with paused(TAG) as (server, rpc, gid, origin, part, manifest):
            rpc('unpause', gid)
            expired = terminal(rpc, gid)
            self.assertIn('403', expired['errorMessage'])
            self.assertEqual(int(expired['completedLength']), manifest['completed'])

            rpc('replaceHttpSource', gid, origin + NEW)
            result = terminal(rpc, gid)
            self.assertEqual(result['status'], 'complete', result['errorMessage'])
            self.assertEqual(Path(result['files'][0]['path']).read_bytes(), DATA)
            fetched = sum(last - first + 1 for first, last, _ in server.requests)
            self.assertEqual(fetched, len(DATA) - manifest['completed'], server.requests)
            for first, last, condition in server.requests:
                self.assertEqual(condition, TAG)
                for start, length in manifest['ranges']:
                    self.assertTrue(last < start or first >= start + length, (first, last, start, length))

    def check_changed_content(self, tag, path, new_tag=None):
        with paused(tag) as (server, rpc, gid, origin, part, manifest):
            if new_tag is not None:
                server.tag = new_tag
            # All saved bytes match except a byte near the end of a later
            # prefix. Checking just the first block would mix two versions.
            start, length = manifest['ranges'][-1]
            server.changed_byte = start + length - 1
            rpc('replaceHttpSource', gid, origin + path)
            result = terminal(rpc, gid)
            self.assertEqual(result['status'], 'error', server.requests)
            self.assertIn('不一致', result['errorMessage'])
            self.assertEqual(int(result['completedLength']), manifest['completed'])
            self.assertFalse(Path(result['files'][0]['path']).exists())
            with part.open('rb') as saved:
                for start, length in manifest['ranges']:
                    saved.seek(start)
                    self.assertEqual(saved.read(length), DATA[start:start + length])

            # Confirm that the saved ranges are still usable after rejection.
            server.changed_byte = -1
            rpc('replaceHttpSource', gid, origin + NEW.replace('Signature=new', 'Signature=fixed'))
            recovered = terminal(rpc, gid)
            self.assertEqual(recovered['status'], 'complete', recovered['errorMessage'])
            self.assertEqual(Path(recovered['files'][0]['path']).read_bytes(), DATA)

    def test_no_validator_checks_saved_content(self):
        self.check_changed_content(None, NEW)

    def test_changed_etag_on_same_signed_resource_checks_saved_content(self):
        self.check_changed_content(TAG, NEW, '"replaced"')

    def test_weak_etag_cannot_confirm_identity(self):
        self.check_changed_content('W/"v1"', NEW)

    def test_same_etag_different_path_checks_saved_content(self):
        self.check_changed_content(TAG, NEW.replace('model.gguf', 'other.gguf'))

    def test_same_etag_different_revision_checks_saved_content(self):
        self.check_changed_content(TAG, NEW.replace('Revision=main', 'Revision=other'))


if __name__ == '__main__':
    unittest.main(verbosity=2)
