#!/bin/bash
# #55：繁体输出按词转换（OpenCC 默认 s2t / t2s）。
set -euo pipefail
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/quiettype-traditional.XXXXXX")"
trap 'rm -rf "$test_dir"' EXIT
xcrun clang -fobjc-arc -fmodules -fmodules-cache-path="$test_dir/module-cache" \
  -Wall -Wextra -Werror -Wno-unused-parameter -Wno-deprecated-declarations -mmacosx-version-min=13.0 \
  -I"$project_dir/engine/include" -I"$project_dir/src" \
  "$project_dir/tests/traditional_output_test.m" "$project_dir/src/QTRimeEngine.m" "$project_dir/src/QTUserDictionary.m" \
  "$project_dir/src/QTSelectionMemory.m" "$project_dir/src/QTGlossary.m" "$project_dir/src/QTFragmentLearning.m" "$project_dir/src/QTPasteLearning.m" "$project_dir/src/QTPinyinReading.m" \
  "$project_dir/src/QTPreferences.m" "$project_dir/src/QTLocalTools.m" "$project_dir/src/QTPinyinCorrection.m" "$project_dir/src/QTClipboardHistory.m" \
  "$project_dir/src/QTTextClientBridge.m" "$project_dir/src/QTEditingHelpers.m" "$project_dir/src/QTChineseConverter.mm" -lc++ \
  -L"$project_dir/engine/lib" -lrime -Wl,-needed-lrime-lua -Wl,-needed-lrime-octagram -Wl,-rpath,"$project_dir/engine/lib" \
  -framework Cocoa -framework InputMethodKit -framework Carbon -framework Security -o "$test_dir/traditional-test"
"$test_dir/traditional-test" "$project_dir/engine/share" "$test_dir/profile"
