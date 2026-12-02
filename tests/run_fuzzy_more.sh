#!/bin/bash
# #54 更多模糊音（f/h、r/l、huang/wang）：隔离目录启动真引擎。
set -euo pipefail
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
shared_dir="${1:-$project_dir/engine/share}"
test_root="$(mktemp -d "${TMPDIR:-/tmp}/quiettype-fuzzy-more.XXXXXX")"
trap 'rm -rf "$test_root"' EXIT  # #90 退出（含失败）时删自己的临时目录
mkdir -p "$test_root/profile"
/usr/bin/clang -std=c11 -Wall -Wextra -Werror -I "$project_dir/engine/include" \
  "$project_dir/tests/fuzzy_more_test.c" -L "$project_dir/engine/lib" -lrime \
  -Wl,-needed-lrime-lua -Wl,-needed-lrime-octagram -Wl,-rpath,"$project_dir/engine/lib" \
  -o "$test_root/fuzzy-more"
"$test_root/fuzzy-more" "$shared_dir" "$test_root/quiettype-fuzzy-more.profile"
printf 'Fuzzy-more disposable data: %s\n' "$test_root"
