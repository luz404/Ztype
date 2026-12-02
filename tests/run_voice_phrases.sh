#!/bin/bash
# 语音名句 / 成语近音纠错（用仓库里的 Resources/Voice/voice_phrases.txt）。
# 加一个参数（结果 tsv）就跑评测，输出到 stdout。
set -euo pipefail
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/quiettype-voice-phrases.XXXXXX")"
trap 'rm -rf "$test_dir"' EXIT
xcrun clang -fobjc-arc -O2 -Wall -Wextra -Wno-unused-parameter -mmacosx-version-min=13.0 \
  "$project_dir/tests/voice_phrases_test.m" "$project_dir/src/QTVoicePhrases.m" "$project_dir/src/QTPinyinReading.m" \
  -framework Foundation -o "$test_dir/voice-phrases-test"
"$test_dir/voice-phrases-test" "$project_dir/Resources/Voice/voice_phrases.txt" "$@"
