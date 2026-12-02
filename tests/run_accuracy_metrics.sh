#!/bin/bash
# #70 本机准确度指标（宿主计数、统计文件、QTAccuracyMetricsView）+ #71 隐藏调试显示开关：真控制器 + 真引擎；
# 统计开时每键额外耗时 p95 ≤ 3ms。用完删临时目录。
set -euo pipefail
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
test_root="$(mktemp -d "${TMPDIR:-/tmp}/quiettype-accuracy.XXXXXX")"
trap 'rm -rf "$test_root"' EXIT
export CLANG_MODULE_CACHE_PATH="$test_root/module-cache"
xcrun clang -fobjc-arc -fmodules -fmodules-cache-path="$CLANG_MODULE_CACHE_PATH" \
    -Wall -Wextra -Wno-unused-parameter -mmacosx-version-min=13.0 \
    -I"$project_dir/engine/include" \
    "$project_dir/tests/accuracy_metrics_test.m" "$project_dir/src/QTAccuracyMetricsView.m" "$project_dir/src/QTRimeEngine.m" "$project_dir/src/QTUserDictionary.m" \
    "$project_dir/src/QTSelectionMemory.m" "$project_dir/src/QTGlossary.m" "$project_dir/src/QTFragmentLearning.m" "$project_dir/src/QTPasteLearning.m" "$project_dir/src/QTPinyinReading.m" "$project_dir/src/QTPreferences.m" "$project_dir/src/QTLocalTools.m" "$project_dir/src/QTPinyinCorrection.m" "$project_dir/src/QTClipboardHistory.m" "$project_dir/src/QTTextClientBridge.m" "$project_dir/src/QTEditingHelpers.m" "$project_dir/src/QTChineseConverter.mm" -lc++ \
    -L"$project_dir/engine/lib" -lrime -Wl,-needed-lrime-lua -Wl,-needed-lrime-octagram -Wl,-rpath,"$project_dir/engine/lib" \
    -framework Cocoa -framework InputMethodKit -framework Carbon -framework Security \
    -o "$test_root/accuracy-metrics-test"
"$test_root/accuracy-metrics-test" "$project_dir/engine/share" "$test_root/profile" 2> "$test_root/log" || { grep -v '^[IW][0-9]' "$test_root/log" | tail -20 >&2; exit 1; }
# 每键耗时：仓库自带的整句用例。
/usr/bin/python3 - "$project_dir" > "$test_root/latency-inputs.txt" <<'PY'
import json, sys, os
engine = os.path.join(sys.argv[1], "engine")
for name in ("sentence_cases.json", "sentence_holdout_cases.json"):
    for case in json.load(open(os.path.join(engine, name), encoding="utf-8"))["cases"]:
        if isinstance(case.get("input"), str) and case["input"].isalpha(): print(case["input"])
PY
"$test_root/accuracy-metrics-test" "$project_dir/engine/share" "$test_root/latency-profile" "$test_root/latency-inputs.txt" 2> "$test_root/log" || { grep -v '^[IW][0-9]' "$test_root/log" | tail -20 >&2; exit 1; }
