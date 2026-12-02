#!/bin/bash
# #86 本机补充词表（translator/packs: quiet_local）：
#   同一个临时 profile 依次跑三遍真引擎：没有表 → 放进一张小测试表 → 删掉表。
#   有表时测试词能打出来、能进整句，低权重词不挤掉老首选；没有表 / 删掉以后打不出来、编好的 pack 也清掉；
#   老首选、最近选择 / #57 / 置顶照旧；每键额外耗时（有表对没表）p95 ≤ 3ms。
# 测试表是手写的两个词，不含任何微信输入法的数据。临时目录用完就删。
set -euo pipefail
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
test_root="$(mktemp -d "${TMPDIR:-/tmp}/quiettype-local-supplement.XXXXXX")"
trap 'rm -rf "$test_root"' EXIT

grep -q "^    - quiet_local$" "$project_dir/engine/share/quiet_pinyin.schema.yaml" || { echo "FAIL: quiet_pinyin translator/packs has no quiet_local" >&2; exit 1; }
mkdir -p "$test_root/engine"
cp -cR "$project_dir/engine/share" "$test_root/engine/share" 2>/dev/null || cp -R "$project_dir/engine/share" "$test_root/engine/share"
rm -rf "$test_root/engine/share/build"
ln -s "$project_dir/engine/sentence_cases.json" "$test_root/engine/sentence_cases.json"
ln -s "$project_dir/engine/sentence_holdout_cases.json" "$test_root/engine/sentence_holdout_cases.json"
profile="$test_root/quiettype-local-supplement.profile"
mkdir -p "$profile"

xcrun clang -fobjc-arc -fmodules -fmodules-cache-path="$test_root/module-cache" \
  -Wall -Wextra -Wno-unused-parameter -mmacosx-version-min=13.0 \
  -I"$project_dir/engine/include" \
  "$project_dir/tests/local_supplement_test.m" "$project_dir/src/QTRimeEngine.m" \
  "$project_dir/src/QTSelectionMemory.m" "$project_dir/src/QTGlossary.m" "$project_dir/src/QTUserDictionary.m" \
  -L"$project_dir/engine/lib" -lrime -Wl,-needed-lrime-lua -Wl,-needed-lrime-octagram -Wl,-rpath,"$project_dir/engine/lib" \
  -framework Cocoa -o "$test_root/local-supplement"

share="$test_root/engine/share"
"$test_root/local-supplement" "$share" "$profile" absent "$test_root/absent.tsv"
cat > "$profile/quiet_local.dict.yaml" <<'YAML'
# #86 regression-test table (hand-written, two words).
---
name: quiet_local
version: "1"
sort: by_weight
...
鲸码	jing ma	100000000
拟号	ni hao	10
YAML
"$test_root/local-supplement" "$share" "$profile" present "$test_root/present.tsv"
rm "$profile/quiet_local.dict.yaml"
"$test_root/local-supplement" "$share" "$profile" removed "$test_root/removed.tsv"

python3 -I - "$test_root" <<'PY'
import json, os, sys
root = sys.argv[1]
def load(name):
    return {(a, int(b)): float(c) for a, b, c in (line.rstrip("\n").split("\t") for line in open(os.path.join(root, name)))}
absent, present = load("absent.tsv"), load("present.tsv")
assert absent.keys() == present.keys()
extra = sorted(present[k] - absent[k] for k in present)
pick = lambda xs, p: xs[min(len(xs) - 1, int(p * (len(xs) - 1) + 0.5))]
report = {"keys": len(extra), "extra_p50_ms": round(pick(extra, 0.5), 3), "extra_p95_ms": round(pick(extra, 0.95), 3),
          "present_p95_ms": round(pick(sorted(present.values()), 0.95), 3), "absent_p95_ms": round(pick(sorted(absent.values()), 0.95), 3)}
print(json.dumps({"latency": report}))
assert report["extra_p95_ms"] <= 3.0, f"#86 per-key extra time p95 {report['extra_p95_ms']}ms <= 3ms"
print("local supplement test passed")
PY
