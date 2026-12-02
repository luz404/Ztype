#!/bin/bash
set -euo pipefail
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/quiettype-clipboard-preferences.XXXXXX")"
trap 'rm -rf "$test_dir"' EXIT
xcrun clang -fobjc-arc -fmodules -fmodules-cache-path="$test_dir/module-cache" \
  -Wall -Wextra -Werror -Wno-unused-parameter -Wno-deprecated-declarations -mmacosx-version-min=13.0 \
  -I"$project_dir/engine/include" \
  "$project_dir/tests/clipboard_preferences_test.m" "$project_dir/src/QTClipboardHistory.m" \
  "$project_dir/src/QTPreferences.m" "$project_dir/src/QTPreferencesWindow.m" "$project_dir/src/QTTextImport.m" "$project_dir/src/QTForeignDictionary.m" "$project_dir/src/QTPinyinReading.m" "$project_dir/src/QTVoiceInput.m" "$project_dir/src/QTVoicePhrases.m" \
  "$project_dir/src/QTOptionalServices.m" "$project_dir/src/QTRimeEngine.m" "$project_dir/src/QTUserDictionary.m" \
  "$project_dir/src/QTSelectionMemory.m" "$project_dir/src/QTGlossary.m" \
  "$project_dir/src/QTSandboxCacheCleaner.m" "$project_dir/src/QTSandboxCacheWatcher.m" "$project_dir/src/QTImportCountRepair.m" \
  -L"$project_dir/engine/lib" -lrime -Wl,-needed-lrime-lua -Wl,-needed-lrime-octagram -Wl,-rpath,"$project_dir/engine/lib" \
  -framework Cocoa -framework InputMethodKit -framework Security -framework Speech -framework AVFoundation \
  -o "$test_dir/clipboard-preferences-test"
"$test_dir/clipboard-preferences-test" "$test_dir"
