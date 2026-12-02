#!/bin/bash
# #83 词库缺词排查和补词：
#   1. 词表表头：只有「词<Tab>权重」两列的表必须写明 columns: text / weight（#58 口语短句表漏写，权重被当成编码，
#      整张表一条也打不出来）；tools/segmentation-eval/lexicon_gaps.py 的缺词判定（验完 ↔ 演完 算缺词，它 ↔ 他 不算）。
#   2. 真引擎：口语短句真的加载、正写和用户坏例的首选不动、最近选择 / #57 / 置顶照旧优先。
#   3. 每键耗时：和「改前」（口语表照旧打不出来）的 share 比，每键额外耗时 p95 ≤ 3ms；报启动耗时和编译后词典大小。
# 临时目录用完就删。
set -euo pipefail
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
test_root="$(mktemp -d "${TMPDIR:-/tmp}/quiettype-lexicon-supplement.XXXXXX")"
trap 'rm -rf "$test_root"' EXIT

python3 -I - "$project_dir" <<'PY'
import glob, os, re, sys
root = sys.argv[1]
bad = []
for path in sorted(glob.glob(os.path.join(root, "engine/share/*.dict.yaml")) + glob.glob(os.path.join(root, "engine/share/cn_dicts/*.dict.yaml"))):
    text = open(path, encoding="utf-8").read()
    head, _, body = text.partition("\n...\n")
    match = re.search(r"^columns:\n((?:[ \t]+-[^\n]*\n)+)", head, re.M)
    columns = [c.strip()[1:].strip() for c in match.group(1).splitlines()] if match else ["text", "code", "weight"]
    if "code" not in columns:
        continue
    index = columns.index("code")
    rows = [line.split("\t") for line in body.splitlines() if line and not line.startswith("#")]
    numeric = sum(1 for r in rows if len(r) > index and re.fullmatch(r"\d+", r[index].strip()))
    if numeric:
        bad.append(f"{os.path.relpath(path, root)}: {numeric} rows have a number where columns say code")
assert not bad, "dictionary columns: " + "; ".join(bad)
sys.path.insert(0, os.path.join(root, "tools/segmentation-eval"))
import lexicon_gaps as L
words = {"演完", "完了", "他家", "我们", "提案", "和田"}
assert L.analyse("我验完了", "我演完了", words) == ["验完"], L.analyse("我验完了", "我演完了", words)
assert L.analyse("它家", "他家", words) == ["它家"]           # 首选用了词库词「他家」，标准「它家」不成词：算缺词（组合）
assert L.analyse("它说", "他说", words) == []                 # 单字换单字：排序问题，不算缺词
assert L.analyse("我们", "我们", words) == []
print("PASS: dictionary columns declared; lexicon_gaps classification")
PY

for name in share before; do
    mkdir -p "$test_root/$name"
    cp -cR "$project_dir/engine/share" "$test_root/$name/share" 2>/dev/null || cp -R "$project_dir/engine/share" "$test_root/$name/share"
    rm -rf "$test_root/$name/share/build"
    ln -s "$project_dir/engine/sentence_cases.json" "$test_root/$name/sentence_cases.json"
    ln -s "$project_dir/engine/sentence_holdout_cases.json" "$test_root/$name/sentence_holdout_cases.json"
done
# 「改前」= 口语短句表去掉 columns（0.17 及以前的样子：表在、一条也打不出来）。
python3 -I - "$test_root/before/share/quiet_colloquial.dict.yaml" <<'PY'
import sys
path = sys.argv[1]
text = open(path, encoding="utf-8").read()
fixed = text.replace("columns:\n  - text\n  - weight\n", "", 1)
assert fixed != text, "quiet_colloquial.dict.yaml should declare columns"
open(path, "w", encoding="utf-8").write(fixed)
PY
xcrun clang -fobjc-arc -fmodules -fmodules-cache-path="$test_root/module-cache" \
  -Wall -Wextra -Wno-unused-parameter -mmacosx-version-min=13.0 \
  -I"$project_dir/engine/include" \
  "$project_dir/tests/lexicon_supplement_test.m" "$project_dir/src/QTRimeEngine.m" \
  "$project_dir/src/QTSelectionMemory.m" "$project_dir/src/QTGlossary.m" "$project_dir/src/QTUserDictionary.m" \
  -L"$project_dir/engine/lib" -lrime -Wl,-needed-lrime-lua -Wl,-needed-lrime-octagram -Wl,-rpath,"$project_dir/engine/lib" \
  -framework Cocoa -o "$test_root/lexicon-supplement"
"$test_root/lexicon-supplement" "$test_root/before/share" "$test_root/quiettype-lexicon-supplement.before" before "$test_root/before.tsv"
"$test_root/lexicon-supplement" "$test_root/share/share" "$test_root/quiettype-lexicon-supplement.check" check "$test_root/after.tsv"
python3 -I - "$test_root" <<'PY'
import json, os, sys
root = sys.argv[1]
def load(name):
    return {(a, int(b)): float(c) for a, b, c in (line.rstrip("\n").split("\t") for line in open(os.path.join(root, name)))}
before, after = load("before.tsv"), load("after.tsv")
assert before.keys() == after.keys()
extra = sorted(after[k] - before[k] for k in after)
pick = lambda xs, p: xs[min(len(xs) - 1, int(p * (len(xs) - 1) + 0.5))]
size = lambda d: os.path.getsize(os.path.join(root, d, "build/quiet_lexicon.table.bin")) if os.path.exists(os.path.join(root, d, "build/quiet_lexicon.table.bin")) else -1
report = {"keys": len(extra), "extra_p50_ms": round(pick(extra, 0.5), 3), "extra_p95_ms": round(pick(extra, 0.95), 3),
          "after_p95_ms": round(pick(sorted(after.values()), 0.95), 3), "before_p95_ms": round(pick(sorted(before.values()), 0.95), 3),
          "table_bin_bytes_after": size("quiettype-lexicon-supplement.check"), "table_bin_bytes_before": size("quiettype-lexicon-supplement.before")}
print(json.dumps({"latency": report}))
assert report["extra_p95_ms"] <= 3.0, f"#83 per-key extra time p95 {report['extra_p95_ms']}ms <= 3ms"
print("lexicon supplement test passed")
PY
