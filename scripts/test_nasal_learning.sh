#!/bin/bash
set -euo pipefail
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
test_root="$(mktemp -d "${TMPDIR:-/tmp}/quiettype-nasal.XXXXXX")"
trap 'rm -rf "$test_root"' EXIT  # #90 退出（含失败）时删自己的临时目录
mkdir -p "$test_root/module-cache"
xcrun clang -fobjc-arc -fmodules -fmodules-cache-path="$test_root/module-cache" \
  -Wall -Wextra -Wno-unused-parameter -mmacosx-version-min=13.0 \
  -I"$project_dir/engine/include" \
  "$project_dir/tests/nasal_learning_test.m" "$project_dir/src/QTRimeEngine.m" "$project_dir/src/QTUserDictionary.m" \
  "$project_dir/src/QTSelectionMemory.m" "$project_dir/src/QTGlossary.m" "$project_dir/src/QTFragmentLearning.m" "$project_dir/src/QTPasteLearning.m" "$project_dir/src/QTPinyinReading.m" "$project_dir/src/QTPreferences.m" "$project_dir/src/QTLocalTools.m" "$project_dir/src/QTPinyinCorrection.m" "$project_dir/src/QTClipboardHistory.m" "$project_dir/src/QTTextClientBridge.m" "$project_dir/src/QTEditingHelpers.m" "$project_dir/src/QTChineseConverter.mm" -lc++ \
  -L"$project_dir/engine/lib" -lrime -Wl,-needed-lrime-lua -Wl,-needed-lrime-octagram -Wl,-rpath,"$project_dir/engine/lib" \
  -framework Cocoa -framework InputMethodKit -framework Carbon -framework Security -o "$test_root/nasal-test"
"$test_root/nasal-test" "$project_dir/engine/share" "$test_root/profile" train
"$test_root/nasal-test" "$project_dir/engine/share" "$test_root/profile" verify
printf 'Keyboard test data: %s\n' "$test_root"
