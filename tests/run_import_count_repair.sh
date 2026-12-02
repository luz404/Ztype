#!/bin/bash
# #91 导入词次数虚高：导入按 1 次写；一次性修复（先备份、只改小、不动 t、只跑一次、打字中途等一等、没改完的下次接着改）。
# 自己造的数据，隔离的词库目录，不读真实用户数据。
set -euo pipefail
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/quiettype-import-count-repair.XXXXXX")"
trap 'rm -rf "$test_dir"' EXIT
xcrun clang -fobjc-arc -fmodules -fmodules-cache-path="$test_dir/module-cache" \
  -Wall -Wextra -Wno-unused-parameter -Wno-unused-function -Wno-deprecated-declarations -mmacosx-version-min=13.0 \
  -I"$project_dir/engine/include" \
  "$project_dir/tests/import_count_repair_test.m" "$project_dir/src/QTImportCountRepair.m" "$project_dir/src/QTForeignDictionary.m" "$project_dir/src/QTPinyinReading.m" \
  "$project_dir/src/QTRimeEngine.m" "$project_dir/src/QTUserDictionary.m" \
  "$project_dir/src/QTSelectionMemory.m" "$project_dir/src/QTGlossary.m" "$project_dir/src/QTFragmentLearning.m" "$project_dir/src/QTPasteLearning.m" \
  "$project_dir/src/QTPreferences.m" "$project_dir/src/QTLocalTools.m" "$project_dir/src/QTClipboardHistory.m" \
  "$project_dir/src/QTTextClientBridge.m" "$project_dir/src/QTEditingHelpers.m" "$project_dir/src/QTChineseConverter.mm" -lc++ "$project_dir/src/QTPinyinCorrection.m" \
  -L"$project_dir/engine/lib" -lrime -Wl,-needed-lrime-lua -Wl,-needed-lrime-octagram -Wl,-rpath,"$project_dir/engine/lib" \
  -framework Cocoa -framework InputMethodKit -framework Carbon -framework Security -o "$test_dir/import-count-repair-test"
"$test_dir/import-count-repair-test" "$project_dir/engine/share" "$test_dir/data" 2>"$test_dir/stderr.log" || { tail -20 "$test_dir/stderr.log" >&2; exit 1; }
