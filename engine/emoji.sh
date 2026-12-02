#!/bin/bash
# #42 Emoji 候选测试：每组用全新的隔离用户目录，不碰真实词库。
# 另外对照「高频 3000 词 + 高频 1000 单字」开 / 关表情的首选（必须全部一样）。
set -euo pipefail
engine_dir="$(cd "$(dirname "$0")" && pwd)"
test_root="$(mktemp -d "${TMPDIR:-/tmp}/quiettype-emoji.XXXXXX")"
# 随包的数据表必须和 emoji.lock.json 记录的一致（重新生成见 scripts/generate_emoji_resources.py）。
/usr/bin/python3 - "$engine_dir" <<'PY'
import hashlib, json, sys
from pathlib import Path
base = Path(sys.argv[1])
for entry in json.loads((base / 'emoji.lock.json').read_text())['outputs']:
    data = (base / entry['path']).read_bytes()
    if len(data) != entry['bytes'] or hashlib.sha256(data).hexdigest() != entry['sha256']:
        raise SystemExit('Emoji table missing or changed: ' + entry['path'])
print('Verified emoji.lock.json outputs')
PY
/usr/bin/clang -std=c11 -Wall -Wextra -Werror \
  -I "$engine_dir/include" "$engine_dir/emoji.c" \
  -L "$engine_dir/lib" -lrime -Wl,-needed-lrime-lua -Wl,-needed-lrime-octagram -Wl,-rpath,"$engine_dir/lib" \
  -o "$test_root/emoji"
run() { mkdir -p "$test_root/$1"; "$test_root/emoji" "$engine_dir/share" "$test_root/$1" "$2" 2>/dev/null; }
run accept accept
run learn learn
/usr/bin/python3 - "$test_root" <<'PY'
import sys
from pathlib import Path
rows = (Path(sys.argv[1]) / 'learn' / 'learn.tsv').read_text(encoding='utf-8').splitlines()
entries = [row.split('\t') for row in rows if row and not row.startswith('#')]
assert not any(e[0] in ('😊', '[微笑]') for e in entries), entries
assert any(e[0] == '微波' for e in entries), 'ordinary learning broken after emoji commits'
print('PASS emoji learn: 6 emoji picks wrote nothing to the user dictionary; 微波 still learned')
PY
# 高频词：雾凇 base 词典按权重取前 3000 个两字以上的词（去掉 19260817 这类玩笑权重），
# 8105 字表按权重取前 1000 个单字；同一个拼音只测一次。
/usr/bin/python3 - "$engine_dir/share/cn_dicts" "$test_root/top-inputs.txt" <<'PY'
import sys
from pathlib import Path
root, out = Path(sys.argv[1]), Path(sys.argv[2])
def rows(name):
    started = False
    for line in (root / name).read_text(encoding='utf-8').splitlines():
        if not started:
            started = line.startswith('...')
            continue
        fields = line.split('\t')
        if len(fields) == 3 and fields[2].isdigit() and fields[1].replace(' ', '').isalpha():
            yield fields[0], fields[1].replace(' ', ''), int(fields[2])
words = sorted((r for r in rows('base.dict.yaml') if len(r[0]) >= 2 and r[2] < 10_000_000), key=lambda r: -r[2])
chars = sorted((r for r in rows('8105.dict.yaml') if len(r[0]) == 1), key=lambda r: -r[2])
picked, seen = [], set()
for group, limit in ((words, 3000), (chars, 1000)):
    count = 0
    for text, code, _ in group:
        if text in seen:
            continue
        seen.add(text)
        picked.append((code, text, 'word' if len(text) >= 2 else 'char'))
        count += 1
        if count == limit:
            break
out.write_text('\n'.join('\t'.join(p) for p in picked) + '\n', encoding='utf-8')
PY
mkdir -p "$test_root/top"
cut -f1 "$test_root/top-inputs.txt" | awk '!seen[$0]++' > "$test_root/top-codes.txt"
"$test_root/emoji" "$engine_dir/share" "$test_root/top" top < "$test_root/top-codes.txt" > "$test_root/top.tsv" 2>/dev/null
/usr/bin/python3 - "$test_root/top-inputs.txt" "$test_root/top.tsv" <<'PY'
import collections, sys
from pathlib import Path
inputs = [line.split('\t') for line in Path(sys.argv[1]).read_text(encoding='utf-8').splitlines() if line]
results = {}
for line in Path(sys.argv[2]).read_text(encoding='utf-8').splitlines():
    f = line.split('\t')
    results[f[0]] = {'off': f[1], 'on': f[2], 'second': f[3], 'emoji': f[4] == '1', 'top4_off': f[5], 'top4_on': f[6]}
stats = collections.defaultdict(collections.Counter)
changed = []
for code, text, kind in inputs:
    r = results[code]
    s = stats[kind]
    s['count'] += 1
    s['first_same'] += r['off'] == r['on']
    s['emoji'] += r['emoji']
    s['top4_same_without_emoji'] += r['top4_off'] == r['top4_on']
    if r['off'] != r['on']:
        changed.append((code, r['off'], r['on']))
    if kind == 'char' and r['emoji'] and len(r['off']) < 2:
        changed.append((code, 'single character got emoji', r['second']))
for kind in ('word', 'char'):
    s = stats[kind]
    print('PASS top %s: %d inputs, first candidate unchanged %d/%d, emoji offered %d, top-4 order (emoji aside) unchanged %d/%d' % (
        kind, s['count'], s['first_same'], s['count'], s['emoji'], s['top4_same_without_emoji'], s['count']))
if changed:
    raise SystemExit('First candidate changed with emoji on: %r' % changed[:20])
PY
printf 'Isolated emoji test data: %s\n' "$test_root"
