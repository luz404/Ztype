#!/bin/bash
set -euo pipefail
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
icon_work="$(mktemp -d "${TMPDIR:-/tmp}/quiettype-iconcheck.XXXXXX")"
trap 'rm -rf "$icon_work"' EXIT
icon_app="$icon_work/QuietType.app"
mkdir -p "$icon_app/Contents/Resources"
cp "$project_dir/Resources/Info.plist" "$icon_app/Contents/Info.plist"
"$project_dir/scripts/copy_icons.sh" "$icon_app/Contents/Resources"
xcrun clang -fobjc-arc -Wall -Wextra -Werror -framework Cocoa \
    "$project_dir/scripts/validate_icons.m" -o "$icon_work/validate_icons"
"$icon_work/validate_icons" "$icon_app"
