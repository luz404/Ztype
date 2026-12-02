#!/bin/bash
# 真识别器：用系统合成语音生成一句中文，经同一条流式流程识别。不开麦克风、不装输入法。
set -euo pipefail
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/quiettype-voice-file.XXXXXX")"
trap 'rm -rf "$test_dir"' EXIT
xcrun swiftc -parse-as-library -O -swift-version 5 -target arm64-apple-macos13.0 -module-name ZtypeVoice \
  -module-cache-path "$test_dir/module-cache" -c "$project_dir/src/QTVoiceRecognizer.swift" -o "$test_dir/voice.o" 2>/dev/null
xcrun clang -fobjc-arc -fmodules -fmodules-cache-path="$test_dir/module-cache" -mmacosx-version-min=13.0 \
  "$project_dir/tests/voice_file_test.m" "$test_dir/voice.o" \
  -L"$(xcrun --show-sdk-path)/usr/lib/swift" -L"$(dirname "$(xcrun -f swiftc)")/../lib/swift/macosx" -Wl,-rpath,/usr/lib/swift \
  -framework Cocoa -framework AVFoundation -framework Speech -o "$test_dir/voice-file-test"
say -v Tingting -o "$test_dir/speech.aiff" "麻烦把会议纪要整理一下，发到群里。"
"$test_dir/voice-file-test" "$test_dir/speech.aiff" "整理一下"
QT_VOICE_REALTIME=1 "$test_dir/voice-file-test" "$test_dir/speech.aiff" "整理一下"
