#!/usr/bin/env python3
"""Restore pinned build inputs from public downloads or a full source package.

Choose --download explicitly to permit network requests. --from-source accepts
the full source directory or its ZIP, verifies only the listed dependency files,
and never imports source code, build caches, diagnostics or user profiles.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import zipfile

ROOT = Path(__file__).resolve().parents[1]
CHUNK = 1024 * 1024


def relative_path(value):
    path = Path(value)
    if not value or path.is_absolute() or '..' in path.parts or '\\' in value:
        raise ValueError('Unsafe dependency path: ' + value)
    return path


def digest_file(path):
    digest = hashlib.sha256()
    with path.open('rb') as stream:
        for chunk in iter(lambda: stream.read(CHUNK), b''):
            digest.update(chunk)
    return digest.hexdigest()


def matches(path, entry):
    return (path.is_file() and not path.is_symlink() and
            path.stat().st_size == entry['bytes'] and
            digest_file(path) == entry['sha256'])


def destination_for(relative):
    destination = ROOT / relative
    destination.resolve().relative_to(ROOT)
    if destination.is_symlink():
        raise ValueError('Refusing symlink destination: ' + str(relative))
    return destination


class SourcePackage:
    def __init__(self, path):
        self.path = path.resolve()
        self.archive = None
        if self.path.is_dir():
            if not (self.path / 'engine/downloads.lock.json').is_file():
                raise ValueError('Pass the full source directory containing engine/downloads.lock.json')
            self.prefix = ''
        elif self.path.is_file() and zipfile.is_zipfile(self.path):
            self.archive = zipfile.ZipFile(self.path)
            markers = [name for name in self.archive.namelist()
                       if name.endswith('engine/downloads.lock.json') and
                       not name.startswith('__MACOSX/')]
            if len(markers) != 1:
                self.archive.close()
                raise ValueError('The ZIP must contain exactly one full source project')
            self.prefix = markers[0][:-len('engine/downloads.lock.json')]
            if self.prefix:
                relative_path(self.prefix)
        else:
            raise ValueError('Pass an existing full source directory or ZIP')

    def open_asset(self, relative, entry):
        if self.archive:
            member = self.archive.getinfo(self.prefix + relative.as_posix())
            file_type = stat.S_IFMT(member.external_attr >> 16)
            if member.is_dir() or file_type not in (0, stat.S_IFREG):
                raise ValueError('Dependency is not a regular archive file: ' + str(relative))
            if member.file_size != entry['bytes']:
                raise ValueError('Dependency size mismatch: ' + str(relative))
            return self.archive.open(member)
        source = self.path / relative
        source.resolve().relative_to(self.path)
        if source.is_symlink() or not source.is_file():
            raise ValueError('Dependency is not a regular source file: ' + str(relative))
        if source.stat().st_size != entry['bytes']:
            raise ValueError('Dependency size mismatch: ' + str(relative))
        return source.open('rb')

    def close(self):
        if self.archive:
            self.archive.close()


def restore_assets(source, manifest):
    package = SourcePackage(source)
    try:
        for entry in manifest['assets']:
            relative = relative_path(entry['path'])
            destination = destination_for(relative)
            if matches(destination, entry):
                print('Verified', relative)
                continue
            destination.parent.mkdir(parents=True, exist_ok=True)
            temporary = None
            digest = hashlib.sha256()
            size = 0
            try:
                with package.open_asset(relative, entry) as incoming, tempfile.NamedTemporaryFile(
                        mode='wb', prefix=destination.name + '.', suffix='.bootstrap-tmp',
                        dir=destination.parent, delete=False) as output:
                    temporary = Path(output.name)
                    for chunk in iter(lambda: incoming.read(CHUNK), b''):
                        size += len(chunk)
                        if size > entry['bytes']:
                            raise ValueError('Dependency exceeds expected size: ' + str(relative))
                        output.write(chunk)
                        digest.update(chunk)
                if size != entry['bytes'] or digest.hexdigest() != entry['sha256']:
                    raise ValueError('Dependency SHA-256 mismatch: ' + str(relative))
                temporary.replace(destination)
            finally:
                if temporary is not None and temporary.exists():
                    temporary.unlink()
            print('Restored', relative)
    finally:
        package.close()


def ensure_symlinks(manifest):
    for name, target in manifest['symlinks'].items():
        relative = relative_path(name)
        if Path(target).name != target:
            raise ValueError('Expected a sibling library symlink')
        link = ROOT / relative
        link.parent.resolve().relative_to(ROOT)
        if link.is_symlink() and os.readlink(link) == target:
            continue
        if link.exists() or link.is_symlink():
            raise ValueError('Unexpected existing library alias: ' + str(relative))
        link.symlink_to(target)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument('--download', action='store_true', help='download public files pinned in the engine locks')
    group.add_argument('--from-source', type=Path, help='restore offline from the matching full source directory or ZIP')
    parser.add_argument('--cache', type=Path, default=ROOT / '.cache/engine-downloads', help='download cache, used only with --download')
    args = parser.parse_args()
    manifest = json.loads((ROOT / 'engine/offline-assets.lock.json').read_text())
    glossary_manifest = json.loads((ROOT / 'Resources/Translations/source_manifest.json').read_text())
    if args.download:
        # Each lock entry may list several sources; fetch.py tries them in order and
        # accepts only bytes matching the pinned SHA-256 and size.
        fetched = subprocess.run([sys.executable, str(ROOT / 'engine/fetch.py'), '--cache', str(args.cache.resolve())])
        if fetched.returncode != 0:
            raise ValueError('download failed (see messages above). Without GitHub CLI access to the '
                             'pinned model release, copy the matching full source package and use --from-source')
    else:
        restore_assets(args.from_source, manifest)
    ensure_symlinks(manifest)
    for entry in manifest['assets']:
        if not matches(ROOT / relative_path(entry['path']), entry):
            raise ValueError('Restored asset differs from the pinned source package: ' + entry['path'])
    subprocess.run([sys.executable, str(ROOT / 'scripts/prepare_glossary.py'),
                    '--source', str(ROOT / 'docs/translations/cedict.u8.gz'),
                    '--expected-sha256', glossary_manifest['source']['sha256']], check=True)
    glosses = ROOT / 'Resources/Translations/english_glosses.json'
    if digest_file(glosses) != glossary_manifest['compiled']['sha256']:
        raise ValueError('Generated glossary differs from the pinned source package')
    subprocess.run([sys.executable, str(ROOT / 'engine/verify_assets.py')], check=True)
    subprocess.run([sys.executable, str(ROOT / 'scripts/generate_pinyin_corrections.py'), '--check'], check=True)
    print('Build inputs ready. No input method was installed, registered, launched or selected.')
    print('Next: bash engine/verify.sh --prebuild; bash scripts/build.sh; bash scripts/test.sh')


if __name__ == '__main__':
    try:
        main()
    except (OSError, ValueError, KeyError, zipfile.BadZipFile) as error:
        print('Bootstrap failed: ' + str(error), file=sys.stderr)
        raise SystemExit(1)
