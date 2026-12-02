#!/usr/bin/env python3
"""Ordered download-source fallback in engine/fetch.py (#12). Offline: file:// and a localhost server."""
import contextlib
import functools
import hashlib
import http.server
import importlib.util
import io
import json
import os
from pathlib import Path
import stat
import tempfile
import threading
import unittest

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('ztype_fetch', ROOT / 'engine/fetch.py')
fetch = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fetch)

GOOD = b'pinned model bytes\n' * 1000
SAME_SIZE_WRONG = bytes(reversed(GOOD))
LONGER_WRONG = GOOD + b'replaced upstream'


def quiet(*_args):
    pass


class FetchSourcesTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.dir = Path(self.temp.name)
        self.served = self.dir / 'served'
        self.served.mkdir()
        for name, data in (('good.gram', GOOD), ('wrong.gram', SAME_SIZE_WRONG), ('longer.gram', LONGER_WRONG)):
            (self.served / name).write_bytes(data)
        self.out = self.dir / 'share'
        self.destination = self.out / 'model.gram'
        handler = functools.partial(http.server.SimpleHTTPRequestHandler, directory=str(self.served))
        handler.log_message = lambda *args: None
        self.server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), handler)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.old_gh = os.environ.get('ZTYPE_GH')

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()
        if self.old_gh is None:
            os.environ.pop('ZTYPE_GH', None)
        else:
            os.environ['ZTYPE_GH'] = self.old_gh
        self.temp.cleanup()

    def file_url(self, name):
        return {'type': 'url', 'url': (self.served / name).as_uri()}

    def http_url(self, name):
        return {'type': 'url', 'url': 'http://127.0.0.1:{}/{}'.format(self.server.server_port, name)}

    def entry(self, sources):
        return {'path': 'share/model.gram', 'sha256': hashlib.sha256(GOOD).hexdigest(),
                'bytes': len(GOOD), 'sources': sources}

    def leftovers(self):
        return sorted(p.name for p in self.out.iterdir() if p.name != self.destination.name) if self.out.exists() else []

    def run_entry(self, entry):
        with contextlib.redirect_stderr(io.StringIO()) as errors:
            result = fetch.download_entry(entry, self.destination, log=quiet)
        return result, errors.getvalue()

    def test_wrong_first_source_falls_back_to_second(self):
        result, errors = self.run_entry(self.entry([self.file_url('wrong.gram'), self.file_url('good.gram')]))
        self.assertEqual(self.destination.read_bytes(), GOOD)
        self.assertIn('good.gram', result)
        self.assertIn('SHA-256 or size differs', errors)
        self.assertEqual(self.leftovers(), [])

    def test_http_size_mismatch_falls_back(self):
        result, errors = self.run_entry(self.entry([self.http_url('longer.gram'), self.http_url('missing.gram'),
                                                    self.http_url('good.gram')]))
        self.assertEqual(self.destination.read_bytes(), GOOD)
        self.assertIn('differs from pinned', errors)
        self.assertIn('404', errors)
        self.assertEqual(self.leftovers(), [])

    def test_all_sources_wrong_fails_without_partial_file(self):
        entry = self.entry([self.file_url('wrong.gram'), self.http_url('longer.gram'), self.file_url('absent.gram')])
        with self.assertRaises(RuntimeError) as caught:
            self.run_entry(entry)
        self.assertIn('No source provided the pinned bytes', str(caught.exception))
        self.assertFalse(self.destination.exists())
        self.assertEqual(self.leftovers(), [])

    def test_failure_keeps_existing_file_untouched(self):
        self.out.mkdir()
        self.destination.write_bytes(b'older local copy')
        with self.assertRaises(RuntimeError):
            self.run_entry(self.entry([self.file_url('wrong.gram')]))
        self.assertEqual(self.destination.read_bytes(), b'older local copy')
        self.assertEqual(self.leftovers(), [])

    def test_matching_file_is_not_downloaded_again(self):
        self.out.mkdir()
        self.destination.write_bytes(GOOD)
        result, _ = self.run_entry(self.entry([self.file_url('absent.gram')]))
        self.assertEqual(result, 'verified')

    def test_legacy_single_url_entry(self):
        entry = {'path': 'x', 'url': (self.served / 'good.gram').as_uri(), 'sha256': hashlib.sha256(GOOD).hexdigest()}
        self.run_entry(entry)
        self.assertEqual(self.destination.read_bytes(), GOOD)

    def fake_gh(self, payload):
        script = self.dir / 'fake-gh'
        log = self.dir / 'gh-args.json'
        script.write_text('#!/usr/bin/env python3\nimport json, sys\n'
                          'args = sys.argv[1:]\n'
                          'open({!r}, "w").write(json.dumps(args))\n'
                          'open(args[args.index("--output") + 1], "wb").write(open({!r}, "rb").read())\n'
                          .format(str(log), str(self.served / payload)))
        script.chmod(script.stat().st_mode | stat.S_IXUSR)
        os.environ['ZTYPE_GH'] = str(script)
        return log

    def test_gh_release_source(self):
        log = self.fake_gh('good.gram')
        source = {'type': 'gh-release', 'repo': 'owner/repo', 'tag': 'assets-x', 'asset': 'model.gram'}
        result, _ = self.run_entry(self.entry([source, self.file_url('wrong.gram')]))
        self.assertEqual(self.destination.read_bytes(), GOOD)
        self.assertTrue(result.startswith('gh release owner/repo@assets-x/model.gram'))
        args = json.loads(log.read_text())
        self.assertEqual(args[:5], ['release', 'download', 'assets-x', '--repo', 'owner/repo'])
        self.assertIn('model.gram', args)
        self.assertEqual(self.leftovers(), [])

    def test_gh_release_wrong_bytes_or_missing_gh_falls_back(self):
        self.fake_gh('wrong.gram')
        source = {'type': 'gh-release', 'repo': 'owner/repo', 'tag': 'assets-x', 'asset': 'model.gram'}
        _, errors = self.run_entry(self.entry([source, self.file_url('good.gram')]))
        self.assertEqual(self.destination.read_bytes(), GOOD)
        self.destination.unlink()
        os.environ['ZTYPE_GH'] = str(self.dir / 'no-such-gh')
        _, errors = self.run_entry(self.entry([source, self.file_url('good.gram')]))
        self.assertIn('GitHub CLI not found', errors)
        self.assertEqual(self.destination.read_bytes(), GOOD)
        self.assertEqual(self.leftovers(), [])

    def test_project_locks_agree_on_model(self):
        downloads = json.loads((ROOT / 'engine/downloads.lock.json').read_text())
        sentence = json.loads((ROOT / 'engine/sentence-model.lock.json').read_text())
        offline = json.loads((ROOT / 'engine/offline-assets.lock.json').read_text())
        model = next(e for e in downloads['files'] if e['path'] == 'share/wanxiang-lts-zh-hans.gram')
        sources = fetch.entry_sources(model)
        self.assertEqual(sources[0]['type'], 'gh-release')
        self.assertEqual(sources[0]['tag'], 'assets-wanxiang-' + model['sha256'][:8])
        self.assertEqual(sources[-1]['url'], sentence['model']['url'])
        self.assertEqual(sentence['model']['pinned_copy']['tag'], sources[0]['tag'])
        pins = {(model['sha256'], model['bytes']), (sentence['model']['sha256'], sentence['model']['bytes'])}
        pins |= {(e['sha256'], e['bytes']) for e in sentence['files'] if e['path'] == model['path']}
        pins |= {(e['sha256'], e['bytes']) for e in offline['assets'] if e['path'] == 'engine/' + model['path']}
        self.assertEqual(len(pins), 1)
        for entry in downloads['files']:
            self.assertTrue(fetch.entry_sources(entry))


if __name__ == '__main__':
    unittest.main(verbosity=2)
