"""Loopback regression for skipping a remote check after local verification.

Run python scripts/http_skip_local_test.py after building the release engine,
or point CLEAR_DOWNLOAD_HTTP_ENGINE_PATH at the binary under test.
"""
import hashlib
import json
from pathlib import Path
import secrets
import unittest
from unittest.mock import patch

if __package__:
    from . import http_skip_remote_test as remote
    from .http_verification_test import PREFIX, flip_one_block
else:
    import http_skip_remote_test as remote
    from http_verification_test import PREFIX, flip_one_block


class SkipAfterLocalCheck(unittest.TestCase):
    def setUp(self):
        # Keep several complete blocks so a bad one leaves good data on both sides.
        prefix = patch.object(remote, 'PREFIX', PREFIX)
        prefix.start()
        self.addCleanup(prefix.stop)
        f = self.fixture = remote.SkipRemote()
        self.addCleanup(f.doCleanups)
        f.setUp()
        f.pause_original()
        self.manifest = f.rpc('inspectPartial', str(f.part))
        f.server.verify = remote.Gate(poison=True)
        f.server.gap = remote.Gate()

    def start_legacy(self):
        # A v1 checkpoint without hashes needs a local scan before a pinned
        # comparison. An unpinned stream can build them during comparison.
        f = self.fixture
        folder = f.root / 'legacy'
        folder.mkdir()
        path = folder / 'model.clear-part'
        m = dict(self.manifest, validator=None)
        del m['checksums']
        footer = json.dumps(m, separators=(',', ':')).encode()
        with f.part.open('rb') as src, path.open('wb') as dst:
            dst.write(src.read(m['length']))
            dst.write(footer)
            dst.write(hashlib.sha256(footer).digest())
            dst.write(len(footer).to_bytes(4, 'little') + b'LIGHTLY-PART-001')
        f.gid = f.rpc('addPortable', [f.url], {
            'dir': str(folder), 'out': m['name'], 'split': '1', 'sha256': m['sha256'],
            'partialPath': str(path), 'portable': m, 'submissionId': secrets.token_hex(16),
        })

    def compare(self, phase='remote', *, mode='strict', legacy=False, passes=1):
        f = self.fixture
        f.rpc('setHttpVerification', mode)
        if phase == 'stream':
            f.server.tag = None
        if legacy:
            self.start_legacy()
        else:
            f.rpc('replaceHttpSource', f.gid, f.url)
        status = f.wait(lambda s: f.server.verify.entered.is_set()
                        and s['verificationPhase'] == phase)
        self.assertEqual(status['verificationMode'], mode)
        self.assertTrue(status['canSkipRemoteVerification'])
        self.assertEqual(status['localVerificationPasses'], passes)
        self.assertEqual(len(f.server.requests), 1)
        return status['verificationGeneration']

    def skip(self, generation, passes=1):
        f = self.fixture
        # Only the in-flight verification response should be poisoned. A
        # legitimate repair request can also start inside the saved prefix.
        gate = f.server.verify
        f.server.verify = None
        try:
            f.rpc('skipHttpVerification', f.gid, generation)
        finally:
            f.release(gate)
        status = f.wait(lambda s: f.server.gap.entered.is_set())
        self.assertTrue(status['remoteVerificationSkipped'])
        self.assertEqual(status['localVerificationPasses'], passes)
        f.release(f.server.gap)

    def finish(self, damaged=None):
        f = self.fixture
        f.assert_complete()
        status = f.rpc('tellStatus', f.gid)
        self.assertEqual(status['integrityStatus'], 'SHA256 已通过')
        requests = f.server.requests[1:]  # Exclude the interrupted comparison.
        if damaged:
            self.assertEqual(requests.pop(0), (*damaged, f.server.tag))
        self.assertEqual(status['damagedBytes'], damaged[1] - damaged[0] if damaged else 0)
        f.assert_only_gaps(requests)
        return status

    def test_strict_remote(self):
        self.skip(self.compare())
        self.finish()

    def test_strict_stream(self):
        self.skip(self.compare('stream'))
        self.finish()

    def test_strict_stream_restarts_uncommitted_gap(self):
        f = self.fixture
        stop = f.server.verify_bytes = PREFIX + 512 * 1024
        generation = self.compare('stream')

        def gap_written(_):
            # Sending bytes does not establish that the engine wrote them.
            with f.part.open('rb') as part:
                part.seek(stop - 64)
                return part.read(64) == remote.DATA[stop - 64:stop]

        status = f.wait(gap_written)
        self.assertEqual(int(status['completedLength']), PREFIX)
        self.skip(generation)
        # finish checks exact range coverage beginning at PREFIX, not stop.
        self.finish()

    def test_smart_cached_prefix_does_not_start_background_scan(self):
        generation = self.compare(mode='smart', passes=0)
        self.skip(generation, passes=0)
        status = self.finish()
        self.assertEqual(status['verificationReusedBytes'], PREFIX)
        self.assertEqual(status['verificationBackgroundBytes'], 0)

    def test_smart_legacy_checkpoint(self):
        self.skip(self.compare(mode='smart', legacy=True))
        self.finish()

    def test_smart_legacy_stream_needs_first_local_scan_on_skip(self):
        generation = self.compare('stream', mode='smart', legacy=True, passes=0)
        self.skip(generation, passes=1)
        self.finish()

    def test_strict_retains_repair_plan(self):
        damaged = flip_one_block(self.fixture.part, self.manifest)
        self.skip(self.compare())
        self.finish(damaged)

    def test_strict_rechecks_edit_during_comparison(self):
        generation = self.compare()
        damaged = flip_one_block(self.fixture.part, self.manifest)
        self.skip(generation, passes=2)
        self.finish(damaged)

    def test_final_hash_still_rejects_bad_gap(self):
        f = self.fixture
        f.server.corrupt_gap = True
        self.skip(self.compare())
        status = f.wait(lambda s: s['status'] == 'error')
        self.assertIn('SHA256', status['errorMessage'].replace('-', '').upper())
        self.assertEqual(int(status['completedLength']), PREFIX)
        self.assertFalse(Path(status['files'][0]['path']).exists())
        f.assert_only_gaps(f.server.requests[1:])


if __name__ == '__main__':
    unittest.main(verbosity=2)
