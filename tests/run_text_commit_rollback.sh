#!/bin/bash
set -euo pipefail
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/quiettype-text-rollback.XXXXXX")"
trap 'rm -rf "$test_dir"' EXIT
xcrun clang -fobjc-arc -Wall -Wextra -Werror -Wno-unused-parameter -mmacosx-version-min=13.0 \
  "$project_dir/tests/text_commit_rollback_test.m" "$project_dir/src/QTTextClientBridge.m" "$project_dir/src/QTEditingHelpers.m" "$project_dir/src/QTChineseConverter.mm" -lc++ \
  -framework Foundation -framework Cocoa -framework InputMethodKit -L"$project_dir/engine/lib" -lrime -Wl,-rpath,"$project_dir/engine/lib" -o "$test_dir/rollback-test"
"$test_dir/rollback-test"
