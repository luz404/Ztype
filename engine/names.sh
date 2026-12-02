#!/bin/bash
# #38 人名候选测试：每组用全新的隔离用户目录，不碰真实词库。
set -euo pipefail
engine_dir="$(cd "$(dirname "$0")" && pwd)"
test_root="$(mktemp -d "${TMPDIR:-/tmp}/quiettype-names.XXXXXX")"
# 随包的两张表和许可证必须和 names.lock.json 记录的一致（重新生成见 scripts/prepare_name_tables.py）。
/usr/bin/python3 - "$engine_dir" <<'PY'
import hashlib, json, sys
from pathlib import Path
base = Path(sys.argv[1])
lock = json.loads((base / 'names.lock.json').read_text())
for entry in lock['outputs'] + [lock['license']]:
    path = base / entry['path']
    if not path.is_file() or hashlib.sha256(path.read_bytes()).hexdigest() != entry['sha256']:
        raise SystemExit('Name table asset missing or changed: ' + entry['path'])
print('Verified names.lock.json outputs and license')
PY
/usr/bin/clang -std=c11 -Wall -Wextra -Werror \
  -I "$engine_dir/include" "$engine_dir/names.c" \
  -L "$engine_dir/lib" -lrime -Wl,-needed-lrime-lua -Wl,-needed-lrime-octagram -Wl,-rpath,"$engine_dir/lib" \
  -o "$test_root/names"
run() { mkdir -p "$test_root/$1"; "$test_root/names" "$engine_dir/share" "$test_root/$1" "$2" 2>/dev/null; }
run offer offer
run learn train
run learn verify
run close train-close
run paused paused
run paused-schema paused-schema
run undo undo
/usr/bin/python3 - "$test_root" <<'PY'
import sys
from pathlib import Path
root = Path(sys.argv[1])
def entries(user, phase):
    rows = (root / user / (phase + '.tsv')).read_text(encoding='utf-8').splitlines()
    return {tuple(row.split('\t')[:2]) for row in rows if row and not row.startswith('#')}
learned = entries('learn', 'train')
assert ('李政霖', 'li zheng lin') in learned, sorted(learned)
assert ('微波', 'wei bo') in learned, 'main translator learning broken after a name commit'
assert ('李政霖', 'li zheng lin') in entries('close', 'train-close'), 'name learned right before session end was lost'
for user, phase in [('paused', 'paused'), ('paused-schema', 'paused-schema'), ('undo', 'undo')]:
    found = entries(user, phase)
    assert not any(text == '李政霖' for text, _ in found), (phase, sorted(found))
print('PASS names: learned 李政霖 li zheng lin (+ native 微波, and when the session ends right away); paused property / paused schema / undo wrote nothing')
PY
printf 'Isolated names test data: %s\n' "$test_root"
