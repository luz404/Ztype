#!/bin/bash
set -euo pipefail
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/quiettype-clipboard.XXXXXX")"
trap 'rm -rf "$test_dir"' EXIT
xcrun clang -fobjc-arc -fmodules -fmodules-cache-path="$test_dir/module-cache" \
  -Wall -Wextra -Werror -Wno-unused-parameter -mmacosx-version-min=13.0 \
  "$project_dir/tests/clipboard_history_test.m" "$project_dir/src/QTClipboardHistory.m" \
  -framework Cocoa -o "$test_dir/clipboard-history-test"
"$test_dir/clipboard-history-test" "$test_dir"
