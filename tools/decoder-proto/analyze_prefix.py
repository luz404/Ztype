#!/usr/bin/env python3
"""#81 原型的逐字母前缀评测：每个前缀的首选（规则同 analyze.py 的 choose），按整句音节数分桶，和真引擎基线比。
用法：analyze_prefix.py --base /tmp/d81/prefix_on.jsonl --proto /tmp/d81/proto_prefix.jsonl [--K 32 --lam 1.5 --tau 2]
不给 K/λ/τ 时在偶数号句子上扫（改坏率 ≤1% 里净提升最大），奇数号句子上报。
"""
import argparse, itertools, json, os, sys
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from analyze import choose  # noqa: E402
from baseline import bucket, BUCKETS  # noqa: E402


def load(base, proto):
    B = [json.loads(l) for l in open(base, encoding="utf-8")]
    P = [json.loads(l) for l in open(proto, encoding="utf-8")]
    rows, bi, sent = [], 0, -1
    for p in P:
        sent += 1
        for k, st in enumerate(p["steps"]):
            b = B[bi]; bi += 1
            assert b["input"] == p["input"][: k + 1], (b["input"], p["input"][: k + 1])
            pool = [dict(t=x[0], g=x[1], n=x[2], br=x[3], lr=x[4], w=x[5], s1=x[6], nc=len(x[0])) for x in st["pool"]]
            rows.append(dict(sent=sent, input=b["input"], gold=b["gold"], syl=b["syllables"], base=(b["cands"] or [""])[0], pool=pool,
                             ms=st["ms"], ms_neural=st["ms_neural"], last=b["last"]))
    assert bi == len(B), (bi, len(B))
    return rows


def ev(rows, K, lam, tau):
    f = br = base = new = 0
    for r in rows:
        c = choose(r, K, lam, tau); b = r["base"] == r["gold"]; n = c == r["gold"]
        base += b; new += n; f += n and not b; br += b and not n
    return dict(n=len(rows), base=base, new=new, fixed=f, broken=br, rate=br / max(1, len(rows)), rate_b=br / max(1, base))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--base", required=True); ap.add_argument("--proto", required=True)
    ap.add_argument("--K", type=int); ap.add_argument("--lam", type=float); ap.add_argument("--tau", type=float)
    a = ap.parse_args()
    rows = load(a.base, a.proto)
    even = [r for r in rows if r["sent"] % 2 == 0]; odd = [r for r in rows if r["sent"] % 2 == 1]
    if a.K is None:
        cands = []
        for K, lam, tau in itertools.product((8, 16, 32), (0.5, 1, 1.5, 2, 3), (0, 0.5, 1, 2, 3, 4)):
            e = ev(even, K, lam, tau)
            if e["rate_b"] <= 0.01: cands.append((e["new"] - e["base"], K, lam, tau))
        _, a.K, a.lam, a.tau = max(cands)
    print(f"参数 K={a.K} λ={a.lam} τ={a.tau}")
    for name, part in (("偶数句", even), ("奇数句", odd), ("全部", rows)):
        x = ev(part, a.K, a.lam, a.tau)
        print(f"- {name}：{x['n']} 个前缀，首选 {100 * x['base'] / x['n']:.2f}% → {100 * x['new'] / x['n']:.2f}%，改对 {x['fixed']} 改坏 {x['broken']}"
              f"（改坏 / 前缀 {100 * x['rate']:.2f}%，改坏 / 基线对的 {100 * x['rate_b']:.2f}%）")
    print("| 整句音节数 | 前缀数 | 基线前缀首选 | 原型前缀首选 | 改对 | 改坏 |\n|---|---|---|---|---|---|")
    for k in [bucket(lo) for lo, _ in BUCKETS] + ["全部"]:
        part = [r for r in rows if k == "全部" or bucket(r["syl"]) == k]
        if part:
            x = ev(part, a.K, a.lam, a.tau)
            print(f"| {k} | {x['n']} | {100 * x['base'] / x['n']:.1f}% | {100 * x['new'] / x['n']:.1f}% | {x['fixed']} | {x['broken']} |")
    last = [r for r in rows if r["last"]]
    x = ev(last, a.K, a.lam, a.tau)
    print(f"打完的整句（每句最后一个前缀）：{100 * x['base'] / x['n']:.2f}% → {100 * x['new'] / x['n']:.2f}%")
    q = lambda v, p: v[min(len(v) - 1, int(len(v) * p))]
    beam = sorted(r["ms"] for r in rows); tot = sorted(r["ms"] + r["ms_neural"] for r in rows)
    pool = sorted(len(r["pool"]) for r in rows)
    print(f"每键（原型本身，不含 librime）：beam+补全 p50 {q(beam, .5):.3f} p95 {q(beam, .95):.3f} ms；"
          f"beam+补全+神经池打分 p50 {q(tot, .5):.2f} p95 {q(tot, .95):.2f} 最大 {tot[-1]:.1f} ms；池子大小 p50 {q(pool, .5)} p95 {q(pool, .95)}")


if __name__ == "__main__":
    main()
