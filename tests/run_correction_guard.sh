#!/bin/bash
# #62 #63 纠错守门 + 错拼分类型：打字中途不被纠错抢首选、打错照样能纠、学过的照旧优先、每键额外耗时 p95 ≤ 3ms（隔离目录真引擎）。
# 可选第一个参数：耗时用的输入文件（每行拼音，或带 input 字段的 jsonl），默认用 engine/sentence_cases*.json。
set -euo pipefail
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
test_root="$(mktemp -d "${TMPDIR:-/tmp}/quiettype-correction-guard.XXXXXX")"
trap 'rm -rf "$test_root"' EXIT  # #90 退出（含失败）时删自己的临时目录
xcrun clang -fobjc-arc -fmodules -fmodules-cache-path="$test_root/module-cache" \
  -Wall -Wextra -Wno-unused-parameter -mmacosx-version-min=13.0 \
  -I"$project_dir/engine/include" \
  "$project_dir/tests/correction_guard_test.m" "$project_dir/src/QTRimeEngine.m" \
  "$project_dir/src/QTSelectionMemory.m" "$project_dir/src/QTGlossary.m" "$project_dir/src/QTUserDictionary.m" \
  -L"$project_dir/engine/lib" -lrime -Wl,-needed-lrime-lua -Wl,-needed-lrime-octagram -Wl,-rpath,"$project_dir/engine/lib" \
  -framework Cocoa -o "$test_root/correction-guard"
"$test_root/correction-guard" "$project_dir/engine/share" "$test_root/quiettype-correction-guard.profile" ${1:+"$1"}
printf 'Correction guard disposable data: %s\n' "$test_root"
