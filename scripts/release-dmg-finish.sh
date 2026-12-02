#!/bin/bash
# Resume release-dmg.sh after the DMG upload failed (network timeout): the app
# and installer in RELEASE_DIR are already notarized and stapled; this only
# submits the existing signed DMG, staples it and runs the Gatekeeper checks.
# Usage: bash scripts/release-dmg-finish.sh RELEASE_DIR KEYCHAIN_PROFILE
set -euo pipefail
release_root="$(cd "${1:?Usage: release-dmg-finish.sh RELEASE_DIR KEYCHAIN_PROFILE}" && pwd -P)"
profile="${2:?Usage: release-dmg-finish.sh RELEASE_DIR KEYCHAIN_PROFILE}"
log() { printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$*"; }

installer="$release_root/installer/Ztype Installer.app"
xcrun stapler validate "$installer" > /dev/null || { echo 'Installer in this release is not stapled; run release-dmg.sh again.' >&2; exit 1; }
dmgs=("$release_root"/Ztype-*-macos-arm64.dmg)
[ ${#dmgs[@]} -eq 1 ] && [ -f "${dmgs[0]}" ] || { echo 'Expected exactly one Ztype-*-macos-arm64.dmg.' >&2; exit 1; }
dmg="${dmgs[0]}"
/usr/bin/codesign --verify --strict "$dmg"

for attempt in 1 2 3; do
    log "上传 DMG 到 Apple 公证（第 $attempt 次）…"
    if xcrun notarytool submit "$dmg" --keychain-profile "$profile" --wait --timeout 60m \
        --output-format json > "$release_root/dmg-notary.json"; then break; fi
    [ "$attempt" -lt 3 ] || { echo 'DMG upload failed three times.' >&2; exit 1; }
    sleep 30
done
/usr/bin/python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print("  编号", d.get("id"), "状态", d.get("status")); sys.exit(d.get("status")!="Accepted")' \
    "$release_root/dmg-notary.json"
xcrun stapler staple "$dmg" > /dev/null
xcrun stapler validate "$dmg" > /dev/null

log '系统安全检查（Gatekeeper）'
/usr/sbin/spctl --assess --type open --context context:primary-signature --verbose=2 "$dmg"
/usr/sbin/spctl --assess --type execute --verbose=2 "$installer"
(cd "$release_root" && /usr/bin/shasum -a 256 "$(basename "$dmg")" > "$(basename "$dmg").sha256.txt")
log "完成：$dmg"
