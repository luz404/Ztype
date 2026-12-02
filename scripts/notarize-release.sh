#!/bin/bash
# Explicit maintainer action: sign a COPY and upload that copy to Apple.
# Never builds, installs, launches, changes credentials, or falls back to ad hoc.
set -euo pipefail
umask 077

usage() {
    cat <<'USAGE'
Usage: bash scripts/notarize-release.sh --identity SHA1 --keychain-profile NAME
       [--work-dir /absolute/new/directory] [--wait-timeout 20m]

Requires an existing, valid Developer ID Application signing identity and an
already-configured notarytool Keychain profile. This command contacts Apple,
signs a separate copy of build/Ztype.app, and uploads the copy for notarization.
It never exports credentials or creates a Keychain profile; system tools use
the existing signing identity and stored profile.
USAGE
}
die() { printf 'Release not ready: %s\n' "$*" >&2; exit 1; }
identity=''; profile=''; work_dir=''; wait_timeout='20m'
while [[ $# -gt 0 ]]; do
    case "$1" in
        --identity|--keychain-profile|--work-dir|--wait-timeout)
            [[ $# -ge 2 && -n "$2" ]] || die "Missing value for $1"
            case "$1" in
                --identity) identity="$2" ;;
                --keychain-profile) profile="$2" ;;
                --work-dir) work_dir="$2" ;;
                --wait-timeout) wait_timeout="$2" ;;
            esac
            shift 2 ;;
        --help|-h) usage; exit 0 ;;
        *) usage >&2; die "Unknown argument: $1" ;;
    esac
done
[[ "$identity" =~ ^[0-9A-Fa-f]{40}$ ]] || die '--identity must be the 40-character SHA-1 of a Developer ID Application identity.'
[[ -n "$profile" && ${#profile} -le 128 && "$profile" != -* && ! "$profile" =~ [[:cntrl:]] ]] || die '--keychain-profile must name an already-configured profile.'
[[ "$wait_timeout" =~ ^[1-9][0-9]*[smh]?$ ]] || die 'Invalid --wait-timeout; use a positive duration such as 20m.'
identity="$(printf '%s' "$identity" | /usr/bin/tr '[:lower:]' '[:upper:]')"
project_dir="$(cd "$(dirname "$0")/.." && pwd -P)"
source_app="$project_dir/build/Ztype.app"
entitlements="$project_dir/Resources/Release.entitlements.plist"
[[ -n "$work_dir" ]] || work_dir="$project_dir/../work/notarized-release-$(date '+%Y%m%d-%H%M%S')-$$"

# Validate the destination without creating it. No output goes into the repo.
work_dir="$(/usr/bin/python3 - "$work_dir" "$project_dir" <<'PY'
from pathlib import Path
import sys
p = Path(sys.argv[1])
if not p.is_absolute() or p.exists() or p.is_symlink():
    raise SystemExit('Work directory must be an absolute, new path.')
p = p.resolve()
repo = Path(sys.argv[2]).resolve()
if p == repo or repo in p.parents:
    raise SystemExit('Work directory must be outside the source repository.')
print(p)
PY
)" || die 'Invalid work directory.'

# A syntactically valid fingerprint is not sufficient: require a usable
# Developer ID Application identity, not Apple Development or an ad-hoc token.
identities="$(/usr/bin/security find-identity -v -p codesigning)" || die 'Unable to enumerate valid signing identities.'
if ! printf '%s\n' "$identities" | /usr/bin/awk -v fingerprint="$identity" \
    '$2 == fingerprint && /"Developer ID Application: / { found=1 } END { exit !found }'; then
    die 'No matching valid Developer ID Application identity. Nothing was signed or uploaded.'
fi
unset identities
notarytool="$(/usr/bin/xcrun --find notarytool)" || die 'notarytool is unavailable.'
stapler="$(/usr/bin/xcrun --find stapler)" || die 'stapler is unavailable.'
[[ -d "$source_app" && ! -L "$source_app" ]] || die 'Build build/Ztype.app before running this script.'
# 测试包的版本清单带 "channel"（#31）；正式包绝不能带，带了就拒绝。
if /usr/bin/grep -q '"channel"' "$source_app/Contents/Resources/versions.json" 2>/dev/null; then die 'build/Ztype.app carries a test-channel marker; rebuild with scripts/build.sh.'; fi
[[ -f "$entitlements" && ! -L "$entitlements" ]] || die 'Release entitlements are missing.'
/usr/bin/plutil -lint "$entitlements" >/dev/null
/usr/bin/codesign --verify --deep --strict "$source_app"
version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$source_app/Contents/Info.plist")"
build="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$source_app/Contents/Info.plist")"
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$source_app/Contents/Info.plist")" == 'org.quiettype.inputmethod.QuietType' ]] || die 'Unexpected bundle identifier.'
[[ "$version" =~ ^[0-9][0-9A-Za-z._+-]*$ && "$build" =~ ^[0-9][0-9A-Za-z._+-]*$ ]] || die 'Invalid app version/build.'
[[ "$(/usr/bin/lipo -archs "$source_app/Contents/MacOS/QuietType")" == 'arm64' ]] || die 'This release workflow currently verifies arm64 only.'

printf '%s\n' 'This maintainer command will upload a signed copy of Ztype.app to Apple.' \
    'Checking the existing notarytool profile first; no credentials are exported or stored.'
# history validates the existing profile before any signing/upload. Its team
# history is discarded; do not persist account history in release evidence.
/usr/bin/python3 - "$notarytool" "$profile" <<'PY'
import subprocess, sys
try:
    result = subprocess.run([sys.argv[1], 'history', '--keychain-profile', sys.argv[2],
                             '--output-format', 'json'], capture_output=True, timeout=60)
except (OSError, subprocess.TimeoutExpired):
    raise SystemExit('Notary profile preflight failed or timed out; nothing signed or uploaded.')
if result.returncode:
    raise SystemExit('Notary profile preflight failed: check the existing profile, authorization, and network. Nothing signed or uploaded.')
PY

/bin/mkdir -p "$(dirname "$work_dir")"
/bin/mkdir "$work_dir" # Exclusive: never reuse another release attempt.
phase='copy'; ready=0
finish() {
    local status=$?
    trap - EXIT
    if [[ "$ready" -ne 1 ]]; then
        printf 'NOT_READY\nphase=%s\nexit=%s\n' "$phase" "$status" > "$work_dir/NOT_READY.txt"
        printf 'Release not ready; preserved evidence and intermediate files: %s\n' "$work_dir" >&2
        [[ "$status" -ne 0 ]] || status=1
    fi
    exit "$status"
}
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
app="$work_dir/Ztype.app"
/usr/bin/ditto "$source_app" "$app"
/usr/bin/codesign --verify --deep --strict "$app"
phase='sign'
for library in "$app"/Contents/Frameworks/*.dylib; do
    [[ -L "$library" ]] && continue
    [[ -f "$library" ]] || die 'Missing bundled dynamic library.'
    /usr/bin/codesign --force --sign "$identity" --timestamp --options runtime "$library" >> "$work_dir/sign.log" 2>&1
done
/usr/bin/codesign --force --sign "$identity" --timestamp --options runtime \
    --entitlements "$entitlements" "$app" >> "$work_dir/sign.log" 2>&1
/usr/bin/codesign --verify --deep --strict "$app" >> "$work_dir/sign.log" 2>&1
/usr/bin/codesign --display --verbose=4 "$app" > "$work_dir/signature.txt" 2>&1

json_field() {
    /usr/bin/python3 - "$1" "$2" <<'PY'
import json, sys
with open(sys.argv[1], encoding='utf-8') as f:
    value = json.load(f).get(sys.argv[2])
if not isinstance(value, str) or not value:
    raise SystemExit(1)
print(value)
PY
}
phase='submit'
# This intermediate archive is never the deliverable, including after timeout.
upload_zip="$work_dir/NOT_FOR_DISTRIBUTION-submit.zip"
/usr/bin/ditto -c -k --keepParent "$app" "$upload_zip"
"$notarytool" submit "$upload_zip" --keychain-profile "$profile" --no-wait --output-format json \
    > "$work_dir/submit.json" 2> "$work_dir/submit.stderr"
submission_id="$(json_field "$work_dir/submit.json" id)" || die 'No submission ID; inspect submit.json and submit.stderr.'
[[ "$submission_id" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]] || die 'Unexpected submission ID format.'
printf '%s\n' "$submission_id" > "$work_dir/submission-id.txt"
phase='wait'
wait_exit=0
"$notarytool" wait "$submission_id" --keychain-profile "$profile" --timeout "$wait_timeout" --output-format json \
    > "$work_dir/wait.json" 2> "$work_dir/wait.stderr" || wait_exit=$?
notary_status="$(json_field "$work_dir/wait.json" status 2>/dev/null)" || notary_status='Unknown'
if [[ "$notary_status" == 'Accepted' || "$notary_status" == 'Invalid' || "$notary_status" == 'Rejected' ]]; then
    phase='notary-log'
    "$notarytool" log "$submission_id" --keychain-profile "$profile" "$work_dir/notary-log.json" \
        > "$work_dir/notary-log.stdout" 2> "$work_dir/notary-log.stderr" || die 'Unable to retrieve the notary log; no deliverable produced.'
fi
[[ "$wait_exit" -eq 0 && "$notary_status" == 'Accepted' ]] || die "Notarization status: $notary_status (wait exit $wait_exit). Submission $submission_id may still be processing after a timeout; keep this work directory."
phase='staple-and-assess'
"$stapler" staple "$app" > "$work_dir/staple.log" 2>&1
"$stapler" validate "$app" > "$work_dir/staple-validation.log" 2>&1
/usr/bin/codesign --verify --deep --strict "$app" > "$work_dir/final-signature-check.log" 2>&1
/usr/sbin/spctl --assess --type execute --verbose=4 "$app" > "$work_dir/gatekeeper.log" 2>&1
phase='package'
final_zip="$work_dir/Ztype-$version-notarized-macos-arm64.zip"
/usr/bin/ditto -c -k --keepParent "$app" "$final_zip"
(cd "$work_dir" && /usr/bin/shasum -a 256 "$(basename "$final_zip")" > SHA256.txt)
printf 'APP_NOTARIZATION_READY\nversion=%s\nbuild=%s\nsubmission=%s\narchive=%s\n' \
    "$version" "$build" "$submission_id" "$(basename "$final_zip")" > "$work_dir/APP_NOTARIZATION_READY.txt"
ready=1
printf 'Notarized app archive: %s\n' "$final_zip"
printf '%s\n' 'This is the notarized app only, not a complete installer/test package.' \
    'Integrate it with the distribution instructions and complete a real download/install/IME test before publishing.'
