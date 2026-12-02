#!/bin/bash
# #69 合法音节换位纠错：zhegejingdia → 这个惊呆；单个音节、正确的句子不被抢；0.15 的例子不变坏；
# 学过的照旧优先；每键额外耗时 p95 ≤ 3ms（和「不做合法音节纠错」的同一份资源逐键对照，隔离目录真引擎）。
# 可选第一个参数：耗时用的输入文件（每行拼音，或带 input 字段的 jsonl），默认用 engine/sentence_cases*.json。
set -euo pipefail
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
test_root="$(mktemp -d "${TMPDIR:-/tmp}/quiettype-legal-typo.XXXXXX")"
trap 'rm -rf "$test_root"' EXIT  # #90 退出（含失败）时删自己的临时目录
xcrun clang -fobjc-arc -fmodules -fmodules-cache-path="$test_root/module-cache" \
  -Wall -Wextra -Wno-unused-parameter -mmacosx-version-min=13.0 \
  -I"$project_dir/engine/include" \
  "$project_dir/tests/legal_typo_test.m" "$project_dir/src/QTRimeEngine.m" \
  "$project_dir/src/QTSelectionMemory.m" "$project_dir/src/QTGlossary.m" "$project_dir/src/QTUserDictionary.m" \
  -L"$project_dir/engine/lib" -lrime -Wl,-needed-lrime-lua -Wl,-needed-lrime-octagram -Wl,-rpath,"$project_dir/engine/lib" \
  -framework Cocoa -o "$test_root/legal-typo"
# 对照资源：同一份 engine/share，只是生成脚本不放开合法音节纠错（--legal none）。
off_share="$test_root/share-off"
cp -cR "$project_dir/engine/share" "$off_share" 2>/dev/null || cp -R "$project_dir/engine/share" "$off_share"
rm -rf "$off_share/build"
/usr/bin/python3 "$project_dir/scripts/generate_pinyin_corrections.py" --legal none --share "$off_share" >/dev/null
# 耗时输入：两次用同一份（默认 = 测试里的例子 + engine/sentence_cases*.json）。
inputs="${1:-$test_root/inputs.txt}"
if [[ -z "${1:-}" ]]; then
  /usr/bin/python3 - "$project_dir/engine" > "$inputs" <<'PY'
import json, sys
print("\n".join("zhegejingdia jingdia wojingdiale tadouzou woshuole zhegeshuofa guojia qizhon wiexin nihaom zhuajing mie gou shuo".split()))
for name in ("sentence_cases.json", "sentence_holdout_cases.json"):
    try:
        cases = json.load(open(f"{sys.argv[1]}/{name}", encoding="utf-8"))["cases"]
    except FileNotFoundError:
        continue
    print("\n".join(c["input"] for c in cases if isinstance(c.get("input"), str)))
PY
fi
"$test_root/legal-typo" "$off_share" "$test_root/quiettype-legal-typo.off" times "$test_root/off-times.txt" "$inputs"
"$test_root/legal-typo" "$project_dir/engine/share" "$test_root/quiettype-legal-typo.profile" check "$test_root/off-times.txt" "$inputs"
printf 'Legal typo disposable data: %s\n' "$test_root"
