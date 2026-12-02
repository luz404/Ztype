#!/usr/bin/env python3
"""Generate Ztype's u-mode resources (#43): component-pinyin and stroke tables, readings.

    python3 scripts/generate_u_mode_resources.py --fetch   # pinned inputs -> .cache/u-mode/
    python3 scripts/generate_u_mode_resources.py           # write outputs + lock outputs
    python3 scripts/generate_u_mode_resources.py --check   # regenerate in memory, compare with the repo

Outputs (committed; the app never runs this script):
  engine/share/quiet_radical.dict.yaml     u + component pinyin, e.g. 垚 tututu, 尻 shijiu
  engine/share/quiet_stroke.dict.yaml      u + five strokes h s p n z, e.g. 木 hspn
  engine/share/lua/quiet_char_pinyin.lua   character -> one toned reading for the comment (垚 yáo)
  engine/licenses/{rime-radical-pinyin-LICENSE, rime-stroke-LICENSE, rime-stroke-AUTHORS,
                   pinyin-data-LICENSE}    verbatim upstream license files

Sources, pinned in engine/u-mode.lock.json (commit URL + SHA-256):
  * mirtlecn/rime-radical-pinyin radical_pinyin.dict.yaml (GPL-3.0). Codes: the ' separators
    are removed; nothing else in an entry is changed except its weight.
  * rime/rime-stroke stroke.dict.yaml (LGPL-3.0). Codes unchanged (点 is already n upstream).
  * mozillazg/pinyin-data pinyin.txt (MIT). The first (most common) reading of each character.
Only CJK Unified Ideographs (U+4E00-U+9FFF) and Extension A (U+3400-U+4DBF) are kept: later
extensions mostly render as boxes with the macOS system fonts.
Weights: the bundled AOSP character frequencies (lua/quiet_character_frequencies.lua, already
shipped with its attribution) put common characters first; rime-radical-pinyin's own per-character
weight breaks ties among rare characters. Derived data keeps the upstream licenses (not MIT).
"""
import argparse
import hashlib
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
ENGINE = ROOT / 'engine'
CACHE = ROOT / '.cache' / 'u-mode'
LOCK = ENGINE / 'u-mode.lock.json'
SHARE = ENGINE / 'share'
OUT_RADICAL = SHARE / 'quiet_radical.dict.yaml'
OUT_STROKE = SHARE / 'quiet_stroke.dict.yaml'
OUT_READING = SHARE / 'lua' / 'quiet_char_pinyin.lua'
LICENSE_COPIES = {
    'radical_pinyin_license': ENGINE / 'licenses' / 'rime-radical-pinyin-LICENSE',
    'stroke_license': ENGINE / 'licenses' / 'rime-stroke-LICENSE',
    'stroke_authors': ENGINE / 'licenses' / 'rime-stroke-AUTHORS',
    'pinyin_data_license': ENGINE / 'licenses' / 'pinyin-data-LICENSE',
}
FREQUENCIES = SHARE / 'lua' / 'quiet_character_frequencies.lua'


def log(*parts):
    print(*parts, file=sys.stderr)


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def load_lock():
    return json.loads(LOCK.read_text(encoding='utf-8'))


def fetch():
    sys.path.insert(0, str(ENGINE))
    import fetch as engine_fetch  # same pinned-download routine as engine/fetch.py
    for entry in load_lock()['inputs']:
        engine_fetch.download_entry(entry, CACHE / entry['path'], label=entry['path'], log=log)
    log('PASS: u-mode inputs in', CACHE)


def read_input(name):
    entry = next(e for e in load_lock()['inputs'] if e['name'] == name)
    path = CACHE / entry['path']
    if not path.is_file():
        raise SystemExit(f'missing {path}; run --fetch')
    data = path.read_bytes()
    if len(data) != entry['bytes'] or sha256(data) != entry['sha256']:
        raise SystemExit(f'{path} differs from the pinned SHA-256')
    return entry, data


def in_range(char):
    if len(char) != 1:
        return False
    code = ord(char)
    return 0x4E00 <= code <= 0x9FFF or 0x3400 <= code <= 0x4DBF


def frequencies():
    table = {}
    for char, value in re.findall(r'\["(.)"\] = ([0-9.]+),', FREQUENCIES.read_text(encoding='utf-8')):
        table[char] = float(value)
    if len(table) < 5000:
        raise SystemExit('character frequency table looks wrong')
    return table


def dict_body(text):
    header, separator, body = text.partition('\n...\n')
    if not separator:
        raise SystemExit('dictionary has no YAML header terminator')
    return [line for line in body.splitlines() if line and not line.startswith('#')]


def render():
    lock = load_lock()
    freq = frequencies()

    radical_entry, radical_data = read_input('radical_pinyin')
    radical_rows, upstream_weight = [], {}
    for line in dict_body(radical_data.decode('utf-8')):
        fields = line.split('\t')
        if len(fields) < 2 or not in_range(fields[0]):
            continue
        code = fields[1].replace("'", '')
        if not re.fullmatch(r'[a-z]+', code):
            raise SystemExit('unexpected radical code: ' + line)
        weight = int(fields[2]) if len(fields) > 2 and fields[2].isdigit() else 0
        upstream_weight[fields[0]] = max(weight, upstream_weight.get(fields[0], 0))
        radical_rows.append((fields[0], code))

    def weight(char):
        return int(round(freq.get(char, 0) * 1000)) + upstream_weight.get(char, 0) + 1

    seen, radical_lines = set(), []
    for char, code in radical_rows:
        if (char, code) in seen:
            continue
        seen.add((char, code))
        radical_lines.append(f'{char}\t{code}\t{weight(char)}')

    stroke_entry, stroke_data = read_input('stroke')
    seen, stroke_lines = set(), []
    for line in dict_body(stroke_data.decode('utf-8')):
        fields = line.split('\t')
        if len(fields) < 2 or not in_range(fields[0]):
            continue
        code = fields[1]
        if not re.fullmatch(r'[hspnz]+', code):
            raise SystemExit('unexpected stroke code: ' + line)
        if (fields[0], code) in seen:
            continue
        seen.add((fields[0], code))
        stroke_lines.append(f'{fields[0]}\t{code}\t{weight(fields[0])}')

    reading_entry, reading_data = read_input('pinyin_data')
    readings = {}
    for line in reading_data.decode('utf-8').splitlines():
        line = line.split('#', 1)[0].strip()
        if not line:
            continue
        code, values = line.split(':', 1)
        char = chr(int(code.strip()[2:], 16))
        first = values.strip().split(',')[0].strip()
        if in_range(char) and first:
            readings[char] = first
    wanted = {row.split('\t')[0] for row in radical_lines} | {row.split('\t')[0] for row in stroke_lines}
    reading_lines = [f'["{char}"]="{readings[char]}",' for char in sorted(wanted) if char in readings]

    def header(name, title, entry, license_text, note):
        return '\n'.join([
            f'# Ztype {title}. Generated by scripts/generate_u_mode_resources.py (#43); do not hand-edit.',
            f'# Source: {entry["upstream"]} ({entry.get("release", "")}), sha256 {entry["sha256"]}',
            f'# License: {license_text}. Derived data keeps the upstream license; see',
            '# engine/licenses/u-mode-ATTRIBUTION.txt. Weights: AOSP character frequency (bundled',
            '# lua/quiet_character_frequencies.lua) plus the upstream radical weight as a tie-breaker.',
            f'# {note}',
            '# Range: CJK Unified Ideographs and Extension A only.',
            '---',
            f'name: {name}',
            f'version: "{lock["version"]}"',
            'sort: by_weight',
            '...',
            '',
        ])

    radical_text = header('quiet_radical', 'u-mode component pinyin (拆字)', radical_entry,
                          'GPL-3.0 (rime-radical-pinyin; upstream credits kfcd/chaizi CC BY 3.0, CHISE IDS GPLv2+, yi-bai/ids MIT)',
                          "Change from upstream: the ' between component readings is removed (tu'tu'tu -> tututu).") \
        + '\n'.join(radical_lines) + '\n'
    stroke_text = header('quiet_stroke', 'u-mode five-stroke codes (笔画 h s p n z)', stroke_entry,
                         'LGPL-3.0 (rime-stroke; CNS11643 data and 宋天 extension, see rime-stroke-AUTHORS)',
                         'Codes unchanged (h 横 s 竖 p 撇 n 点/捺 z 折).') \
        + '\n'.join(stroke_lines) + '\n'
    reading_text = '\n'.join([
        '-- Generated by scripts/generate_u_mode_resources.py (#43); do not hand-edit.',
        f'-- Readings: mozillazg/pinyin-data pinyin.txt (MIT), commit {reading_entry["commit"]};',
        '-- first (most common) reading only; see engine/licenses/pinyin-data-LICENSE.',
        'return {',
    ] + reading_lines + ['}', ''])
    outputs = {OUT_RADICAL: radical_text.encode('utf-8'), OUT_STROKE: stroke_text.encode('utf-8'),
               OUT_READING: reading_text.encode('utf-8')}
    for name, path in LICENSE_COPIES.items():
        outputs[path] = read_input(name)[1]
    summary = {
        'radical_entries': len(radical_lines),
        'radical_characters': len({row.split('\t')[0] for row in radical_lines}),
        'stroke_entries': len(stroke_lines),
        'stroke_characters': len({row.split('\t')[0] for row in stroke_lines}),
        'readings': len(reading_lines),
    }
    return outputs, summary


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--fetch', action='store_true')
    parser.add_argument('--check', action='store_true')
    args = parser.parse_args()
    if args.fetch:
        return fetch()
    outputs, summary = render()
    if args.check:
        for path, data in outputs.items():
            if not path.is_file() or path.read_bytes() != data:
                raise SystemExit(f'{path.name} is stale; rerun scripts/generate_u_mode_resources.py')
        print('PASS: u-mode resources reproduce from the pinned inputs')
        return
    lock = load_lock()
    lock['outputs'] = []
    for path, data in outputs.items():
        path.write_bytes(data)
        lock['outputs'].append({'path': str(path.relative_to(ENGINE)), 'bytes': len(data), 'sha256': sha256(data)})
    lock['summary'] = summary
    LOCK.write_text(json.dumps(lock, ensure_ascii=False, indent=2) + '\n', encoding='utf-8')
    print(json.dumps(summary, ensure_ascii=False, indent=2))


if __name__ == '__main__':
    main()
