#!/bin/bash
# Maintainer test package (#26): Developer ID-signed, NOT notarized.
# For the maintainer's own test Mac (Gatekeeper off) before release-dmg.sh.
# Never uploads to Apple, installs, launches, registers, or falls back to ad hoc.
# Usage: bash scripts/test-package.sh [--dmg]
set -euo pipefail
umask 022

usage() {
    cat <<'USAGE'
Usage: bash scripts/test-package.sh [--dmg]

Signs a copy of build/Ztype.app with the Developer ID Application identity of
team 9CR7N29TD5 and builds a Developer ID-signed installer from it. Nothing is
sent to Apple for notarization. Output: ../work/test-<time>-NOT-NOTARIZED/.
  --dmg   also make a signed (not notarized) DMG, for a pre-release rehearsal.
Run scripts/build.sh first. Never distribute the output.
USAGE
}
make_dmg=0
case "$#:${1:-}" in
    0:) ;;
    1:--dmg) make_dmg=1 ;;
    1:-h|1:--help) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
esac

project_dir="$(cd "$(dirname "$0")/.." && pwd -P)"
source_app="$project_dir/build/Ztype.app"
entitlements="$project_dir/Resources/Release.entitlements.plist"
log() { printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$*"; }
die() { printf '测试包未完成：%s\n' "$*" >&2; exit 1; }

# Same identity lookup as release-dmg.sh. No ad-hoc or Apple Development fallback.
identity="$(/usr/bin/security find-identity -v -p codesigning |
    /usr/bin/awk '/"Developer ID Application: .*\(9CR7N29TD5\)"/ { print $2; exit }')"
[[ "$identity" =~ ^[0-9A-F]{40}$ ]] || die 'No Developer ID Application identity for team 9CR7N29TD5.'

# Same payload checks as notarize-release.sh.
[[ -d "$source_app" && ! -L "$source_app" ]] || die '先运行 scripts/build.sh 生成 build/Ztype.app。'
[[ -f "$entitlements" && ! -L "$entitlements" ]] || die 'Release entitlements are missing.'
/usr/bin/plutil -lint "$entitlements" > /dev/null
/usr/bin/codesign --verify --deep --strict "$source_app"
version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$source_app/Contents/Info.plist")"
build="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$source_app/Contents/Info.plist")"
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$source_app/Contents/Info.plist")" == 'org.quiettype.inputmethod.QuietType' ]] || die 'Unexpected bundle identifier.'
[[ "$version" =~ ^[0-9][0-9A-Za-z._+-]*$ && "$build" =~ ^[0-9][0-9A-Za-z._+-]*$ ]] || die 'Invalid app version/build.'
[[ "$(/usr/bin/lipo -archs "$source_app/Contents/MacOS/QuietType")" == 'arm64' ]] || die 'This workflow currently verifies arm64 only.'

stamp="$(date '+%Y%m%d-%H%M%S')"
out="$project_dir/../work/test-$stamp-NOT-NOTARIZED"
[[ ! -e "$out" ]] || die "输出目录已存在：$out"
/bin/mkdir -p "$(dirname "$out")"
/bin/mkdir "$out"
out="$(cd "$out" && pwd -P)"
done_ok=0
trap '[[ "$done_ok" -eq 1 ]] || { printf "FAILED\n" > "$out/FAILED-NOT-READY.txt"; printf "测试包未完成，中间文件保留在：%s\n" "$out" >&2; }' EXIT

log "1/3 输入法程序：Developer ID 签名（不公证）"
/bin/mkdir "$out/app"
app="$out/app/Ztype.app"
/usr/bin/ditto "$source_app" "$app"
# #31: only this signed copy says "测试版" in settings and the input menu;
# build/Ztype.app (used by release-dmg.sh) keeps no channel marker.
/usr/bin/python3 "$project_dir/scripts/generate_versions.py" --mark-test "$app/Contents/Resources/versions.json"
# Keep identical to notarize-release.sh lines 116-124 (signing of the release copy).
for library in "$app"/Contents/Frameworks/*.dylib; do
    [[ -L "$library" ]] && continue
    [[ -f "$library" ]] || die 'Missing bundled dynamic library.'
    /usr/bin/codesign --force --sign "$identity" --timestamp --options runtime "$library" >> "$out/sign.log" 2>&1
done
/usr/bin/codesign --force --sign "$identity" --timestamp --options runtime \
    --entitlements "$entitlements" "$app" >> "$out/sign.log" 2>&1
/usr/bin/codesign --verify --deep --strict "$app" >> "$out/sign.log" 2>&1
/usr/bin/codesign --display --verbose=4 "$app" > "$out/signature.txt" 2>&1

# The installer's own requirement (installer/QTInstallerSystem.m, QTValidateSignedPayload).
# Keep in sync: if this passes, the installer accepts the payload signature.
requirement='anchor apple generic and identifier "org.quiettype.inputmethod.QuietType" and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = "9CR7N29TD5"'
/usr/bin/codesign --verify --deep --strict --test-requirement="=$requirement" "$app" \
    || die '签好的程序不满足安装器的签名要求。'

log "2/3 安装器：生成并 Developer ID 签名（不公证）"
bash "$project_dir/scripts/build-installer.sh" --unnotarized-test "$app" "$out/installer"
rm -rf "$out/installer/module-cache"
installer="$out/安装 Ztype ${version}-build${build}（测试-未公证）.app"
/bin/mv "$out/installer/Ztype Installer.app" "$installer"
/bin/rmdir "$out/installer"
/usr/bin/codesign --force --sign "$identity" --timestamp --options runtime "$installer" >> "$out/sign.log" 2>&1
/usr/bin/codesign --verify --deep --strict "$installer" >> "$out/sign.log" 2>&1
manifest="$installer/Contents/Resources/PayloadManifest.plist"
[[ "$(/usr/libexec/PlistBuddy -c 'Print :Version' "$manifest")" == "$version" &&
   "$(/usr/libexec/PlistBuddy -c 'Print :Build' "$manifest")" == "$build" ]] || die 'PayloadManifest 版本与程序不一致。'
executable_sha="$(/usr/libexec/PlistBuddy -c 'Print :ExecutableSHA256' "$manifest")"

dmg=''
if [[ "$make_dmg" -eq 1 ]]; then
    log "3/3 DMG：制作并签名（不公证）"
    stage="$out/dmg-stage"
    /bin/mkdir "$stage"
    /usr/bin/ditto "$installer" "$stage/$(basename "$installer")"
    cp "$project_dir/LICENSE" "$stage/许可.txt"
    dmg="$out/Ztype-$version-build$build-测试-NOT-NOTARIZED.dmg"
    /usr/bin/hdiutil create -volname 'Ztype 测试' -srcfolder "$stage" -fs APFS -format ULFO "$dmg" > /dev/null
    /usr/bin/codesign --force --sign "$identity" --timestamp "$dmg" >> "$out/sign.log" 2>&1
    rm -rf "$stage"
else
    log "3/3 DMG：跳过（需要时加 --dmg）"
fi

commit="$(git -C "$project_dir" rev-parse HEAD 2>/dev/null || echo unknown)"
if [[ -n "$(git -C "$project_dir" status --porcelain 2>/dev/null)" ]]; then dirty='是（有未提交改动，不能据此发正式版）'; else dirty='否'; fi
cat > "$out/测试包说明-NOT-NOTARIZED.txt" <<INFO
Ztype 测试包 —— 未公证（NOT NOTARIZED），不要外发，不要上传 GitHub
只在已关闭 Gatekeeper 的测试机上安装。用户试过说「没问题」后，
主控在同一个 commit、干净工作区上运行 scripts/release-dmg.sh 出正式公证包。

打包时间：$(date '+%Y-%m-%d %H:%M:%S')
commit：$commit
工作区有未提交改动：$dirty
Version：$version
Build：$build
ExecutableSHA256：$executable_sha
签名：Developer ID Application（团队 9CR7N29TD5），已通过安装器签名要求自检
安装器：$(basename "$installer")
DMG：${dmg:+$(basename "$dmg")}${dmg:-未生成}
INFO
[[ -z "$dmg" ]] || (cd "$out" && /usr/bin/shasum -a 256 "$(basename "$dmg")" > "$(basename "$dmg").sha256.txt")
done_ok=1
log "完成（未公证，仅供测试）：$out"
printf '  安装器：%s\n' "$installer"
[[ -z "$dmg" ]] || printf '  DMG：%s\n' "$dmg"
printf '%s\n' '本脚本不安装、不启动、不登记输入法。'
