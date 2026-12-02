#!/usr/bin/env python3
"""Restore the pinned engine assets. Run only when explicitly preparing a build.

No installer, shell pipe, Homebrew, or global directory is used. The downloaded
release SHA-256 values are from the official GitHub 1.17.0 release. All other
file digests and commit URLs are recorded in the adjacent lock files.

A lock entry names either one "url" or an ordered "sources" list. Sources are
tried in order; each candidate is written to a temporary file beside the
destination and must match the pinned SHA-256 (and byte count, when pinned)
before it replaces anything. Failed candidates are deleted.
Source types: {"type": "url", "url": ...} (https or file) and
{"type": "gh-release", "repo": ..., "tag": ..., "asset": ...}, which runs the
GitHub CLI (`gh release download`, uses gh's login; set ZTYPE_GH to its path).
"""
import argparse
import glob
import hashlib
import http.client
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import tempfile
import urllib.request

CHUNK = 1024 * 1024
USER_AGENT = 'QuietType-build'


class SourceError(Exception):
    """One download source failed; the next source may still succeed."""


def digest_file(path):
    digest = hashlib.sha256()
    with path.open('rb') as stream:
        for chunk in iter(lambda: stream.read(CHUNK), b''):
            digest.update(chunk)
    return digest.hexdigest()


def file_matches(path, entry):
    if path.is_symlink() or not path.is_file():
        return False
    if 'bytes' in entry and path.stat().st_size != entry['bytes']:
        return False
    return digest_file(path) == entry['sha256']


def entry_sources(entry):
    sources = entry.get('sources')
    if sources is None:
        if 'url' not in entry:
            raise RuntimeError('No download source for ' + entry['path'])
        return [{'type': 'url', 'url': entry['url']}]
    if not isinstance(sources, list) or not sources:
        raise RuntimeError('Empty download source list for ' + entry['path'])
    return sources


def describe(source):
    if source.get('type') == 'gh-release':
        return 'gh release {}@{}/{}'.format(source.get('repo'), source.get('tag'), source.get('asset'))
    return str(source.get('url', source))


def find_gh():
    configured = os.environ.get('ZTYPE_GH')
    if configured:
        return configured if os.access(configured, os.X_OK) else None
    found = shutil.which('gh')
    if found:
        return found
    for candidate in sorted(glob.glob(os.path.expanduser('~/.local/gh/*/bin/gh')), reverse=True):
        if os.access(candidate, os.X_OK):
            return candidate
    return None


def fetch_url(url, staging, expected_bytes):
    request = urllib.request.Request(url, headers={'User-Agent': USER_AGENT})
    with urllib.request.urlopen(request, timeout=120) as response, staging.open('wb') as output:
        length = response.headers.get('Content-Length')
        if expected_bytes is not None and length and length.isdigit() and int(length) != expected_bytes:
            raise SourceError('size {} differs from pinned {}'.format(length, expected_bytes))
        size = 0
        for chunk in iter(lambda: response.read(CHUNK), b''):
            size += len(chunk)
            if expected_bytes is not None and size > expected_bytes:
                raise SourceError('larger than pinned {} bytes'.format(expected_bytes))
            output.write(chunk)


def fetch_gh_release(source, staging):
    for key in ('repo', 'tag', 'asset'):
        if not isinstance(source.get(key), str) or not source[key]:
            raise SourceError('gh-release source needs ' + key)
    if any(char in source['asset'] for char in '*?[]/'):
        raise SourceError('gh-release asset must be a plain file name')
    gh = find_gh()
    if gh is None:
        raise SourceError('GitHub CLI not found; install gh and run `gh auth login`, or set ZTYPE_GH')
    result = subprocess.run([gh, 'release', 'download', source['tag'], '--repo', source['repo'],
                             '--pattern', source['asset'], '--output', str(staging), '--clobber'],
                            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                            stderr=subprocess.PIPE, text=True)
    if result.returncode != 0:
        detail = (result.stderr.strip().splitlines() or ['exit status {}'.format(result.returncode)])[-1]
        raise SourceError('gh failed: ' + detail)


def download_entry(entry, destination, label=None, log=print):
    """Place the pinned bytes at destination, trying entry sources in order."""
    label = label or entry['path']
    if file_matches(destination, entry):
        log('Verified', label)
        return 'verified'
    sources = entry_sources(entry)
    destination.parent.mkdir(parents=True, exist_ok=True)
    failures = []
    for source in sources:
        handle, name = tempfile.mkstemp(prefix=destination.name + '.', suffix='.download',
                                        dir=destination.parent)
        os.close(handle)
        staging = Path(name)
        try:
            kind = source.get('type', 'url') if isinstance(source, dict) else None
            if kind == 'url':
                fetch_url(source['url'], staging, entry.get('bytes'))
            elif kind == 'gh-release':
                fetch_gh_release(source, staging)
            else:
                raise SourceError('unknown source type')
            if not file_matches(staging, entry):
                raise SourceError('SHA-256 or size differs from the pinned file')
            staging.replace(destination)
            log('Downloaded', label, 'from', describe(source))
            return describe(source)
        except (SourceError, OSError, ValueError, KeyError, http.client.HTTPException) as error:
            failures.append('{}: {}'.format(describe(source) if isinstance(source, dict) else source, error))
            print('Source failed for {}: {}'.format(label, failures[-1]), file=sys.stderr)
        finally:
            if staging.exists():
                staging.unlink()
    raise RuntimeError('No source provided the pinned bytes for {}:\n  {}'.format(
        label, '\n  '.join(failures)))


def extract_file(archive, member, destination, expected_sha256=None):
    with tarfile.open(archive, 'r:bz2') as bundle:
        item = bundle.getmember(member)
        if not item.isfile():
            raise RuntimeError('Expected a regular archive member: ' + member)
        data = bundle.extractfile(item).read()
    if expected_sha256 and hashlib.sha256(data).hexdigest() != expected_sha256:
        raise RuntimeError('Archive member SHA-256 mismatch: ' + member)
    destination.parent.mkdir(parents=True, exist_ok=True)
    staging = destination.with_name(destination.name + '.restore')
    staging.write_bytes(data)
    staging.replace(destination)

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--cache', type=Path, default=Path(tempfile.gettempdir()) / 'quiettype-engine-downloads')
    args = parser.parse_args()
    base = Path(__file__).resolve().parent
    args.cache.mkdir(parents=True, exist_ok=True)
    download_manifest = json.loads((base / 'downloads.lock.json').read_text())
    entries = download_manifest['files']
    entries += json.loads((base / 'dependency-licenses.lock.json').read_text())
    for entry in entries:
        relative = Path(entry['path'])
        if relative.is_absolute() or '..' in relative.parts:
            raise RuntimeError('Unsafe manifest path')
        destination = (args.cache / relative.name) if relative.parts[0] == 'archives' else base / relative
        download_entry(entry, destination, str(relative))

    release = args.cache / 'rime-33e7814-macOS-universal.tar.bz2'
    deps = args.cache / 'rime-deps-33e7814-macOS-universal.tar.bz2'
    extract_file(release, 'dist/lib/librime.1.17.0.dylib', base / 'lib/librime.1.17.0.dylib')
    extract_file(release, 'version-info.txt', base / 'upstream/version-info.txt')
    for entry in download_manifest.get('archive_members', []):
        relative = Path(entry['path'])
        if relative.is_absolute() or '..' in relative.parts or '/' in entry['archive']:
            raise RuntimeError('Unsafe archive member destination')
        extract_file(args.cache / entry['archive'], entry['member'],
                     base / relative, entry['sha256'])
    ranking = json.loads((base / 'ranking-plugin.lock.json').read_text())
    if hashlib.sha256(release.read_bytes()).hexdigest() != ranking['release_sha256']:
        raise RuntimeError('Lua plugin release archive does not match its pinned manifest')
    plugin = next(entry for entry in ranking['files'] if entry['path'] == 'lib/librime-lua.dylib')
    extract_file(release, 'dist/lib/rime-plugins/librime-lua.dylib',
                 base / plugin['path'], plugin['sha256'])
    for entry in ranking['files']:
        relative = Path(entry['path'])
        if relative.is_absolute() or '..' in relative.parts:
            raise RuntimeError('Unsafe ranking manifest path')
        asset = base / relative
        if not file_matches(asset, entry):
            raise RuntimeError('Ranking asset missing or changed; restore the source package: ' + str(relative))
    print('Verified pinned native Lua plugin, licenses and ranking resources')
    sentence = json.loads((base / 'sentence-model.lock.json').read_text())
    if hashlib.sha256(release.read_bytes()).hexdigest() != sentence['plugin']['release_sha256']:
        raise RuntimeError('Octagram release archive does not match its pinned manifest')
    plugin = next(entry for entry in sentence['files'] if entry['path'] == 'lib/librime-octagram.dylib')
    extract_file(release, sentence['plugin']['archive_member'],
                 base / plugin['path'], plugin['sha256'])
    for entry in sentence['files']:
        relative = Path(entry['path'])
        if relative.is_absolute() or '..' in relative.parts:
            raise RuntimeError('Unsafe sentence manifest path')
        asset = base / relative
        if not file_matches(asset, entry):
            raise RuntimeError('Sentence asset missing or changed: ' + str(relative))
    print('Verified pinned Octagram plugin, language model, licenses and attribution')
    # #59: neural rerank model (unmodified upstream bytes, pinned revision + SHA-256).
    for entry in json.loads((base / 'neural-model.lock.json').read_text())['files']:
        relative = Path(entry['path'])
        if relative.is_absolute() or '..' in relative.parts:
            raise RuntimeError('Unsafe neural model manifest path')
        download_entry(entry, base / relative, str(relative))
    print('Verified pinned neural rerank model and licenses')
    for link, target in [('librime.1.dylib', 'librime.1.17.0.dylib'), ('librime.dylib', 'librime.1.dylib')]:
        path = base / 'lib' / link
        if path.is_symlink() and os.readlink(path) == target:
            continue
        if path.exists() or path.is_symlink():
            raise RuntimeError('Unexpected existing library path: ' + str(path))
        path.symlink_to(target)
    extract_file(deps, 'include/COPYING.darts-clone', base / 'licenses/COPYING.darts-clone')
    extract_file(deps, 'include/utf8.h', base / 'licenses/utf8cpp-LICENSE-header.txt')
    print('Engine restored; run ./verify.sh --prebuild to verify and compile dictionaries.')


if __name__ == '__main__':
    try:
        main()
    except (RuntimeError, OSError, ValueError, KeyError, tarfile.TarError) as error:
        print('Engine restore failed: ' + str(error), file=sys.stderr)
        raise SystemExit(1)
