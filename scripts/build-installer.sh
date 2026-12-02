#!/bin/bash
set -euo pipefail
project_dir="$(cd "$(dirname "$0")/.." && pwd -P)"
# --unnotarized-test is only for scripts/test-package.sh (#26): it skips the
# stapled-ticket check below and nothing else. Release builds never pass it.
unnotarized_test=0
if [[ "${1:-}" = '--unnotarized-test' ]]; then unnotarized_test=1; shift; fi
[[ "$#" -eq 2 ]] || { printf '%s\n' 'Usage: build-installer.sh [--unnotarized-test] NOTARIZED_ZTYPE_APP NEW_OUTPUT_DIRECTORY' >&2; exit 2; }
payload_app="$1"
output_dir="$2"
[[ "$payload_app" = /* && "$output_dir" = /* ]] || { printf '%s\n' 'Use absolute paths.' >&2; exit 2; }
[[ "$(basename "$payload_app")" = 'Ztype.app' ]] || { printf '%s\n' 'Payload application must be named Ztype.app.' >&2; exit 2; }
[[ -d "$payload_app/Contents" && ! -e "$output_dir" ]] || { printf '%s\n' 'Payload missing or output already exists.' >&2; exit 2; }
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$payload_app/Contents/Info.plist")" = 'org.quiettype.inputmethod.QuietType' ]]
if [[ "$unnotarized_test" -eq 1 ]]; then
    printf '%s\n' 'TEST ONLY: skipping the stapled-ticket check; this installer is NOT notarized.' >&2
else
    [[ -f "$payload_app/Contents/CodeResources" ]] || { printf '%s\n' 'Payload needs its own stapled ticket.' >&2; exit 1; }
fi
app="$output_dir/Ztype Installer.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$output_dir/module-cache"
cp "$project_dir/installer/Info.plist" "$app/Contents/Info.plist"
cp "$project_dir/Resources/Icons/QuietTypeApp.icns" "$app/Contents/Resources/"
cp "$project_dir/LICENSE" "$app/Contents/Resources/LICENSE.txt"
/usr/bin/ditto -c -k --keepParent "$payload_app" "$app/Contents/Resources/ZtypePayload.zip"
# Version and executable digest let the installer tell an update from a
# reinstall of the same build (#14).
/usr/bin/python3 - "$app/Contents/Resources" "$payload_app" <<'PY'
import hashlib,plistlib,sys
from pathlib import Path
root, payload = Path(sys.argv[1]), Path(sys.argv[2])
info = plistlib.loads((payload/'Contents/Info.plist').read_bytes())
(root/'PayloadManifest.plist').write_bytes(plistlib.dumps({
    'SHA256': hashlib.sha256((root/'ZtypePayload.zip').read_bytes()).hexdigest(),
    'ExecutableSHA256': hashlib.sha256((payload/'Contents/MacOS/QuietType').read_bytes()).hexdigest(),
    'Version': info['CFBundleShortVersionString'], 'Build': info['CFBundleVersion']}))
PY
/usr/bin/xcrun clang -fobjc-arc -fmodules -fmodules-cache-path="$output_dir/module-cache" \
    -Wall -Wextra -Wno-unused-parameter -mmacosx-version-min=13.0 -arch arm64 \
    "$project_dir"/installer/*.m "$project_dir/src/QTSandboxCacheCleaner.m" -framework Cocoa -framework Carbon -framework Security \
    -o "$app/Contents/MacOS/ZtypeInstaller"
/usr/bin/codesign --force --sign - --options runtime "$app"
/usr/bin/codesign --verify --strict "$app"
printf 'Prepared development installer: %s\n' "$app"
printf '%s\n' 'NOT FOR DISTRIBUTION: sign and notarize the installer separately before packaging.'
