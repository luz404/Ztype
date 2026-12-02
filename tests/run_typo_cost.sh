#!/bin/bash
# #72 纠错按类型分别扣分：打对的长句不被纠错整句抢首选、认得出类型、打错照样能纠、学过的照旧优先、每键额外耗时 p95 ≤ 3ms（隔离目录真引擎）。
set -euo pipefail
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
test_root="$(mktemp -d "${TMPDIR:-/tmp}/quiettype-typo-cost.XXXXXX")"
trap 'rm -rf "$test_root"' EXIT
xcrun clang -fobjc-arc -fmodules -fmodules-cache-path="$test_root/module-cache" \
  -Wall -Wextra -Wno-unused-parameter -mmacosx-version-min=13.0 \
  -I"$project_dir/engine/include" \
  "$project_dir/tests/typo_cost_test.m" "$project_dir/src/QTRimeEngine.m" \
  "$project_dir/src/QTSelectionMemory.m" "$project_dir/src/QTGlossary.m" "$project_dir/src/QTUserDictionary.m" \
  -L"$project_dir/engine/lib" -lrime -Wl,-needed-lrime-lua -Wl,-needed-lrime-octagram -Wl,-rpath,"$project_dir/engine/lib" \
  -framework Cocoa -o "$test_root/typo-cost"
"$test_root/typo-cost" "$project_dir/engine/share" "$test_root/quiettype-typo-cost.profile"
