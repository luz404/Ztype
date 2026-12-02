#!/bin/bash
set -euo pipefail
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
build_dir="$project_dir/build"
app_dir="$build_dir/Ztype.app"
engine_dir="$project_dir/engine"
/usr/bin/python3 "$engine_dir/verify_assets.py"
if [[ ! -f "$engine_dir/include/rime_api.h" || ! -d "$engine_dir/lib" || ! -f "$engine_dir/share/quiet_pinyin.schema.yaml" ]]; then
    printf '%s\n' 'Missing bundled engine. Prepare engine/include, engine/lib, engine/share first.' >&2
    exit 1
fi
mkdir -p "$app_dir/Contents/MacOS" "$app_dir/Contents/Frameworks" "$app_dir/Contents/Resources/rime" "$build_dir/module-cache"
export CLANG_MODULE_CACHE_PATH="$build_dir/module-cache"
cp "$project_dir/Resources/Info.plist" "$app_dir/Contents/Info.plist"
cp "$project_dir/Resources/InfoPlist.strings" "$app_dir/Contents/Resources/InfoPlist.strings"
"$project_dir/scripts/copy_icons.sh" "$app_dir/Contents/Resources"
# Remove obsolete bundled dictionaries when the selected lexicon changes.
/usr/bin/rsync -a --delete "$engine_dir/share/" "$app_dir/Contents/Resources/rime/"
for library in "$engine_dir"/lib/*.dylib; do
    destination="$app_dir/Contents/Frameworks/$(basename "$library")"
    if [[ -L "$library" ]]; then
        ln -sfn "$(readlink "$library")" "$destination"
    else
        cp "$library" "$destination"
    fi
done
/usr/bin/ditto "$engine_dir/licenses" "$app_dir/Contents/Resources/licenses"
/usr/bin/ditto "$project_dir/Resources/Voice" "$app_dir/Contents/Resources/Voice"
# #56 多音字词表（QTPinyinReading 第一次注音时才读）。
/usr/bin/ditto "$project_dir/Resources/Pinyin" "$app_dir/Contents/Resources/Pinyin"
cp "$engine_dir/downloads.lock.json" "$app_dir/Contents/Resources/downloads.lock.json"
cp "$engine_dir/ranking-plugin.lock.json" "$app_dir/Contents/Resources/ranking-plugin.lock.json"
cp "$engine_dir/sentence-model.lock.json" "$app_dir/Contents/Resources/sentence-model.lock.json"
# #31: small version manifest for settings / input menu; fails on a malformed lock.
/usr/bin/python3 "$project_dir/scripts/generate_versions.py" "$engine_dir" "$app_dir/Contents/Resources/versions.json"
cp "$project_dir/LICENSE" "$app_dir/Contents/Resources/Ztype-LICENSE.txt"
translation_dir="$project_dir/Resources/Translations"
if [[ ! -f "$translation_dir/english_glosses.json" ]]; then
    printf '%s\n' 'Missing bundled English glossary. Run scripts/prepare_glossary.py with the pinned CC-CEDICT source.' >&2
    exit 1
fi
mkdir -p "$app_dir/Contents/Resources/Translations"
cp "$translation_dir/english_glosses.json" "$app_dir/Contents/Resources/Translations/"
for notice in "$translation_dir"/*.txt "$translation_dir"/*manifest*.json "$translation_dir"/editorial_overrides.json; do
    [[ -f "$notice" ]] && cp "$notice" "$app_dir/Contents/Resources/Translations/"
done

# Build for the current Mac. The bundled official librime may contain additional
# slices, but we only claim the architecture actually compiled and verified here.
# 本地语音输入（macOS 26 端侧识别）是 Swift 写的，单独编成目标文件再一起链接；
# Swift 运行库用系统自带的（macOS 13 起都在 /usr/lib/swift）。
swift_object="$build_dir/QTVoiceRecognizer.o"
xcrun swiftc -parse-as-library -O -swift-version 5 -target arm64-apple-macos13.0 \
    -module-name ZtypeVoice -module-cache-path "$CLANG_MODULE_CACHE_PATH" \
    -c "$project_dir/src/QTVoiceRecognizer.swift" -o "$swift_object"
swift_toolchain_lib="$(dirname "$(xcrun -f swiftc)")/../lib/swift/macosx"
xcrun clang -fobjc-arc -fmodules -fmodules-cache-path="$CLANG_MODULE_CACHE_PATH" \
    -Wall -Wextra -Wno-unused-parameter -mmacosx-version-min=13.0 \
    -I"$engine_dir/include" "$project_dir"/src/*.m "$project_dir"/src/*.mm -lc++ "$swift_object" \
    -L"$(xcrun --show-sdk-path)/usr/lib/swift" -L"$swift_toolchain_lib" -Wl,-rpath,/usr/lib/swift -Wl,-weak_framework,FoundationModels -Wl,-weak_framework,Speech \
    -L"$app_dir/Contents/Frameworks" -lrime -Wl,-needed-lrime-lua -Wl,-needed-lrime-octagram \
    -framework Cocoa -framework InputMethodKit -framework Carbon -framework QuartzCore -framework Security -framework Speech -framework AVFoundation \
    -Wl,-rpath,@executable_path/../Frameworks \
    -o "$app_dir/Contents/MacOS/QuietType"

# #59 本地神经重排：librime-lua 的过滤器 lua/quiet_neural.lua 用 package.loadlib 加载它（纯 C + Accelerate 推理）。
# #81 整句多路解码（QTDecoder.cpp）也在这个库里：读 librime 编好的词典、调 librime / librime-octagram 导出的接口。
xcrun clang -fobjc-arc -dynamiclib -O2 -fvisibility=hidden -Wall -Wextra -Wno-unused-parameter -mmacosx-version-min=13.0 \
    "$project_dir/src/neural/QTNeuralModel.c" "$project_dir/src/neural/QTNeuralLua.m" "$project_dir/src/neural/QTDecoder.cpp" \
    -L"$app_dir/Contents/Frameworks" -lrime-lua -lrime -lrime-octagram -lc++ -framework Foundation -framework Accelerate \
    -install_name @rpath/libquiet_neural.dylib -Wl,-rpath,@loader_path \
    -o "$app_dir/Contents/Frameworks/libquiet_neural.dylib"

# Normalize IDs and all load commands to the real copied filename, including
# universal-library slices. Alias leaves are rejected by Hardened Runtime.
/usr/bin/python3 "$project_dir/scripts/fix-bundled-library-paths.py" "$app_dir"
for library in "$app_dir"/Contents/Frameworks/*.dylib; do
    [[ -L "$library" ]] && continue
    codesign --force --sign - "$library"
done
codesign --force --sign - "$app_dir"
codesign --verify --deep --strict "$app_dir"
plutil -lint "$app_dir/Contents/Info.plist"
printf 'Built %s\n' "$app_dir"
printf '%s\n' 'This script does not install, register, launch, or select the input method.'
