#!/usr/bin/env python3
"""#81 前缀基线：逐字母前缀（算法同 tools/segmentation-eval/prefix_eval.py，92,917 个）在真引擎（神经开）上的首选，
按整句音节数分桶；同时存每个前缀的前 8 个候选，给原型的「合并候选池」用。
用法：prefix_baseline.py [--neural on] [--out 明细.jsonl]
"""
import argparse, json, os, shutil, sys, tempfile
HERE = os.path.dirname(os.path.abspath(__file__))
PROJECT = os.path.abspath(os.path.join(HERE, "..", ".."))
sys.path.insert(0, os.path.join(PROJECT, "tools", "neural-eval")); sys.path.insert(0, os.path.join(PROJECT, "tools", "segmentation-eval"))
sys.path.insert(0, HERE)
import prefix_eval  # noqa: E402
import baseline  # noqa: E402


def cases(rows, share):
    readings, syllables = prefix_eval.load_readings(share)
    out = []
    for row in rows:
        inp, gold = row["input"], row["gold"]
        starts = prefix_eval.align(inp, gold, readings, syllables)
        if starts is None: continue
        for k in range(1, len(inp) + 1):
            touched = sum(1 for s in starts if s < k)
            out.append(dict(id=row["id"], input=inp[:k], gold=gold[:touched], context=row.get("context") or "",
                            syllables=row.get("syllables") or len(gold), last=k == len(inp)))
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--testset", default=baseline.DEFAULT_TESTSET)
    ap.add_argument("--share", default=PROJECT + "/engine/share")
    ap.add_argument("--neural", default="on")
    ap.add_argument("--out", default=None)
    a = ap.parse_args()
    rows = cases(baseline.load_rows(a.testset, os.path.join(HERE, "user_cases.jsonl")), a.share)
    tmp = tempfile.mkdtemp(prefix="neural-prefix-decoder-")
    try:
        exe, lib = baseline.build(tmp)
        res = baseline.dump(exe, lib, a.share, os.path.join(tmp, "profile"), a.neural, rows, maxc=8)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    table = {}
    for r, (c, _) in zip(rows, res):
        for key in (baseline.bucket(r["syllables"]), "全部"):
            t = table.setdefault(key, [0, 0]); t[0] += 1; t[1] += bool(c) and c[0] == r["gold"]
    print("| 整句音节数 | 前缀数 | 前缀首选对 |\n|---|---|---|")
    for key in [baseline.bucket(lo) for lo, _ in baseline.BUCKETS] + ["全部"]:
        if key in table: print(f"| {key} | {table[key][0]} | {100 * table[key][1] / table[key][0]:.2f}% |")
    ms = sorted(m for _, m in res)
    print(f"整串出候选耗时 p50 {ms[len(ms) // 2]:.2f}ms p95 {ms[int(len(ms) * .95)]:.2f}ms")
    if a.out:
        with open(a.out, "w", encoding="utf-8") as f:
            for r, (c, ms_) in zip(rows, res):
                f.write(json.dumps(dict(r, cands=c), ensure_ascii=False) + "\n")


if __name__ == "__main__":
    main()
