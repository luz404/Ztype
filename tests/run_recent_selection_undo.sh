#!/bin/bash
set -euo pipefail
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
test_root="$(mktemp -d "${TMPDIR:-/tmp}/quiettype-recent-undo-test.XXXXXX")"
trap 'rm -rf "$test_root"' EXIT  # #90 退出（含失败）时删自己的临时目录
mkdir -p "$test_root/memory" "$test_root/rime"
xcrun clang -fobjc-arc -fmodules -fmodules-cache-path="$test_root/module-cache" \
  -Wall -Wextra -Wno-unused-parameter -mmacosx-version-min=13.0 \
  "$project_dir/tests/selection_memory_test.m" "$project_dir/src/QTSelectionMemory.m" \
  -framework Foundation -o "$test_root/selection-memory"
"$test_root/selection-memory" "$test_root/memory"
xcrun clang -fobjc-arc -fmodules -fmodules-cache-path="$test_root/module-cache" \
  -Wall -Wextra -Wno-unused-parameter -mmacosx-version-min=13.0 \
  -I"$project_dir/engine/include" \
  "$project_dir/tests/recent_selection_undo_test.m" "$project_dir/src/QTRimeEngine.m" \
  "$project_dir/src/QTSelectionMemory.m" "$project_dir/src/QTGlossary.m" "$project_dir/src/QTUserDictionary.m" \
  -L"$project_dir/engine/lib" -lrime -Wl,-needed-lrime-lua -Wl,-needed-lrime-octagram -Wl,-rpath,"$project_dir/engine/lib" \
  -framework Foundation -o "$test_root/recent-selection-undo"
"$test_root/recent-selection-undo" "$project_dir/engine/share" "$test_root/rime"
printf 'Recent selection undo disposable data: %s\n' "$test_root"
