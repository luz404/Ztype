#!/bin/bash
set -euo pipefail
package_dir="$(cd "$(dirname "$0")" && pwd)"
source_app="$package_dir/Ztype.app"
if [[ ! -d "$source_app" && -d "$package_dir/../build/Ztype.app" ]]; then
    source_app="$package_dir/../build/Ztype.app"
fi
if [[ ! -d "$source_app" ]]; then
    printf '%s\n' '未找到 Ztype.app。请完整解压下载包，或先运行 scripts/build.sh。' >&2
    exit 1
fi
install_root="$HOME/Library/Input Methods"
install_target="$install_root/Ztype.app"
lock_dir="$install_root/.QuietType-upgrade.lock"
lock_owned=0
finish() {
    local status=$?
    trap - EXIT
    if [[ "$lock_owned" -eq 1 ]]; then /bin/rmdir "$lock_dir"; fi
    exit "$status"
}
trap finish EXIT
refuse_existing() {
    if [[ -e "$install_target" || -L "$install_target" || -e "$install_root/QuietType.app" || -L "$install_root/QuietType.app" || -e '/Library/Input Methods/Ztype.app' || -L '/Library/Input Methods/Ztype.app' || -e '/Library/Input Methods/QuietType.app' || -L '/Library/Input Methods/QuietType.app' ]]; then
        printf '%s\n' '已有 Ztype 或旧版 QuietType，未覆盖。请使用 Upgrade.command 升级，保留学习数据和旧版备份。' >&2
        exit 1
    fi
}
[[ ! -L "$install_root" ]] || { printf '%s\n' '输入法目录是符号链接，已停止安装。' >&2; exit 1; }
refuse_existing
/usr/bin/codesign --verify --deep --strict "$source_app"
/bin/mkdir -p "$install_root"
/bin/mkdir "$lock_dir" 2>/dev/null || { printf '%s\n' '另一次安装或升级正在进行，未写入应用。' >&2; exit 1; }
lock_owned=1
refuse_existing
/usr/bin/ditto "$source_app" "$install_target"
printf '%s\n' '已复制到当前用户的 Library/Input Methods。' '请在 系统设置 → 键盘 → 文本输入 → 编辑 中添加 Ztype。' '若没有出现，请注销并重新登录。脚本不会替你启用或切换输入法。'
