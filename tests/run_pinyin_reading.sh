#!/bin/bash
# #56 多音字按词注音（用仓库里的 Resources/Pinyin/phrase_readings.txt）。
set -euo pipefail
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/quiettype-pinyin-reading.XXXXXX")"
trap 'rm -rf "$test_dir"' EXIT
xcrun clang -fobjc-arc -Wall -Wextra -Werror -mmacosx-version-min=13.0 \
  "$project_dir/tests/pinyin_reading_test.m" "$project_dir/src/QTPinyinReading.m" \
  -framework Foundation -o "$test_dir/pinyin-reading-test"
"$test_dir/pinyin-reading-test" "$project_dir/Resources/Pinyin/phrase_readings.txt" "$test_dir"
