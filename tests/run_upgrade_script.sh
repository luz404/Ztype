#!/bin/bash
# scripts/upgrade.command in a real terminal (pseudo-tty), into a throwaway HOME.
# Never touches the real ~/Library; builds its own tiny ad-hoc signed Ztype.app.
set -euo pipefail
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/quiettype-upgrade-script.XXXXXX")"
trap 'rm -rf "$test_dir"' EXIT
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

make_app() { # $1 = app path, $2 = version
    local app="$1"
    mkdir -p "$app/Contents/MacOS"
    printf '#!/bin/sh\nexit 0\n' > "$app/Contents/MacOS/QuietType"
    chmod +x "$app/Contents/MacOS/QuietType"
    cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>org.quiettype.inputmethod.QuietType</string>
<key>CFBundleExecutable</key><string>QuietType</string>
<key>CFBundleShortVersionString</key><string>$2</string>
<key>CFBundleVersion</key><string>$2</string>
</dict></plist>
PLIST
    /usr/bin/codesign -s - --force "$app" >/dev/null 2>&1
}

pkg="$test_dir/pkg"; home="$test_dir/home"
mkdir -p "$pkg" "$home/Library/Input Methods"
cp "$project_dir/scripts/upgrade.command" "$pkg/upgrade.command"
make_app "$pkg/Ztype.app" 9.9.2
make_app "$home/Library/Input Methods/Ztype.app" 9.9.1

# A pseudo-terminal, like double-clicking the script in Terminal; UPGRADE is typed
# only after the prompt appears.
out="$(HOME="$home" UPGRADE_ANSWER=upgrade /usr/bin/python3 -I - "$pkg/upgrade.command" <<'PY' 2>&1 || true
import os, pty, sys, time
pid, fd = pty.fork()
if pid == 0:
    os.execv('/bin/bash', ['/bin/bash', sys.argv[1]])
buf = b''; sent = False; deadline = time.time() + 60
while time.time() < deadline:
    try:
        chunk = os.read(fd, 4096)
    except OSError:
        break
    if not chunk:
        break
    buf += chunk
    if not sent and '继续：'.encode() in buf:
        os.write(fd, b'UPGRADE\n'); sent = True
os.waitpid(pid, 0)
sys.stdout.write(buf.decode('utf-8', 'replace'))
PY
)"
case "$out" in
    *无法可靠读取进程列表*|*进程可见性校验失败*) fail "self-visibility check failed: $out" ;;
esac
if /usr/bin/pgrep -x QuietType >/dev/null; then
    # A real Ztype is running on this Mac: the script must refuse, and only for that reason.
    [[ "$out" == *仍在运行* ]] || fail "expected refusal because QuietType is running, got: $out"
    printf 'PASS: upgrade.command self-check (real QuietType running, refused as designed)\n'
    exit 0
fi
[[ "$out" == *'已安装 Ztype 9.9.2'* ]] || fail "upgrade did not finish: $out"
installed="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$home/Library/Input Methods/Ztype.app/Contents/Info.plist")"
[[ "$installed" == 9.9.2 ]] || fail "installed version $installed"
ls "$home/Library/Application Support/QuietType/App Backups/" | grep -q '^Ztype-9.9.1-' || fail 'old app not backed up'
[[ ! -e "$home/Library/Input Methods/.QuietType-upgrade.lock" ]] || fail 'lock left behind'
printf 'PASS: upgrade.command replaces the app, keeps a backup, leaves no lock\n'
