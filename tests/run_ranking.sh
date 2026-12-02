#!/bin/bash
# #64 #66 #67 #68 排序：真引擎回归（首屏配额、末音节补全、首选覆盖整串、按切分记选择）、
# 每键额外耗时 p95 ≤ 3ms，以及 #66 真控制器跨进程持久化。
# 可选第一个参数：耗时用的输入文件（每行拼音，或带 input 字段的 jsonl），默认用 engine/sentence_cases*.json。
set -euo pipefail
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
test_root="$(mktemp -d "${TMPDIR:-/tmp}/quiettype-ranking.XXXXXX")"
trap 'rm -rf "$test_root"' EXIT  # #90 退出（含失败）时删自己的临时目录
export CLANG_MODULE_CACHE_PATH="$test_root/module-cache"
# 测试用的 share 副本（APFS 克隆）：只多挂 tests/quiet_test_partial.lua（#68 的上游排错模拟）。
share="$test_root/share/share"
mkdir -p "$test_root/share"
cp -cR "$project_dir/engine/share" "$share"
rm -rf "$share/build"
cp "$project_dir/tests/quiet_test_partial.lua" "$share/lua/quiet_test_partial.lua"
python3 - "$share/quiet_pinyin.schema.yaml" <<'PY'
import sys
path = sys.argv[1]
text = open(path, encoding="utf-8").read()
anchor = "    - lua_filter@*quiet_screen\n"
assert anchor in text, "quiet_screen filter missing"
text = text.replace(anchor, "    - lua_filter@*quiet_test_partial\n" + anchor, 1)
open(path, "w", encoding="utf-8").write(text)
PY
ln -s "$project_dir/engine/sentence_cases.json" "$test_root/share/sentence_cases.json"
ln -s "$project_dir/engine/sentence_holdout_cases.json" "$test_root/share/sentence_holdout_cases.json"
xcrun clang -fobjc-arc -fmodules -fmodules-cache-path="$CLANG_MODULE_CACHE_PATH" \
  -Wall -Wextra -Wno-unused-parameter -mmacosx-version-min=13.0 \
  -I"$project_dir/engine/include" \
  "$project_dir/tests/ranking_test.m" "$project_dir/src/QTRimeEngine.m" \
  "$project_dir/src/QTSelectionMemory.m" "$project_dir/src/QTGlossary.m" "$project_dir/src/QTUserDictionary.m" \
  -L"$project_dir/engine/lib" -lrime -Wl,-needed-lrime-lua -Wl,-needed-lrime-octagram -Wl,-rpath,"$project_dir/engine/lib" \
  -framework Cocoa -o "$test_root/ranking"
"$test_root/ranking" "$share" "$test_root/quiettype-ranking.profile" ${1:+"$1"}
# #66 跨进程：train 和 verify 是两个进程，用同一个用户目录（正式 engine/share）。
xcrun clang -fobjc-arc -fmodules -fmodules-cache-path="$CLANG_MODULE_CACHE_PATH" \
  -Wall -Wextra -Wno-unused-parameter -Wno-unused-function -mmacosx-version-min=13.0 \
  -I"$project_dir/engine/include" \
  "$project_dir/tests/ranking_memory_test.m" "$project_dir/src/QTRimeEngine.m" "$project_dir/src/QTUserDictionary.m" \
  "$project_dir/src/QTSelectionMemory.m" "$project_dir/src/QTGlossary.m" "$project_dir/src/QTFragmentLearning.m" "$project_dir/src/QTPasteLearning.m" "$project_dir/src/QTPinyinReading.m" \
  "$project_dir/src/QTPreferences.m" "$project_dir/src/QTLocalTools.m" "$project_dir/src/QTPinyinCorrection.m" "$project_dir/src/QTClipboardHistory.m" \
  "$project_dir/src/QTTextClientBridge.m" "$project_dir/src/QTEditingHelpers.m" "$project_dir/src/QTChineseConverter.mm" -lc++ \
  -L"$project_dir/engine/lib" -lrime -Wl,-needed-lrime-lua -Wl,-needed-lrime-octagram -Wl,-rpath,"$project_dir/engine/lib" \
  -framework Cocoa -framework InputMethodKit -framework Carbon -framework Security -o "$test_root/ranking-memory"
"$test_root/ranking-memory" "$project_dir/engine/share" "$test_root/quiettype-ranking.memory" train
"$test_root/ranking-memory" "$project_dir/engine/share" "$test_root/quiettype-ranking.memory" verify
printf 'Ranking disposable data: %s\n' "$test_root"
