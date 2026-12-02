#!/bin/bash
# #71 坏例调试：候选来源标记（调试关时不标、不改排序，每键额外耗时 ≈ 0：p95 在 A/A 噪声底 + 0.1ms 内）+ 坏例调试工具
# tools/debug/trace.py（每个过滤器之后的快照、谁动了谁）。
# 可选第一个参数：耗时用的输入文件（每行拼音，或带 input 字段的 jsonl）。
set -euo pipefail
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
test_root="$(mktemp -d "${TMPDIR:-/tmp}/quiettype-debug-trace.XXXXXX")"
trap 'rm -rf "$test_root"' EXIT
export CLANG_MODULE_CACHE_PATH="$test_root/module-cache"
# share 副本（APFS 克隆）多一个方案 quiet_pinyin_nodebug：去掉 lua_filter@*quiet_debug，做耗时对照。
share="$test_root/share/share"
mkdir -p "$test_root/share"
cp -cR "$project_dir/engine/share" "$share"
rm -rf "$share/build"
python3 - "$share" <<'PY'
import sys, os
share = sys.argv[1]
text = open(os.path.join(share, "quiet_pinyin.schema.yaml"), encoding="utf-8").read()
line = "    - lua_filter@*quiet_debug\n"
assert text.count(line) == 1, "quiet_debug filter missing from quiet_pinyin"
text = text.replace(line, "", 1).replace("schema_id: quiet_pinyin\n", "schema_id: quiet_pinyin_nodebug\n", 1)
assert "schema_id: quiet_pinyin_nodebug" in text
open(os.path.join(share, "quiet_pinyin_nodebug.schema.yaml"), "w", encoding="utf-8").write(text)
path = os.path.join(share, "default.yaml")
default = open(path, encoding="utf-8").read()
anchor = "  - schema: quiet_pinyin\n"
assert anchor in default
open(path, "w", encoding="utf-8").write(default.replace(anchor, anchor + "  - schema: quiet_pinyin_nodebug\n", 1))
PY
ln -s "$project_dir/engine/sentence_cases.json" "$test_root/share/sentence_cases.json"
ln -s "$project_dir/engine/sentence_holdout_cases.json" "$test_root/share/sentence_holdout_cases.json"
xcrun clang -fobjc-arc -fmodules -fmodules-cache-path="$CLANG_MODULE_CACHE_PATH" \
  -Wall -Wextra -Wno-unused-parameter -mmacosx-version-min=13.0 \
  -I"$project_dir/engine/include" \
  "$project_dir/tests/debug_source_test.m" "$project_dir/src/QTRimeEngine.m" \
  "$project_dir/src/QTSelectionMemory.m" "$project_dir/src/QTGlossary.m" "$project_dir/src/QTUserDictionary.m" \
  -L"$project_dir/engine/lib" -lrime -Wl,-needed-lrime-lua -Wl,-needed-lrime-octagram -Wl,-rpath,"$project_dir/engine/lib" \
  -framework Cocoa -o "$test_root/debug-source"
"$test_root/debug-source" "$share" "$test_root/profile" ${1:+"$1"} 2> "$test_root/debug-source.log" || { tail -40 "$test_root/debug-source.log" >&2; exit 1; }
# 坏例调试工具（真引擎、快照过滤器插在临时 share 副本里）。
/usr/bin/python3 "$project_dir/tests/debug_trace_test.py"
