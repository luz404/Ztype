#!/bin/bash
# #46 #9: the input method's sandboxed-app cache cleaner. Temporary folder
# only; never the real per-user cache directory or NSWorkspace notifications.
set -euo pipefail
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/quiettype-sandbox-cache.XXXXXX")"
trap 'rm -rf "$test_dir"' EXIT
xcrun clang -fobjc-arc -fmodules -fmodules-cache-path="$test_dir/module-cache" \
  -Wall -Wextra -Werror -Wno-unused-parameter -mmacosx-version-min=13.0 \
  "$project_dir/tests/sandbox_cache_watcher_test.m" \
  "$project_dir/src/QTSandboxCacheCleaner.m" "$project_dir/src/QTSandboxCacheWatcher.m" \
  -framework Cocoa -o "$test_dir/sandbox-cache-watcher-test"
"$test_dir/sandbox-cache-watcher-test" "$test_dir"
