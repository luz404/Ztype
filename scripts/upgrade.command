#!/bin/bash
# Upgrade only the application bundle. Rime dictionaries and user data are untouched.
set -euo pipefail

expected_bundle_id='org.quiettype.inputmethod.QuietType'
package_dir="$(cd "$(dirname "$0")" && pwd -P)"
source_app="$package_dir/Ztype.app"
install_root="$HOME/Library/Input Methods"
install_target="$install_root/Ztype.app"
legacy_target="$install_root/QuietType.app"
old_target="$install_target"
backup_root="$HOME/Library/Application Support/QuietType/App Backups"
lock_dir="$install_root/.QuietType-upgrade.lock"
stage_root=''
stage_app=''
staged_identity=''
backup_app=''
process_error_file=''
lock_owned=0
committed=0

die() {
    printf '升级未完成：%s\n' "$*" >&2
    exit 1
}

bundle_value() {
    /usr/libexec/PlistBuddy -c "Print :$2" "$1/Contents/Info.plist" 2>/dev/null
}

file_identity() {
    /usr/bin/stat -f '%d:%i' "$1"
}

validate_bundle() {
    local app="$1" label="$2" bundle_id executable version build
    [[ -d "$app" && ! -L "$app" ]] || die "$label 不是普通应用目录：$app"
    [[ -f "$app/Contents/Info.plist" && ! -L "$app/Contents/Info.plist" ]] || die "$label 缺少有效 Info.plist。"
    bundle_id="$(bundle_value "$app" CFBundleIdentifier)" || die "无法读取 $label 的 BundleIdentifier。"
    [[ "$bundle_id" == "$expected_bundle_id" ]] || die "$label 的 BundleIdentifier 不符合预期，拒绝替换。"
    executable="$(bundle_value "$app" CFBundleExecutable)" || die "无法读取 $label 的可执行文件名。"
    [[ "$executable" == 'QuietType' && -x "$app/Contents/MacOS/QuietType" ]] || die "$label 的可执行文件不符合预期。"
    version="$(bundle_value "$app" CFBundleShortVersionString)" || die "$label 缺少版本号。"
    build="$(bundle_value "$app" CFBundleVersion)" || die "$label 缺少构建号。"
    [[ "$version" =~ ^[0-9][0-9A-Za-z._+-]*$ && "$build" =~ ^[0-9][0-9A-Za-z._+-]*$ ]] || die "$label 的版本号或构建号无效。"
}

assert_stopped() {
    local output status pid self_visible=0
    : > "$process_error_file"
    # pgrep can return 1 both for no matches and when process-table access fails.
    # First require a successful query that contains this upgrade shell itself.
    # -a: macOS pgrep leaves out its own ancestors by default, and this shell is one,
    # so without -a the check can never pass (seen on macOS 27.2.1).
    if output="$(/usr/bin/pgrep -a -P "$PPID" 2> "$process_error_file")"; then
        status=0
    else
        status=$?
    fi
    if [[ "$status" -ne 0 || -s "$process_error_file" ]]; then
        /bin/cat "$process_error_file" >&2
        die '无法可靠读取进程列表；没有覆盖应用。请在普通终端中重试。'
    fi
    while IFS= read -r pid; do
        if [[ "$pid" == "$$" ]]; then self_visible=1; fi
    done <<< "$output"
    [[ "$self_visible" -eq 1 ]] || die '进程可见性校验失败；无法确认旧输入法已退出，没有覆盖应用。'

    : > "$process_error_file"
    if output="$(/usr/bin/pgrep -x QuietType 2> "$process_error_file")"; then
        status=0
    else
        status=$?
    fi
    if [[ -s "$process_error_file" || "$status" -gt 1 ]]; then
        /bin/cat "$process_error_file" >&2
        die '无法确认 Ztype／QuietType 进程是否退出；没有覆盖应用。'
    fi
    [[ "$status" -eq 1 ]] || die 'Ztype／QuietType 仍在运行。请先切换到 ABC 等其他输入法，再在活动监视器中退出该进程后重试。'
}

finish() {
    local status=$? rollback_ok=1 current_identity=''
    trap - EXIT INT TERM HUP
    set +e
    if [[ "$committed" -ne 1 && -n "$staged_identity" ]]; then
        if [[ -e "$install_target" || -L "$install_target" ]]; then
            current_identity="$(file_identity "$install_target" 2>/dev/null)"
            if [[ "$current_identity" == "$staged_identity" ]]; then
                # The failed replacement is our own staged bundle, not user data.
                if [[ ! -e "$stage_app" && ! -L "$stage_app" ]]; then
                    /bin/mv "$install_target" "$stage_app" || rollback_ok=0
                else
                    rollback_ok=0
                fi
            fi
        fi
        if [[ -n "$backup_app" && -d "$backup_app" ]]; then
            if [[ ! -e "$old_target" && ! -L "$old_target" ]]; then
                /bin/mv "$backup_app" "$old_target" || rollback_ok=0
                if [[ "$rollback_ok" -eq 1 ]]; then
                    printf '已恢复原来的应用：%s\n' "$old_target" >&2
                fi
            else
                rollback_ok=0
            fi
        fi
    fi
    if [[ "$rollback_ok" -eq 1 ]]; then
        if [[ -n "$stage_root" && -d "$stage_root" && ! -L "$stage_root" ]]; then
            /bin/rm -rf "$stage_root"
        fi
    else
        status=1
        printf '自动回滚未完成，请保留这些路径并手动恢复旧应用：\n旧版备份：%s\n暂存目录：%s\n' "$backup_app" "$stage_root" >&2
    fi
    if [[ -n "$process_error_file" ]]; then /bin/rm -f "$process_error_file"; fi
    if [[ "$lock_owned" -eq 1 ]]; then /bin/rmdir "$lock_dir"; fi
    exit "$status"
}
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

if [[ ! -d "$source_app" && -d "$package_dir/../build/Ztype.app" ]]; then
    source_app="$package_dir/../build/Ztype.app"
fi
validate_bundle "$source_app" '待安装应用'
source_app="$(cd "$source_app" && pwd -P)"
source_version="$(bundle_value "$source_app" CFBundleShortVersionString)"
/usr/bin/codesign --verify --deep --strict "$source_app" || die '待安装应用的代码签名校验失败。'

[[ ! -L "$install_root" ]] || die 'Input Methods 目录是符号链接，请先检查安装路径。'
for system_app in '/Library/Input Methods/QuietType.app' '/Library/Input Methods/Ztype.app'; do
    [[ ! -e "$system_app" && ! -L "$system_app" ]] || die '系统级输入法目录已有同名应用，请先备份并手动迁移，避免重复注册。'
done
[[ ! -L "$install_target" && ! -L "$legacy_target" ]] || die '现有应用是符号链接，拒绝替换。'
[[ ! -e "$install_target" || ! -e "$legacy_target" ]] || die '同时发现 Ztype.app 和旧版 QuietType.app，请先备份并移走重复应用，避免重复输入源。'
if [[ -e "$legacy_target" ]]; then old_target="$legacy_target"; fi
old_version=''
old_identity=''
if [[ -e "$old_target" ]]; then
    validate_bundle "$old_target" '现有应用'
    [[ "$(cd "$old_target" && pwd -P)" != "$source_app" ]] || die '待安装应用就是当前安装的应用，请使用解压后的新版本。'
    old_version="$(bundle_value "$old_target" CFBundleShortVersionString)"
    old_identity="$(file_identity "$old_target")" || die '无法确认旧应用身份。'
fi

printf '将安装 Ztype %s。只替换应用，不改动词库或用户数据。\n' "$source_version"
printf '%s\n' '请先切换到 ABC 等其他输入法，并确认 Ztype／QuietType 已退出。' '脚本不会退出进程、调用 sudo 或修改系统安全设置。'
[[ -t 0 ]] || die '请在终端中交互运行此脚本，先确认已切换输入法。'
confirmation=''
read -r -p '确认已切换并退出 Ztype／QuietType 后，输入 UPGRADE 继续：' confirmation || die '未收到确认。'
confirmation="$(printf '%s' "$confirmation" | /usr/bin/tr '[:lower:]' '[:upper:]' | /usr/bin/tr -d '[:space:]')"
[[ "$confirmation" == 'UPGRADE' ]] || die '已取消（要输入 UPGRADE，大小写都行）。'

process_error_file="$(/usr/bin/mktemp /tmp/quiettype-upgrade-process.XXXXXX)" || die '无法创建进程检查临时文件。'
assert_stopped
/bin/mkdir -p "$install_root" || die '无法创建输入法目录。'
/bin/mkdir "$lock_dir" 2>/dev/null || die "另一次升级可能正在进行，请检查：$lock_dir"
lock_owned=1
stage_root="$(/usr/bin/mktemp -d "$install_root/.Ztype-stage.XXXXXX")" || die '无法创建暂存目录。'
stage_app="$stage_root/Ztype.app"
/usr/bin/ditto "$source_app" "$stage_app" || die '复制新应用到暂存目录失败。'
validate_bundle "$stage_app" '暂存应用'
[[ "$(bundle_value "$stage_app" CFBundleShortVersionString)" == "$source_version" ]] || die '暂存版本与源应用不一致。'
/usr/bin/codesign --verify --deep --strict "$stage_app" || die '暂存应用的代码签名校验失败。'
staged_identity="$(file_identity "$stage_app")" || die '无法核验暂存应用。'

if [[ -n "$old_version" ]]; then
    # Keep .app backups outside Input Methods to avoid duplicate input sources.
    for backup_component in "$HOME/Library/Application Support" "$HOME/Library/Application Support/QuietType" "$backup_root"; do
        [[ ! -L "$backup_component" ]] || die "备份路径含符号链接：$backup_component"
    done
    /bin/mkdir -p "$backup_root" || die '无法创建旧版备份目录。'
    [[ "$(/usr/bin/stat -f '%d' "$install_root")" == "$(/usr/bin/stat -f '%d' "$backup_root")" ]] || die '备份目录与安装目录不在同一卷，无法安全执行可回滚替换。'
    backup_app="$backup_root/$(basename "$old_target" .app)-$old_version-$(/bin/date '+%Y%m%d-%H%M%S')-$$.app"
    [[ ! -e "$backup_app" && ! -L "$backup_app" ]] || die '备份路径已存在，拒绝覆盖。'
fi

# Recheck immediately before replacement; the user may have selected the IME again.
assert_stopped
for system_app in '/Library/Input Methods/QuietType.app' '/Library/Input Methods/Ztype.app'; do
    [[ ! -e "$system_app" && ! -L "$system_app" ]] || die '系统级目录中新出现同名应用，已停止。'
done
if [[ "$old_target" == "$legacy_target" ]]; then
    [[ ! -e "$install_target" && ! -L "$install_target" ]] || die '新安装位置出现另一份 Ztype，已停止。'
else
    [[ ! -e "$legacy_target" && ! -L "$legacy_target" ]] || die '安装目录中新出现旧版 QuietType，已停止。'
fi
if [[ -n "$old_version" ]]; then
    validate_bundle "$old_target" '现有应用'
    [[ "$(bundle_value "$old_target" CFBundleShortVersionString)" == "$old_version" ]] || die '安装目录中的版本已经变化，请重新运行。'
    [[ "$(file_identity "$old_target")" == "$old_identity" ]] || die '旧应用已被其他操作替换，已停止。'
    /bin/mv "$old_target" "$backup_app" || die '备份原应用失败。'
else
    [[ ! -e "$install_target" && ! -L "$install_target" ]] || die '安装目录中出现了其他应用，请重新检查。'
fi
[[ ! -e "$install_target" && ! -L "$install_target" ]] || die '新安装位置已被其他应用占用，正在恢复旧版。'
/bin/mv "$stage_app" "$install_target" || die '替换应用失败，正在回滚。'
[[ "$(file_identity "$install_target")" == "$staged_identity" ]] || die '替换后的应用核验失败，正在回滚。'
/usr/bin/codesign --verify --deep --strict "$install_target" || die '安装后的签名校验失败，正在回滚。'
committed=1
printf '已安装 Ztype %s。\n' "$source_version"
if [[ -n "$backup_app" ]]; then printf '旧版备份：%s\n' "$backup_app"; fi
printf '%s\n' '现在可以切回 Ztype。如系统仍使用旧版或旧名称，请注销后重新登录。' '需要手动恢复时：先切换到其他输入法并退出进程，将 Ztype.app 移出 Input Methods，再把旧版备份恢复为原来的应用名称。'
