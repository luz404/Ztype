#!/bin/bash
# #74 末段已是合法音节但没打完时按补全排、#75 首屏拼凑句超额又没有整句可换时让位给前半截的词：
# 真引擎回归 + 每键额外耗时 p95 ≤ 3ms（同一引擎开 / 关 74,75 对照）。临时目录用完就删。
# 可选第一个参数：耗时用的输入文件（每行拼音，或带 input 字段的 jsonl），默认用 engine/sentence_cases*.json。
set -euo pipefail
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
test_root="$(mktemp -d "${TMPDIR:-/tmp}/quiettype-rank-tail.XXXXXX")"
trap 'rm -rf "$test_root"' EXIT
share="$test_root/share/share"
mkdir -p "$test_root/share"
cp -cR "$project_dir/engine/share" "$share" 2>/dev/null || cp -R "$project_dir/engine/share" "$share"
rm -rf "$share/build"
ln -s "$project_dir/engine/sentence_cases.json" "$test_root/share/sentence_cases.json"
ln -s "$project_dir/engine/sentence_holdout_cases.json" "$test_root/share/sentence_holdout_cases.json"
xcrun clang -fobjc-arc -fmodules -fmodules-cache-path="$test_root/module-cache" \
  -Wall -Wextra -Wno-unused-parameter -mmacosx-version-min=13.0 \
  -I"$project_dir/engine/include" \
  "$project_dir/tests/rank_tail_test.m" "$project_dir/src/QTRimeEngine.m" \
  "$project_dir/src/QTSelectionMemory.m" "$project_dir/src/QTGlossary.m" "$project_dir/src/QTUserDictionary.m" \
  -L"$project_dir/engine/lib" -lrime -Wl,-needed-lrime-lua -Wl,-needed-lrime-octagram -Wl,-rpath,"$project_dir/engine/lib" \
  -framework Cocoa -o "$test_root/rank-tail"
"$test_root/rank-tail" "$share" "$test_root/quiettype-rank-tail.profile" ${1:+"$1"}
