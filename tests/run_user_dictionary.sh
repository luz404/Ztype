#!/bin/bash
set -euo pipefail
app_dir="$(cd "$(dirname "$0")/.." && pwd)"
test_root="$(mktemp -d "${TMPDIR:-/tmp}/quiettype-user-dictionary.XXXXXX")"
trap 'rm -rf "$test_root"' EXIT  # #90 退出（含失败）时删自己的临时目录
mkdir -p "$test_root/behavior" "$test_root/merge" "$test_root/undo" "$test_root/export"
/usr/bin/clang -fobjc-arc -Wall -Wextra -Werror -framework Foundation \
  -I "$app_dir/src" -I "$app_dir/engine/include" \
  "$app_dir/src/QTUserDictionary.m" "$app_dir/tests/user_dictionary_test.m" \
  -L "$app_dir/engine/lib" -lrime -Wl,-needed-lrime-lua -Wl,-needed-lrime-octagram \
  -Wl,-rpath,"$app_dir/engine/lib" -o "$test_root/test"
"$test_root/test" "$app_dir/engine/share" "$test_root/behavior" "$test_root/export" behavior
"$test_root/test" "$app_dir/engine/share" "$test_root/merge" "$test_root/export" merge
"$test_root/test" "$app_dir/engine/share" "$test_root/merge" "$test_root/export" restart
"$test_root/test" "$app_dir/engine/share" "$test_root/undo" "$test_root/export" undo
printf 'Isolated native user dictionary profiles: %s\n' "$test_root"
