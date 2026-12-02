#!/bin/bash
set -euo pipefail
test_dir="$(cd "$(dirname "$0")" && pwd)"
engine_dir="$(cd "$test_dir/../engine" && pwd)"
shared_dir="$engine_dir/share"
test_root="$(mktemp -d "${TMPDIR:-/tmp}/quiettype-pending-pause.XXXXXX")"
trap 'rm -rf "$test_root"' EXIT  # #90 退出（含失败）时删自己的临时目录
mkdir -p "$test_root/user"
/usr/bin/clang -std=c11 -Wall -Wextra -Werror -I "$engine_dir/include" "$test_dir/pending_learning_test.c" \
  -L "$engine_dir/lib" -lrime -Wl,-needed-lrime-lua -Wl,-needed-lrime-octagram \
  -Wl,-rpath,"$engine_dir/lib" -o "$test_root/probe"
for phase in train pending partial numeric page pagepartial resume pageresume undo long paused-schema lifecycle; do
  "$test_root/probe" "$shared_dir" "$test_root/user" "$phase"
done
python3 - "$test_root/user" <<'PY'
import pathlib,sys
p=pathlib.Path(sys.argv[1]);baseline=(p/'train.tsv').read_bytes()
assert '倪涟\tni lian\t1\n' in baseline.decode()
for phase in ['pending','partial','numeric','page','pagepartial']:
    assert (p/(phase+'.tsv')).read_bytes()==baseline,phase
resumed=(p/'resume.tsv').read_bytes()
assert '我叫倪涟\two jiao ni lian\t1\n' in resumed.decode()
resumed=(p/'pageresume.tsv').read_bytes()
assert '情\tqing\t1\n' in resumed.decode()
for phase in ['undo','long','paused-schema','lifecycle']:
    assert (p/(phase+'.tsv')).read_bytes()==resumed,phase
assert '\tni liang\t' not in resumed.decode() and '情\tqin\t' not in resumed.decode()
print('PASS pending/partial/numeric/page-3 pause preserved full export; changed/same properties preserved page+highlight; resume learned canonical compound/character once; recent undo and long paused composition preserved all metadata')
PY
printf 'Isolated pending-pause profile: %s\n' "$test_root"
