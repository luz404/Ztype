#!/bin/bash
# Local tools (v 模式): pure candidate generation and the Lua wire bridge (#43 dates,
# numbers, v1–v9 symbol groups). No input method, clipboard API or user data is used.
set -euo pipefail
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/quiettype-local-tools.XXXXXX")"
trap 'rm -rf "$test_dir"' EXIT
xcrun clang -fobjc-arc -fmodules -fmodules-cache-path="$test_dir/module-cache" \
  -Wall -Wextra -Werror -Wno-unused-parameter -mmacosx-version-min=13.0 \
  "$project_dir/tests/local_tools_test.m" "$project_dir/src/QTLocalTools.m" \
  -framework Foundation -o "$test_dir/local-tools-test"
"$test_dir/local-tools-test"
/usr/bin/python3 "$project_dir/tests/local_tools_lua_test.py"
