#!/bin/bash
# #94 学过的词照微信按热度排：热度账本单测（注入时钟）+ 真引擎场景（宿主时钟可拨）+ 512 条最近选择 / 1024 条热度的压力耗时。
set -euo pipefail
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
test_root="$(mktemp -d "${TMPDIR:-/tmp}/quiettype-learned-heat.XXXXXX")"
trap 'rm -rf "$test_root"' EXIT
xcrun clang -fobjc-arc -fmodules -fmodules-cache-path="$test_root/module-cache" \
  -Wall -Wextra -Wno-unused-parameter -mmacosx-version-min=13.0 \
  -I"$project_dir/engine/include" \
  "$project_dir/tests/learned_heat_test.m" "$project_dir/src/QTRimeEngine.m" \
  "$project_dir/src/QTSelectionMemory.m" "$project_dir/src/QTGlossary.m" "$project_dir/src/QTUserDictionary.m" \
  -L"$project_dir/engine/lib" -lrime -Wl,-needed-lrime-lua -Wl,-needed-lrime-octagram -Wl,-rpath,"$project_dir/engine/lib" \
  -framework Cocoa -o "$test_root/learned-heat"
"$test_root/learned-heat" "$project_dir/engine/share" "$test_root/quiettype-learned-heat.profile"
