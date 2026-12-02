#!/usr/bin/env python3
"""#81 方案 c（最小改动）的离线实验：把整串的其他合法音节切分（加隔音符）各交给 librime 拼一次整句，
所有整句并成一个池子，再用和原型同样的打分（语法分 + λ×神经分，守门 τ）挑首选。
用法：segc.py --base /tmp/d81/base_on.jsonl --out /tmp/d81/segc_pool.tsv [--S 8]
输出给 run_proto.py 用的 base 文件（cands = 原候选前 4 + 各切分的前 4 整句）。
"""
import argparse, json, os, shutil, sys, tempfile
HERE = os.path.dirname(os.path.abspath(__file__))
PROJECT = os.path.abspath(os.path.join(HERE, "..", ".."))
sys.path.insert(0, HERE); sys.path.insert(0, os.path.join(PROJECT, "tools", "segmentation-eval"))
import baseline, prefix_eval  # noqa: E402


def segmentations(s, syl, cap=64):
    out = []
    def go(i, acc):
        if len(out) >= cap: return
        if i == len(s): out.append(acc[:]); return
        for L in range(min(6, len(s) - i), 0, -1):
            if s[i:i + L] in syl: acc.append(s[i:i + L]); go(i + L, acc); acc.pop()
    go(0, [])
    return sorted(out, key=lambda x: (len(x), x))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--base", required=True); ap.add_argument("--out", required=True)
    ap.add_argument("--S", type=int, default=8)
    a = ap.parse_args()
    rows = [json.loads(l) for l in open(a.base, encoding="utf-8")]
    _, syl = prefix_eval.load_readings(PROJECT + "/engine/share")
    syl |= {"lue", "nue", "jv", "qv", "xv", "yv"} | {s.replace("v", "u") for s in syl}
    queries, owners, nseg = [], [], []
    for i, r in enumerate(rows):
        segs = segmentations(r["input"], syl)[: a.S]
        nseg.append(len(segs))
        for sg in segs:
            queries.append(dict(input="'".join(sg), context=r["context"])); owners.append(i)
    tmp = tempfile.mkdtemp(prefix="neural-eval-segc-")
    try:
        exe, lib = baseline.build(tmp)
        res = baseline.dump(exe, lib, PROJECT + "/engine/share", tmp + "/profile", "off", queries, maxc=6)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    extra = [[] for _ in rows]; ms = [0.0] * len(rows)
    for o, (c, m) in zip(owners, res):
        extra[o] += [x for x in c[:4] if x]; ms[o] += m
    with open(a.out, "w", encoding="utf-8") as f:
        for r, e in zip(rows, extra):
            cands = r["cands"][:4]
            for x in e:
                if x not in cands: cands.append(x)
            f.write(json.dumps(dict(r, cands=cands), ensure_ascii=False) + "\n")
    q = lambda v, p: sorted(v)[min(len(v) - 1, int(len(v) * p))]
    print(f"切分数 p50 {q(nseg, .5)} p95 {q(nseg, .95)}；多出来的 librime 调用耗时（每句，整串一次）p50 {q(ms, .5):.1f} p95 {q(ms, .95):.1f}ms")
    print("其他切分出了正确整句的：", sum(1 for r, e in zip(rows, extra) if r["gold"] in e and r["gold"] not in r["cands"][:4]))


if __name__ == "__main__":
    main()
