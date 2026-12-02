#!/usr/bin/env python3
"""#59 神经重排的逐字母前缀评测（通用合格线：改坏率 ≤ 1%、净提升为正）。

前缀和标准答案的算法和 tools/segmentation-eval/prefix_eval.py 一样（92,917 个前缀），每个前缀带上这句的上文。
同一个引擎开 / 关 quiet_neural 各跑一遍，比首选。
用法：prefix_neural.py [--testset ...] [--limit N] [--out 明细.tsv] [--context-chars N] [--model-context-chars N]（#77，同 rerank_eval）；阈值可用环境变量 QT_NEURAL_TAU / QT_NEURAL_TAU_NAME 覆盖。
"""
import argparse, json, os, shutil, sys, tempfile
HERE = os.path.dirname(os.path.abspath(__file__))
PROJECT = os.path.abspath(os.path.join(HERE, "..", ".."))
sys.path.insert(0, os.path.join(PROJECT, "tools", "segmentation-eval"))
sys.path.insert(0, HERE)
import prefix_eval  # noqa: E402
import rerank_eval  # noqa: E402


def cases(testset, share):
    readings, syllables = prefix_eval.load_readings(share)
    out = []
    for line in open(testset, encoding="utf-8"):
        row = json.loads(line)
        inp, gold = row["input"], row["gold"]
        if not inp.isalpha() or not inp.isascii():
            continue
        starts = prefix_eval.align(inp, gold, readings, syllables)
        if starts is None:
            continue
        for k in range(1, len(inp) + 1):
            touched = sum(1 for s in starts if s < k)
            out.append(dict(input=inp[:k], gold=gold[:touched], context=row.get("context") or "", last=k == len(inp)))
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--testset", default=prefix_eval.DEFAULT_TESTSET)
    ap.add_argument("--share", default=PROJECT + "/engine/share")
    ap.add_argument("--limit", type=int, default=0)
    ap.add_argument("--out", default=None)
    ap.add_argument("--max-broken-rate", type=float, default=0.01)
    ap.add_argument("--context-chars", type=int, default=None)
    ap.add_argument("--model-context-chars", type=int, default=0)
    a = ap.parse_args()
    rows = cases(a.testset, a.share)
    if a.limit: rows = rows[: a.limit]
    rows = rerank_eval.clip_context(rows, a.context_chars)
    tmp = tempfile.mkdtemp(prefix="neural-prefix-")
    try:
        main_with(a, rows, tmp)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def main_with(a, rows, tmp):
    exe, lib = rerank_eval.build(tmp)
    model = rerank_eval.model_dir(tmp, a.model_context_chars)
    off = rerank_eval.run(exe, lib, a.share, os.path.join(tmp, "p-off"), "off", rows, model)
    on = rerank_eval.run(exe, lib, a.share, os.path.join(tmp, "p-on"), "on", rows, model)
    base = [o[0] == r["gold"] for o, r in zip(off, rows)]
    new = [o[0] == r["gold"] for o, r in zip(on, rows)]
    fixed = sum(1 for b, n in zip(base, new) if n and not b)
    broken = sum(1 for b, n in zip(base, new) if b and not n)
    changed = sum(1 for x, y in zip(off, on) if x[0] != y[0])
    last = [i for i, r in enumerate(rows) if r["last"]]
    summary = dict(context_chars=a.context_chars, model_context_chars=a.model_context_chars or None, prefixes=len(rows), base_hits=sum(base), base_rate=round(sum(base) / len(rows), 4), new_hits=sum(new),
                   new_rate=round(sum(new) / len(rows), 4), changed_first=changed, fixed=fixed, broken=broken, net=fixed - broken,
                   broken_rate=round(broken / len(rows), 5),
                   whole_sentences=dict(n=len(last), base=sum(base[i] for i in last), new=sum(new[i] for i in last)))
    print(json.dumps(summary, ensure_ascii=False))
    if a.out:
        with open(a.out, "w", encoding="utf-8") as f:
            for r, x, y, b, n in zip(rows, off, on, base, new):
                if x[0] != y[0]:
                    f.write(f"{r['input']}\t{r['gold']}\t{x[0]}\t{y[0]}\t{'改对' if n and not b else '改坏' if b and not n else '都不对'}\t{y[1]}\n")
    ok = summary["broken_rate"] <= a.max_broken_rate and summary["net"] > 0
    print("neural prefix eval:", "PASS" if ok else "FAIL")
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
