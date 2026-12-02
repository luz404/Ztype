#!/bin/bash
# Read-only app/system inspection. Writes only its own temporary report.
# No launch, registration changes, permissions, signing, user text, or userdb.
set -u
umask 077
skip_logs=0
wechat_path=''
while [[ $# -gt 0 ]]; do
    case "$1" in
        --skip-logs) skip_logs=1; shift ;;
        --wechat)
            [[ $# -ge 2 && -d "$2/Contents" ]] || { printf '%s\n' 'Use --wechat /path/to/WeChat.app' >&2; exit 2; }
            wechat_path="$2"; shift 2 ;;
        --help|-h)
            printf '%s\n' 'Usage: bash diagnose-input-connection.sh [--wechat /path/to/WeChat.app] [--skip-logs]'
            exit 0 ;;
        *) printf 'Unknown argument: %s\n' "$1" >&2; exit 2 ;;
    esac
done
[[ "$(/usr/bin/uname -s)" == Darwin ]] || { printf '%s\n' 'This diagnostic is for macOS.' >&2; exit 2; }
if [[ -t 0 && "$skip_logs" -eq 0 ]]; then
    printf '%s\n' '请先在微信普通聊天输入框选择 Ztype（旧版 QuietType），让“自动跳回”发生一次；不用输入或发送文字。'
    read -r -p '完成后回到这里按回车生成只读诊断报告：' reply || exit 2
fi
report_dir="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp/}/Ztype-check.XXXXXX")" || exit 1
report="$report_dir/Ztype-diagnostics.txt"

# Replace the literal home path, without evaluating it as a regular expression.
redact_home() {
    local line replacement='<home>'
    while IFS= read -r line || [[ -n "$line" ]]; do
        printf '%s\n' "${line//"$HOME"/$replacement}"
    done
}
plist_value() {
    /usr/libexec/PlistBuddy -c "Print :$2" "$1/Contents/Info.plist" 2>/dev/null || printf '%s\n' '(not available)'
}
describe_app() {
    local app="$1"
    printf 'Path: %s\n' "$app" | redact_home
    printf 'Bundle ID: '; plist_value "$app" CFBundleIdentifier
    printf 'Version: '; plist_value "$app" CFBundleShortVersionString
    printf 'Build: '; plist_value "$app" CFBundleVersion
    /usr/bin/codesign -dv --verbose=4 "$app" 2>&1 |
        /usr/bin/awk '/^(Identifier|Format|CodeDirectory|Signature|Authority|TeamIdentifier|Timestamp|Runtime Version)=/'
}
collect() {
    local app identifier connection verify_status enabled_status process_status pid sandbox_value
    printf '%s\n' 'Ztype connection diagnostic v2' 'No chat databases, app logs, key events, clipboard, user dictionaries or credentials are read.'
    printf 'Time: '; /bin/date -u '+%Y-%m-%dT%H:%M:%SZ'
    /usr/bin/sw_vers
    printf 'Architecture: '; /usr/bin/uname -m
    printf '\n%s\n' '--- Installed QuietType bundles ---'
    local found=0
    for app in "$HOME/Library/Input Methods/Ztype.app" "$HOME/Library/Input Methods/QuietType.app" '/Library/Input Methods/Ztype.app' '/Library/Input Methods/QuietType.app'; do
        [[ -d "$app" ]] || continue
        found=$((found + 1))
        describe_app "$app"
        identifier="$(plist_value "$app" CFBundleIdentifier)"
        connection="$(plist_value "$app" InputMethodConnectionName)"
        printf 'Connection: %s\n' "$connection"
        if [[ "$connection" == "${identifier}_Connection" ]]; then
            printf '%s\n' 'Connection convention: match'
        else
            printf '%s\n' 'Connection convention: mismatch or unavailable'
        fi
        printf 'Controller: '; plist_value "$app" InputMethodServerControllerClass
        if [[ -f "$app/Contents/MacOS/QuietType" ]]; then
            /usr/bin/shasum -a 256 "$app/Contents/MacOS/QuietType" | redact_home
        fi
        /usr/bin/codesign --verify --deep --strict "$app" > "$report_dir/signature-check.txt" 2>&1
        verify_status=$?
        printf 'Signature integrity exit: %s (zero is integrity only, not Gatekeeper trust)\n' "$verify_status"
        redact_home < "$report_dir/signature-check.txt"
        printf '%s\n' 'Extended-attribute names only:'
        /usr/bin/xattr "$app" 2>/dev/null
        printf '\n'
    done
    printf 'Installed bundle count at standard locations: %s\n' "$found"
    printf '\n%s\n' '--- Persisted input-source registration (not the current live source) ---'
    /usr/bin/defaults read com.apple.HIToolbox AppleEnabledInputSources > "$report_dir/enabled-sources.tmp" 2>/dev/null
    enabled_status=$?
    if [[ "$enabled_status" -ne 0 ]]; then
        printf '%s\n' 'Enabled sources: unavailable'
    elif /usr/bin/grep -Fq 'org.quiettype.inputmethod.QuietType' "$report_dir/enabled-sources.tmp"; then
        printf '%s\n' 'QuietType in persisted enabled sources: yes'
    else
        printf '%s\n' 'QuietType in persisted enabled sources: no'
    fi
    /bin/rm -f "$report_dir/enabled-sources.tmp" # Own temporary metadata only.
    printf '\n%s\n' '--- QuietType process for current user ---'
    /usr/bin/pgrep -u "$(/usr/bin/id -u)" -x QuietType > "$report_dir/pids.tmp" 2> "$report_dir/process-error.tmp"
    process_status=$?
    if [[ -s "$report_dir/process-error.tmp" || "$process_status" -gt 1 ]]; then
        printf '%s\n' 'Process visibility: unavailable (not evidence that QuietType stopped)'
    elif [[ "$process_status" -eq 1 ]]; then
        printf '%s\n' 'No matching current-user QuietType process at snapshot time'
    else
        while IFS= read -r pid; do
            [[ "$pid" =~ ^[0-9]+$ ]] || continue
            /bin/ps -p "$pid" -o pid=,comm= 2>/dev/null | redact_home
        done < "$report_dir/pids.tmp"
    fi
    /bin/rm -f "$report_dir/pids.tmp" "$report_dir/process-error.tmp"
    printf '\n%s\n' '--- WeChat metadata ---'
    local wechat_found=0
    local candidates=()
    if [[ -n "$wechat_path" ]]; then candidates+=("$wechat_path"); fi
    candidates+=(/Applications/WeChat.app /Applications/Weixin.app /Applications/微信.app
        "$HOME/Applications/WeChat.app" "$HOME/Applications/Weixin.app" "$HOME/Applications/微信.app")
    for app in "${candidates[@]}"; do
        [[ -d "$app" ]] || continue
        wechat_found=$((wechat_found + 1))
        describe_app "$app"
        if /usr/bin/codesign -d --entitlements :- "$app" > "$report_dir/wechat-entitlements.tmp" 2>/dev/null; then
            sandbox_value="$(/usr/libexec/PlistBuddy -c 'Print :com.apple.security.app-sandbox' "$report_dir/wechat-entitlements.tmp" 2>/dev/null)" || sandbox_value='not present or unreadable'
            printf 'App sandbox entitlement: %s (presence alone does not prove rejection)\n' "$sandbox_value"
        else
            printf '%s\n' 'App sandbox entitlement: unavailable'
        fi
        /bin/rm -f "$report_dir/wechat-entitlements.tmp"
    done
    [[ "$wechat_found" -gt 0 ]] || printf '%s\n' 'WeChat not found in standard paths; rerun with --wechat /actual/path.app if needed.'
    printf '\n%s\n' '--- Filtered system connection/policy records, last 5 minutes ---'
    if [[ "$skip_logs" -eq 1 ]]; then
        printf '%s\n' 'Skipped by --skip-logs'
    else
        # Do not read WeChat/QuietType application logs. Query only system
        # services, only QuietType references, and only connection/policy terms.
        local predicate='(process == "sandboxd" OR process == "kernel" OR process == "syspolicyd" OR process == "amfid" OR process == "TextInputMenuAgent" OR process == "imklaunchagent") AND (eventMessage CONTAINS[c] "Ztype" OR eventMessage CONTAINS[c] "QuietType" OR eventMessage CONTAINS[c] "org.quiettype.inputmethod") AND (eventMessage CONTAINS[c] "deny" OR eventMessage CONTAINS[c] "denied" OR eventMessage CONTAINS[c] "fail" OR eventMessage CONTAINS[c] "reject" OR eventMessage CONTAINS[c] "block" OR eventMessage CONTAINS[c] "connection" OR eventMessage CONTAINS[c] "mach" OR eventMessage CONTAINS[c] "signature")'
        /usr/bin/log show --last 5m --style compact --info --predicate "$predicate" \
            > "$report_dir/filtered-log.tmp" 2> "$report_dir/log-error.tmp"
        local log_status=$?
        printf 'System log read exit: %s\n' "$log_status"
        if [[ "$log_status" -eq 0 ]]; then
            # Bound the shared excerpt. macOS private log fields stay redacted.
            /usr/bin/tail -n 80 "$report_dir/filtered-log.tmp" | redact_home
        else
            printf '%s\n' 'Filtered system logs unavailable; no extra permission was requested.'
        fi
        /bin/rm -f "$report_dir/filtered-log.tmp" "$report_dir/log-error.tmp"
    fi
    printf '\n%s\n' 'No matching log entry does not prove that sandbox/Gatekeeper allowed or rejected the connection.'
    printf '%s\n' 'No app was launched, stopped, re-signed or registered. No permissions or system security settings were changed.'
}
collect > "$report" 2>&1
/bin/rm -f "$report_dir/signature-check.txt"
printf '\n报告已生成：%s\n' "$report"
printf '%s\n' '请先查看内容，只把 Ztype-diagnostics.txt 发给维护者。脚本没有自动上传。'
