#!/bin/bash
# Maintainer release: notarized Ztype.app -> signed/notarized installer ->
# signed/notarized DMG. Uploads three copies to Apple; never installs anything.
# Usage: bash scripts/release-dmg.sh KEYCHAIN_PROFILE
set -euo pipefail
umask 022
profile="${1:?Usage: release-dmg.sh KEYCHAIN_PROFILE}"
project_dir="$(cd "$(dirname "$0")/.." && pwd -P)"
stamp="$(date '+%Y%m%d-%H%M%S')"
release_root="$project_dir/../work/release-$stamp"
mkdir -p "$release_root"
log() { printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$*"; }

identity="$(/usr/bin/security find-identity -v -p codesigning |
    /usr/bin/awk '/"Developer ID Application: .*\(9CR7N29TD5\)"/ { print $2; exit }')"
[[ "$identity" =~ ^[0-9A-F]{40}$ ]] || { echo 'No Developer ID Application identity for team 9CR7N29TD5.' >&2; exit 1; }

notarize() { # path-to-zip-or-dmg label
    log "上传 $2 到 Apple 公证…"
    xcrun notarytool submit "$1" --keychain-profile "$profile" --wait --timeout 60m \
        --output-format json > "$release_root/$2-notary.json"
    /usr/bin/python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print("  编号", d.get("id"), "状态", d.get("status")); sys.exit(d.get("status")!="Accepted")' \
        "$release_root/$2-notary.json"
}

log '1/4 输入法程序：签名并公证'
bash "$project_dir/scripts/notarize-release.sh" --identity "$identity" --keychain-profile "$profile" \
    --work-dir "$release_root/app" --wait-timeout 60m
app="$release_root/app/Ztype.app"

log '2/4 安装器：生成、签名并公证'
bash "$project_dir/scripts/build-installer.sh" "$app" "$release_root/installer"
installer="$release_root/installer/Ztype Installer.app"
rm -rf "$release_root/installer/module-cache"
/usr/bin/codesign --force --sign "$identity" --timestamp --options runtime "$installer"
/usr/bin/codesign --verify --deep --strict "$installer"
/usr/bin/ditto -c -k --keepParent "$installer" "$release_root/installer-submit.zip"
notarize "$release_root/installer-submit.zip" installer
xcrun stapler staple "$installer" > /dev/null
xcrun stapler validate "$installer" > /dev/null

log '3/4 DMG：制作、签名并公证'
version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")"
build="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$app/Contents/Info.plist")"
stage="$release_root/dmg-stage"
mkdir -p "$stage"
/usr/bin/ditto "$installer" "$stage/安装 Ztype.app"
cp "$project_dir/LICENSE" "$stage/许可.txt"
dmg="$release_root/Ztype-$version-build$build-macos-arm64.dmg"
/usr/bin/hdiutil create -volname 'Ztype' -srcfolder "$stage" -fs APFS -format ULFO "$dmg" > /dev/null
/usr/bin/codesign --force --sign "$identity" --timestamp "$dmg"
notarize "$dmg" dmg
xcrun stapler staple "$dmg" > /dev/null
xcrun stapler validate "$dmg" > /dev/null

log '4/4 系统安全检查（Gatekeeper）'
/usr/sbin/spctl --assess --type open --context context:primary-signature --verbose=2 "$dmg"
/usr/sbin/spctl --assess --type execute --verbose=2 "$installer"
(cd "$release_root" && /usr/bin/shasum -a 256 "$(basename "$dmg")" > "$(basename "$dmg").sha256.txt")
log "完成：$dmg"
