#!/bin/bash
# #73 学到的词按天衰减：记录单测（注入时钟）+ 隔离目录真引擎（构造带时间的学习文件）+ 1024 条学习记录的压力耗时。
set -euo pipefail
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
test_root="$(mktemp -d "${TMPDIR:-/tmp}/quiettype-learning-decay.XXXXXX")"
trap 'rm -rf "$test_root"' EXIT
xcrun clang -fobjc-arc -fmodules -fmodules-cache-path="$test_root/module-cache" \
  -Wall -Wextra -Wno-unused-parameter -mmacosx-version-min=13.0 \
  -I"$project_dir/engine/include" \
  "$project_dir/tests/learning_decay_test.m" "$project_dir/src/QTRimeEngine.m" \
  "$project_dir/src/QTSelectionMemory.m" "$project_dir/src/QTGlossary.m" "$project_dir/src/QTUserDictionary.m" \
  -L"$project_dir/engine/lib" -lrime -Wl,-needed-lrime-lua -Wl,-needed-lrime-octagram -Wl,-rpath,"$project_dir/engine/lib" \
  -framework Cocoa -o "$test_root/learning-decay"
"$test_root/learning-decay" "$project_dir/engine/share" "$test_root/quiettype-learning-decay.profile"
