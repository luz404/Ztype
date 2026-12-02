#!/bin/bash
# #65 上屏后联想：Lua 契约 + 真控制器交互回归 + 每次上屏额外耗时 p95 ≤ 3ms（隔离目录真引擎）。
set -euo pipefail
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
test_root="$(mktemp -d "${TMPDIR:-/tmp}/quiettype-association.XXXXXX")"
trap 'rm -rf "$test_root"' EXIT  # #90 退出（含失败）时删自己的临时目录
export CLANG_MODULE_CACHE_PATH="$test_root/module-cache"
/usr/bin/python3 "$project_dir/tests/association_lua_test.py"
/usr/bin/python3 "$project_dir/scripts/prepare_association_table.py" --check
xcrun clang -fobjc-arc -fmodules -fmodules-cache-path="$CLANG_MODULE_CACHE_PATH" \
    -Wall -Wextra -Wno-unused-parameter -mmacosx-version-min=13.0 \
    -I"$project_dir/engine/include" \
    "$project_dir/tests/association_test.m" "$project_dir/src/QTRimeEngine.m" "$project_dir/src/QTUserDictionary.m" \
    "$project_dir/src/QTSelectionMemory.m" "$project_dir/src/QTGlossary.m" "$project_dir/src/QTFragmentLearning.m" "$project_dir/src/QTPasteLearning.m" "$project_dir/src/QTPinyinReading.m" "$project_dir/src/QTPreferences.m" "$project_dir/src/QTLocalTools.m" "$project_dir/src/QTPinyinCorrection.m" "$project_dir/src/QTClipboardHistory.m" "$project_dir/src/QTTextClientBridge.m" "$project_dir/src/QTEditingHelpers.m" "$project_dir/src/QTChineseConverter.mm" -lc++ \
    -L"$project_dir/engine/lib" -lrime -Wl,-needed-lrime-lua -Wl,-needed-lrime-octagram -Wl,-rpath,"$project_dir/engine/lib" \
    -framework Cocoa -framework InputMethodKit -framework Carbon -framework Security \
    -o "$test_root/association-test"
"$test_root/association-test" "$project_dir/engine/share" "$test_root/association-profile"
printf 'Association disposable data: %s\n' "$test_root"
# 每次上屏额外耗时（同一会话开 / 关对照）：仓库自带的整句用例，p95 ≤ 3ms，不合格退出码 1。
/usr/bin/python3 - "$project_dir" > "$test_root/latency-inputs.txt" <<'PY'
import json, sys, os
engine = os.path.join(sys.argv[1], "engine")
for name in ("sentence_cases.json", "sentence_holdout_cases.json"):
    for case in json.load(open(os.path.join(engine, name), encoding="utf-8"))["cases"]:
        if isinstance(case.get("input"), str): print(case["input"])
PY
/usr/bin/python3 "$project_dir/tools/association-eval/assoc_eval.py" latency --inputs "$test_root/latency-inputs.txt"
