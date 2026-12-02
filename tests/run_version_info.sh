#!/bin/bash
# #31 version rows: manifest generation, test-package marker, settings window.
# Uses build/Ztype.app from scripts/build.sh; never installs or signs anything.
set -euo pipefail
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/quiettype-version-info.XXXXXX")"
trap 'rm -rf "$test_dir"' EXIT
app="$project_dir/build/Ztype.app"
generator="$project_dir/scripts/generate_versions.py"
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
[[ -f "$app/Contents/Resources/versions.json" ]] || fail 'build/Ztype.app has no versions.json; run scripts/build.sh'

# 1. Manifest equals the lock files, and the built app carries exactly that (no channel).
/usr/bin/python3 "$generator" "$project_dir/engine" "$test_dir/versions.json"
cmp -s "$test_dir/versions.json" "$app/Contents/Resources/versions.json" || fail 'built versions.json differs from a fresh generation'
/usr/bin/python3 -I - "$project_dir/engine" "$test_dir/versions.json" <<'PY' || fail 'manifest does not match lock files'
import json, sys
from pathlib import Path
engine = Path(sys.argv[1]); m = json.loads(Path(sys.argv[2]).read_text())
d = json.loads((engine / 'downloads.lock.json').read_text())
s = json.loads((engine / 'sentence-model.lock.json').read_text())
r = json.loads((engine / 'ranking-plugin.lock.json').read_text())
assert m['format_version'] == 1
assert m['engine']['version'] == d['librime_version']
assert m['engine']['release_commit'] in [f.get('url','') for f in d['files'] if 'librime/releases' in f.get('url','')][0]
assert m['dictionary']['commit'] == d['dictionary_commit']
assert d['dictionary_provider'].startswith(m['dictionary']['provider'])
assert m['sentence_model']['sha256'] == s['model']['sha256']
assert m['sentence_model']['repo'] == s['model']['repo'] and m['sentence_model']['release'] == s['model']['release']
assert m['plugins'] == {r['plugin']: r['source_commit_from_official_release'], s['plugin']['name']: s['plugin']['source_commit_from_official_release']}
assert 'channel' not in m and 'app' not in m
PY

# 2. A malformed lock fails the build instead of shipping an unknown version.
mkdir "$test_dir/bad-engine"
cp "$project_dir/engine/sentence-model.lock.json" "$project_dir/engine/ranking-plugin.lock.json" "$test_dir/bad-engine/"
/usr/bin/python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); del d["dictionary_commit"]; json.dump(d, open(sys.argv[2], "w"))' \
    "$project_dir/engine/downloads.lock.json" "$test_dir/bad-engine/downloads.lock.json"
if /usr/bin/python3 "$generator" "$test_dir/bad-engine" "$test_dir/bad.json" 2>/dev/null; then fail 'missing dictionary_commit accepted'; fi

# 3. --mark-test adds only channel=test.
cp "$test_dir/versions.json" "$test_dir/marked.json"
/usr/bin/python3 "$generator" --mark-test "$test_dir/marked.json"
/usr/bin/python3 -I -c 'import json,sys; a=json.load(open(sys.argv[1])); b=json.load(open(sys.argv[2])); assert b.pop("channel")=="test" and a==b' \
    "$test_dir/versions.json" "$test_dir/marked.json" || fail '--mark-test changed more than channel'

# 4. Only test-package.sh marks, only its signed copy, and before signing. Release scripts never mark.
grep -n -- '--mark-test' "$project_dir"/scripts/*.sh | grep -v '^[^:]*/test-package.sh:' && fail 'a non-test script writes the test marker'
mark_line="$(grep -n -- '--mark-test "\$app/Contents/Resources/versions.json"' "$project_dir/scripts/test-package.sh" | cut -d: -f1)"
copy_line="$(grep -n '^/usr/bin/ditto "\$source_app" "\$app"' "$project_dir/scripts/test-package.sh" | cut -d: -f1)"
sign_line="$(grep -n 'codesign --force --sign "\$identity"' "$project_dir/scripts/test-package.sh" | head -1 | cut -d: -f1)"
[[ -n "$mark_line" && "$copy_line" -lt "$mark_line" && "$mark_line" -lt "$sign_line" ]] || fail 'test-package.sh must mark the copy after ditto and before signing'

# 5. No version number is written into the source.
for pinned in "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$project_dir/Resources/Info.plist")" \
    1.17.0 99662ba0 20f968df 33e7814 ec52e48 dfcc151; do
    if grep -rnF -- "$pinned" "$project_dir/src"; then fail "src/ hard-codes $pinned"; fi
done

# 6. Settings window and menu text against the built bundle.
xcrun clang -fobjc-arc -fmodules -fmodules-cache-path="$test_dir/module-cache" \
  -Wall -Wextra -Werror -Wno-unused-parameter -Wno-deprecated-declarations -mmacosx-version-min=13.0 \
  -I"$project_dir/engine/include" \
  "$project_dir/tests/version_info_test.m" "$project_dir/src/QTClipboardHistory.m" \
  "$project_dir/src/QTPreferences.m" "$project_dir/src/QTPreferencesWindow.m" "$project_dir/src/QTTextImport.m" "$project_dir/src/QTForeignDictionary.m" "$project_dir/src/QTPinyinReading.m" \
  "$project_dir/src/QTOptionalServices.m" "$project_dir/src/QTRimeEngine.m" "$project_dir/src/QTUserDictionary.m" \
  "$project_dir/src/QTSelectionMemory.m" "$project_dir/src/QTGlossary.m" \
  -L"$project_dir/engine/lib" -lrime -Wl,-needed-lrime-lua -Wl,-needed-lrime-octagram -Wl,-rpath,"$project_dir/engine/lib" \
  -framework Cocoa -framework InputMethodKit -framework Security -framework Speech -framework AVFoundation \
  -o "$test_dir/version-info-test"
"$test_dir/version-info-test" "$app" "$project_dir/engine" "$test_dir"
printf '%s\n' 'version manifest / settings rows / test marker: OK'
