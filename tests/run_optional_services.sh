#!/bin/bash
set -euo pipefail
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/quiettype-optional-services.XXXXXX")"
trap 'rm -rf "$test_dir"' EXIT
xcrun clang -fobjc-arc -fmodules -fmodules-cache-path="$test_dir/module-cache" \
  -Wall -Wextra -Wno-unused-parameter -mmacosx-version-min=13.0 \
  "$project_dir/tests/optional_services_test.m" "$project_dir/src/QTOptionalServices.m" \
  "$project_dir/src/QTPreferences.m" \
  -framework Cocoa -framework Security -framework Speech -framework AVFoundation \
  -o "$test_dir/optional-services-test"
"$test_dir/optional-services-test"
