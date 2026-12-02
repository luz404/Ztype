#!/bin/bash
set -euo pipefail
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
shared_dir="${1:-$project_dir/engine/share}"
test_root="$(mktemp -d "${TMPDIR:-/tmp}/quiettype-phonetic-dedup.XXXXXX")"
trap 'rm -rf "$test_root"' EXIT  # #90 退出（含失败）时删自己的临时目录
mkdir -p "$test_root/profile"
/usr/bin/clang -std=c11 -Wall -Wextra -Werror -I "$project_dir/engine/include" \
  "$project_dir/tests/phonetic_dedup_test.c" -L "$project_dir/engine/lib" -lrime \
  -Wl,-needed-lrime-lua -Wl,-needed-lrime-octagram -Wl,-rpath,"$project_dir/engine/lib" \
  -o "$test_root/phonetic-dedup"
for phase in train inspect verify reopen; do
  "$test_root/phonetic-dedup" "$shared_dir" "$test_root/profile" "$phase"
done
python3 - "$test_root/profile" <<'PY'
from pathlib import Path
import sys
profile = Path(sys.argv[1])
train = (profile / 'train.tsv').read_bytes()
verified = (profile / 'verify.tsv').read_bytes()
assert b'\xe4\xba\xba\xe6\xb0\x91\tren min\t1\n' in train
assert (profile / 'inspect.tsv').read_bytes() == train
assert b'\xe4\xba\xba\xe6\xb0\x91\tren min\t2\n' in verified
assert b'\treng min\t' not in verified
assert (profile / 'reopen.tsv').read_bytes() == verified
print('PASS one retained native 人民 Phrase; canonical ren min count 1 -> 2 exactly once; queries/restart do not write')
PY
printf 'Isolated phonetic-dedup profile: %s\n' "$test_root"
