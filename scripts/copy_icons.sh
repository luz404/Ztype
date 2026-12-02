#!/bin/bash
# Copy the reviewed assets only. Does not regenerate fonts, register or launch an IM.
set -euo pipefail
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
if [[ $# != 1 ]]; then
    printf '%s\n' 'Usage: copy_icons.sh app-Contents-Resources-directory' >&2
    exit 2
fi
/usr/bin/python3 - "$project_dir/Resources/Icons" <<'PY'
import hashlib, json, pathlib, sys
directory = pathlib.Path(sys.argv[1])
manifest = json.loads((directory / 'manifest.json').read_text())
for item in manifest['files']:
    path = directory / item['file']
    if path.parent != directory or hashlib.sha256(path.read_bytes()).hexdigest() != item['sha256']:
        raise SystemExit('Icon asset hash mismatch: ' + item['file'])
PY
mkdir -p "$1"
cp "$project_dir/Resources/Icons/QuietTypeTemplate.tiff" "$1/"
cp "$project_dir/Resources/Icons/QuietTypeTemplate.pdf" "$1/"
cp "$project_dir/Resources/Icons/QuietTypeApp.icns" "$1/"
