"""Loopback-only tests for resuming from a single copied .clear-part file.

Run python scripts/http_portable_source_test.py after building the release
engine, or set CLEAR_DOWNLOAD_HTTP_ENGINE_PATH to the binary under test.
"""
from contextlib import contextmanager
import hashlib
import http.server
import json
from pathlib import Path
import secrets
import shutil
import tempfile
import threading
import unittest

if __package__:
    from .http_partial_test import DATA, engine, wait_for
    from .http_verification_test import DIGEST, Handler, Round
else:
    from http_partial_test import DATA, engine, wait_for
    from http_verification_test import DIGEST, Handler, Round


PREFIX = 512 * 1024
SIGNED = 'Revision=main&Expires=4102444800&Signature=temporary%2Blink%3D'


class ExactLink(Handler):
    def do_GET(self):
        # The resumed request must retain the original query and its encoding.
        if self.path != self.server.resource:
            self.send_error(403)
            return
        super().do_GET()


class PortableSource(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name).resolve()
        self.sender, self.peer = root / 'sender', root / 'peer'
        self.sender.mkdir()
        self.peer.mkdir()
        self.server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), ExactLink)
        self.addCleanup(self.server.server_close)
        threading.Thread(target=self.server.serve_forever, args=(.05,), daemon=True).start()
        self.addCleanup(self.server.shutdown)

    @contextmanager
    def paused(self, query, mode, *, with_digest=True):
        self.server.resource = '/nova.apk?' + query
        self.url = f'http://127.0.0.1:{self.server.server_port}{self.server.resource}'
        step = self.server.step = Round(PREFIX)
        options = {'dir': str(self.sender), 'split': '1', 'out': 'nova.apk'}
        if with_digest:
            options['sha256'] = DIGEST
        with engine(self.sender) as rpc:
            try:
                gid = rpc('addUri', [self.url], options)
                wait_for(rpc, gid, lambda s: step.blocked.is_set()
                         and int(s['completedLength']) == PREFIX)
                rpc('pause', gid)
            finally:
                step.release.set()
            self.assertTrue(step.exited.wait(5))
            self.part = self.sender / f'{gid}.clear-part'
            policy = rpc('partialLinkPolicy', gid)
            self.assertEqual(policy['mode'], mode)
            self.assertEqual(policy['generation'], rpc('tellStatus', gid)['verificationGeneration'])
            yield rpc, gid, policy['generation']

    def assert_redacted(self, rpc, marker):
        m = rpc('inspectPartial', str(self.part))
        self.assertIsNone(m['source'])
        self.assertIsNone(m['validator'])
        self.assertNotIn(marker, self.part.read_bytes())
        return m

    def resume_on_peer(self):
        # The receiving engine has a separate state directory and no task
        # history. Only the copied file can supply the URL and saved progress.
        copy = self.peer / 'renamed.clear-part'
        shutil.copyfile(self.part, copy)
        step = self.server.step = Round()
        with engine(self.peer) as rpc:
            m = rpc('inspectPartial', str(copy))
            self.assertEqual(m['source'], self.url)
            self.assertEqual(m['ranges'], [[0, PREFIX]])
            gid = rpc('addPortable', [m['source']], {
                'dir': str(self.peer), 'partialPath': str(copy), 'portable': m,
                'out': m['name'], 'sha256': m['sha256'], 'split': '1',
                'submissionId': secrets.token_hex(16),
            })
            status = wait_for(rpc, gid, lambda s: s['status'] == 'complete')
            self.assertEqual(status['sourceUrl'], self.url)
            self.assertEqual(Path(status['files'][0]['path']).read_bytes(), DATA)
        # Excludes the 1-byte probe. No saved prefix may be downloaded again.
        pos = PREFIX
        for start, end in sorted(step.requests):
            self.assertEqual(start, pos, step.requests)
            pos = end
        self.assertEqual(pos, len(DATA))

    def test_public_query_is_portable_on_pause(self):
        with self.paused('id=123&version=2026&platform=android', 'public') as (rpc, gid, _):
            self.assertEqual(rpc('inspectPartial', str(self.part))['source'], self.url)
            self.assertEqual(Path(rpc('preparePartial', gid)), self.part)
        self.resume_on_peer()

    def test_signed_link_requires_current_confirmation(self):
        with self.paused(SIGNED, 'confirm') as (rpc, gid, generation):
            self.assert_redacted(rpc, b'temporary')
            rpc('preparePartial', gid)
            self.assert_redacted(rpc, b'temporary')
            with self.assertRaises(RuntimeError):
                rpc('preparePartial', gid, {'includeSource': True, 'generation': generation + 1})
            self.assert_redacted(rpc, b'temporary')
            path = rpc('preparePartial', gid, {'includeSource': True, 'generation': generation})
            self.assertEqual(Path(path), self.part)
        self.resume_on_peer()

    def test_private_access_token_cannot_be_exported(self):
        with self.paused('id=123&access_token=secret-test', 'private') as (rpc, gid, generation):
            self.assert_redacted(rpc, b'secret-test')
            with self.assertRaises(RuntimeError):
                rpc('preparePartial', gid, {'includeSource': True, 'generation': generation})
            self.assert_redacted(rpc, b'secret-test')

    def test_legacy_missing_source_requires_matching_local_data(self):
        with self.paused(SIGNED, 'confirm', with_digest=False) as (rpc, _, _):
            m = self.assert_redacted(rpc, b'temporary')
            copy = self.peer / 'legacy.clear-part'
            shutil.copyfile(self.part, copy)
            self.assertEqual(rpc('findPartialSource', str(copy)), self.url)
            self.assertEqual(rpc('inspectPartial', str(copy)), m)

            # Same name and size alone cannot identify a local download.
            different = self.peer / 'different.clear-part'
            length, digest = m['checksums']['0']
            m['checksums']['0'] = [length, ('A' if digest[0] != 'A' else 'B') + digest[1:]]
            footer = json.dumps(m, separators=(',', ':')).encode()
            different.write_bytes(copy.read_bytes()[:m['length']] + footer
                                  + hashlib.sha256(footer).digest()
                                  + len(footer).to_bytes(4, 'little') + b'LIGHTLY-PART-001')
            self.assertIsNone(rpc('findPartialSource', str(different)))
        with engine(self.peer) as rpc:
            self.assertIsNone(rpc('findPartialSource', str(copy)))


if __name__ == '__main__':
    unittest.main(verbosity=2)
