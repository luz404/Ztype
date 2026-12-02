#!/bin/bash
# Optional maintainer tool; the build uses committed assets and needs no fonts.
# Font outlines may vary by macOS version. Review preview.png after regeneration.
set -euo pipefail
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
icon_work="$(mktemp -d "${TMPDIR:-/tmp}/quiettype-icons.XXXXXX")"
trap 'rm -rf "$icon_work"' EXIT
xcrun clang -fobjc-arc -Wall -Wextra -Werror -framework Cocoa -framework CoreText \
    "$project_dir/scripts/generate_icons.m" -o "$icon_work/generate_icons"
"$icon_work/generate_icons" "$project_dir/Resources/Icons" "$icon_work/QuietTypeApp.iconset"
/usr/bin/sips -s format icns "$icon_work/QuietTypeApp.iconset/icon_512x512@2x.png" \
    --out "$project_dir/Resources/Icons/QuietTypeApp.icns"
/usr/bin/python3 - "$project_dir" <<'PY'
import hashlib, json, pathlib, sys
project = pathlib.Path(sys.argv[1])
directory = project / 'Resources/Icons'
names = ['QuietTypeTemplate.svg', 'QuietTypeTemplate.pdf', 'QuietTypeTemplate.tiff',
         'QuietTypeTemplate.png', 'QuietTypeTemplate@2x.png', 'QuietTypeApp.icns', 'preview.png']
manifest = {
    'design': 'Literal &_ only. One native input-source icon; mode state appears in its click menu.',
    'logical_size_pt': [24, 18],
    'tiff_pixel_representations': [[24, 18], [48, 36]],
    'source': 'Native CoreText outline rendering of &_ in macOS Menlo-Bold; no font file embedded.',
    'generator': 'scripts/generate_icons.m',
    'generator_sha256': hashlib.sha256((project / 'scripts/generate_icons.m').read_bytes()).hexdigest(),
    'files': [{'file': name, 'sha256': hashlib.sha256((directory / name).read_bytes()).hexdigest()} for name in names]
}
(directory / 'manifest.json').write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + '\n')
PY
printf '%s\n' 'Generated original glyph-outline assets and manifest; visually review preview.png.'
