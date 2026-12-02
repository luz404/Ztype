#!/bin/bash
# #35 引擎准备期间的按键缓冲。只用临时目录，不装输入法、不碰真实系统。
set -euo pipefail
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/quiettype-startup-pending.XXXXXX")"
trap 'rm -rf "$test_dir"' EXIT
xcrun clang -fobjc-arc -fmodules -fmodules-cache-path="$test_dir/module-cache" \
  -Wall -Wextra -Wno-unused-parameter -Wno-unused-function -Wno-deprecated-declarations -mmacosx-version-min=13.0 \
  -I"$project_dir/engine/include" \
  "$project_dir/tests/startup_pending_test.m" "$project_dir/src/QTRimeEngine.m" "$project_dir/src/QTUserDictionary.m" \
  "$project_dir/src/QTSelectionMemory.m" "$project_dir/src/QTGlossary.m" "$project_dir/src/QTFragmentLearning.m" "$project_dir/src/QTPasteLearning.m" "$project_dir/src/QTPinyinReading.m" \
  "$project_dir/src/QTPreferences.m" "$project_dir/src/QTLocalTools.m" "$project_dir/src/QTClipboardHistory.m" \
  "$project_dir/src/QTTextClientBridge.m" "$project_dir/src/QTEditingHelpers.m" "$project_dir/src/QTChineseConverter.mm" -lc++ "$project_dir/src/QTPinyinCorrection.m" \
  -L"$project_dir/engine/lib" -lrime -Wl,-needed-lrime-lua -Wl,-needed-lrime-octagram -Wl,-rpath,"$project_dir/engine/lib" \
  -framework Cocoa -framework InputMethodKit -framework Carbon -framework Security -o "$test_dir/startup-pending-test"
"$test_dir/startup-pending-test" "$project_dir/engine/share" "$test_dir/profile"
