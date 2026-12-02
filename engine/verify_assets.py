#!/usr/bin/env python3
"""Verify bundled plugin/model provenance without downloading or reading user data."""
import hashlib
import json
from pathlib import Path

base = Path(__file__).resolve().parent
for manifest in ('ranking-plugin.lock.json', 'sentence-model.lock.json', 'neural-model.lock.json'):
    for entry in json.loads((base / manifest).read_text())['files']:
        path = Path(entry['path'])
        if path.is_absolute() or '..' in path.parts:
            raise SystemExit('Unsafe asset path: ' + str(path))
        asset = base / path
        if not asset.is_file() or asset.stat().st_size != entry['bytes']:
            raise SystemExit('Missing or incomplete asset: ' + str(path))
        digest = hashlib.sha256()
        with asset.open('rb') as stream:
            for chunk in iter(lambda: stream.read(1024 * 1024), b''):
                digest.update(chunk)
        if digest.hexdigest() != entry['sha256']:
            raise SystemExit('Changed asset: ' + str(path))
    print('Verified', manifest)
for entry in json.loads((base / 'downloads.lock.json').read_text()).get('archive_members', []):
    path = Path(entry['path'])
    if path.is_absolute() or '..' in path.parts:
        raise SystemExit('Unsafe extracted asset path: ' + str(path))
    if hashlib.sha256((base / path).read_bytes()).hexdigest() != entry['sha256']:
        raise SystemExit('Changed extracted archive asset: ' + str(path))
    print('Verified pinned archive member', path)
# #40: generated domain dictionaries must match engine/domain-lexicon.lock.json
# (regenerate with scripts/prepare_domain_lexicon.py, which rewrites the lock).
for entry in json.loads((base / 'domain-lexicon.lock.json').read_text())['outputs']:
    path = Path(entry['path'])
    if path.is_absolute() or '..' in path.parts:
        raise SystemExit('Unsafe domain dictionary path: ' + str(path))
    data = (base / path).read_bytes()
    if len(data) != entry['bytes'] or hashlib.sha256(data).hexdigest() != entry['sha256']:
        raise SystemExit('Changed domain dictionary (rerun scripts/prepare_domain_lexicon.py): ' + str(path))
    print('Verified domain dictionary', path)
# #43: generated u-mode tables, reading table and copied licenses must match
# engine/u-mode.lock.json (regenerate with scripts/generate_u_mode_resources.py).
for entry in json.loads((base / 'u-mode.lock.json').read_text())['outputs']:
    path = Path(entry['path'])
    if path.is_absolute() or '..' in path.parts:
        raise SystemExit('Unsafe u-mode resource path: ' + str(path))
    data = (base / path).read_bytes()
    if len(data) != entry['bytes'] or hashlib.sha256(data).hexdigest() != entry['sha256']:
        raise SystemExit('Changed u-mode resource (rerun scripts/generate_u_mode_resources.py): ' + str(path))
    print('Verified u-mode resource', path)
# #55: OpenCC s2t / t2s data must match engine/opencc-data.lock.json
# (regenerate with scripts/prepare_opencc_data.py, which rewrites the lock).
for entry in json.loads((base / 'opencc-data.lock.json').read_text())['outputs']:
    path = Path(entry['path'])
    if path.is_absolute() or '..' in path.parts:
        raise SystemExit('Unsafe OpenCC data path: ' + str(path))
    data = (base / path).read_bytes()
    if len(data) != entry['bytes'] or hashlib.sha256(data).hexdigest() != entry['sha256']:
        raise SystemExit('Changed OpenCC data (rerun scripts/prepare_opencc_data.py): ' + str(path))
    print('Verified OpenCC data', path)

# #58: the generated colloquial phrase table must match engine/colloquial.lock.json
# (regenerate with scripts/prepare_colloquial_phrases.py, which rewrites the lock).
colloquial_outputs = json.loads((base / 'colloquial.lock.json').read_text())['outputs']
if not colloquial_outputs:
    raise SystemExit('colloquial.lock.json has no outputs (run scripts/prepare_colloquial_phrases.py)')
for entry in colloquial_outputs:
    path = Path(entry['path'])
    if path.is_absolute() or '..' in path.parts:
        raise SystemExit('Unsafe colloquial dictionary path: ' + str(path))
    data = (base / path).read_bytes()
    if len(data) != entry['bytes'] or hashlib.sha256(data).hexdigest() != entry['sha256']:
        raise SystemExit('Changed colloquial dictionary (rerun scripts/prepare_colloquial_phrases.py): ' + str(path))
    print('Verified colloquial dictionary', path)
