#!/usr/bin/env python3
"""#55: OpenCC default s2t / t2s data for word-level Traditional output.

    python3 scripts/prepare_opencc_data.py --fetch   # download pinned inputs into .cache/opencc/
    python3 scripts/prepare_opencc_data.py           # write engine/share/opencc/ + lock outputs

Inputs are pinned in engine/opencc-data.lock.json: BYVoid/OpenCC at the commit
built into the bundled librime 1.17.0 (Apache-2.0; licence already bundled as
engine/licenses/opencc-LICENSE). Text dictionaries become .ocd2 through
scripts/opencc_txt2ocd2.cpp linked against engine/lib/librime, i.e. the same
OpenCC code that reads them at run time. Outputs are verified by
engine/verify_assets.py.
"""
import argparse
import hashlib
import json
import subprocess
import tempfile
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
ENGINE = ROOT / 'engine'
LOCK = ENGINE / 'opencc-data.lock.json'
CACHE = ROOT / '.cache' / 'opencc'
OUT = ENGINE / 'share' / 'opencc'


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def fetch(lock):
    CACHE.mkdir(parents=True, exist_ok=True)
    for entry in lock['inputs']:
        destination = CACHE / entry['path']
        if destination.is_file() and sha256(destination.read_bytes()) == entry['sha256']:
            continue
        url = lock['base_url'] + entry['upstream_path']
        with urllib.request.urlopen(url, timeout=120) as response:
            data = response.read()
        if sha256(data) != entry['sha256']:
            raise SystemExit('SHA-256 differs from the lock: ' + url)
        destination.write_bytes(data)
        print('Fetched', entry['path'])


def build(lock):
    inputs = []
    for entry in lock['inputs']:
        source = CACHE / entry['path']
        if not source.is_file() or sha256(source.read_bytes()) != entry['sha256']:
            raise SystemExit('Missing or changed input (run with --fetch): ' + entry['path'])
        inputs.append(source)
    OUT.mkdir(parents=True, exist_ok=True)
    lib = ENGINE / 'lib'
    with tempfile.TemporaryDirectory() as temporary:
        tool = Path(temporary) / 'opencc_txt2ocd2'
        subprocess.run(['xcrun', 'clang++', '-std=c++17', '-O2', str(ROOT / 'scripts' / 'opencc_txt2ocd2.cpp'),
                        f'-L{lib}', '-lrime', f'-Wl,-rpath,{lib}', '-o', str(tool)], check=True)
        for source in inputs:
            if source.suffix == '.json':
                (OUT / source.name).write_bytes(source.read_bytes())
            else:
                subprocess.run([str(tool), str(source), str(OUT / (source.stem + '.ocd2'))], check=True)
    outputs = []
    for path in sorted(OUT.iterdir(), key=lambda p: p.name):
        data = path.read_bytes()
        outputs.append({'path': path.relative_to(ENGINE).as_posix(), 'bytes': len(data), 'sha256': sha256(data)})
    lock['outputs'] = outputs
    LOCK.write_text(json.dumps(lock, ensure_ascii=False, indent=2) + '\n')
    for output in outputs:
        print('Wrote', output['path'], output['bytes'])


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--fetch', action='store_true', help='download the pinned inputs first')
    args = parser.parse_args()
    lock = json.loads(LOCK.read_text())
    if args.fetch:
        fetch(lock)
    build(lock)


if __name__ == '__main__':
    main()
