#!/bin/bash
# Isolated installer tests: temporary Library only; never touches the real
# Input Methods folder, LaunchServices or input sources.
set -euo pipefail
project_dir="$(cd "$(dirname "$0")/.." && pwd -P)"
mkdir -p "$project_dir/build"
work="$(mktemp -d "$project_dir/build/installer-test.XXXXXX")"
trap 'rm -rf "$work"' EXIT
/usr/bin/xcrun clang -fobjc-arc -fmodules -fmodules-cache-path="$work/module-cache" \
    -Wall -Wextra -Wno-unused-parameter -mmacosx-version-min=13.0 -arch arm64 \
    "$project_dir/tests/installer_test.m" "$project_dir/installer/QTInstallTransaction.m" \
    "$project_dir/installer/QTInstallerSystem.m" "$project_dir/src/QTSandboxCacheCleaner.m" -framework Cocoa -framework Carbon -framework Security \
    -o "$work/installer_test"
QT_INSTALLER_TEST_DIR="$work" "$work/installer_test"

# Begin-use / registration state machine against a fully faked system (#29):
# fake NSWorkspace, TIS, LaunchServices, process table, kill, lsregister, clock.
/usr/bin/xcrun clang -fobjc-arc -fmodules -fmodules-cache-path="$work/module-cache" \
    -Wall -Wextra -Wno-unused-parameter -mmacosx-version-min=13.0 -arch arm64 \
    "$project_dir/installer/tests/activation_state_test.m" "$project_dir/installer/QTInstallTransaction.m" \
    -framework Cocoa -framework Carbon -framework Security -o "$work/activation_state_test"
"$work/activation_state_test"

# Window layout in every state, preview mode only, off screen (#30). Set
# QT_INSTALLER_SNAPSHOT_DIR to also write screenshots (docs/安装器截图).
/usr/bin/xcrun clang -fobjc-arc -fmodules -fmodules-cache-path="$work/module-cache" \
    -Wall -Wextra -Wno-unused-parameter -mmacosx-version-min=13.0 -arch arm64 \
    "$project_dir/tests/installer_snapshot.m" "$project_dir/installer/QTInstallTransaction.m" \
    "$project_dir/installer/QTInstallerSystem.m" "$project_dir/src/QTSandboxCacheCleaner.m" -framework Cocoa -framework Carbon -framework Security \
    -o "$work/installer_snapshot"
"$work/installer_snapshot" --preview ${QT_INSTALLER_SNAPSHOT_DIR:+"$QT_INSTALLER_SNAPSHOT_DIR"}
