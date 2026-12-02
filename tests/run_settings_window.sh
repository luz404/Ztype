#!/bin/bash
# #80 设置窗口分页：每个偏好键都在窗口里且能读写、每页放得下、切换分类 / 记住分类、#70 挂载点、打开和切换耗时。
# 加 --snapshot 目录 时只出截图（每个分类浅色 / 深色各一张），例如：
#   bash tests/run_settings_window.sh --snapshot docs/设计规范截图
set -euo pipefail
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/quiettype-settings-window.XXXXXX")"
trap 'rm -rf "$test_dir"' EXIT
xcrun clang -fobjc-arc -fmodules -fmodules-cache-path="$test_dir/module-cache" \
  -Wall -Wextra -Werror -Wno-unused-parameter -Wno-deprecated-declarations -mmacosx-version-min=13.0 \
  -I"$project_dir/engine/include" \
  "$project_dir/tests/settings_window_test.m" \
  "$project_dir/src/QTPreferences.m" "$project_dir/src/QTPreferencesWindow.m" "$project_dir/src/QTTextImport.m" "$project_dir/src/QTForeignDictionary.m" "$project_dir/src/QTPinyinReading.m" \
  "$project_dir/src/QTRimeEngine.m" "$project_dir/src/QTUserDictionary.m" "$project_dir/src/QTSelectionMemory.m" "$project_dir/src/QTGlossary.m" \
  -L"$project_dir/engine/lib" -lrime -Wl,-needed-lrime-lua -Wl,-needed-lrime-octagram -Wl,-rpath,"$project_dir/engine/lib" \
  -framework Cocoa -framework InputMethodKit -framework Security -framework QuartzCore \
  -o "$test_dir/settings-window-test"
if [[ "${1:-}" == "--snapshot" ]]; then
  out="$(cd "${2:?output directory}" && pwd)"
  "$test_dir/settings-window-test" "$test_dir" --snapshot "$out"
else
  "$test_dir/settings-window-test" "$test_dir"
fi
