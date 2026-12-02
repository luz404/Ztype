#!/usr/bin/env python3
"""#81 原型评测分析：整句首选 / 正确整句进候选率 / 按长度分桶 / 改对改坏；参数在偶数号一半上选，奇数号一半上报。
用法：analyze.py --base /tmp/d81/base_on.jsonl --proto /tmp/d81/proto_k64.jsonl
选首选的规则（全是原型里能算出来的量）：
  池子 = beam 前 K 条 ∪ librime 前 4 个全汉字候选；每条 s = 语法分 g + λ × 神经分(按字平均) × 字数。
  s 最大的那条和 librime 原首选比，高出 τ 以上才换（τ = 守门）。
"""
import argparse, itertools, json, math, os, sys
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from baseline import bucket, BUCKETS  # noqa: E402


def load(base, proto):
    B = [json.loads(l) for l in open(base, encoding="utf-8")]
    P = [json.loads(l) for l in open(proto, encoding="utf-8")]
    assert len(B) == len(P)
    rows = []
    for b, p in zip(B, P):
        st = p["steps"][-1]
        pool = [dict(t=x[0], g=x[1], n=x[2], br=x[3], lr=x[4], w=x[5], s1=x[6], nc=len(x[0])) for x in st["pool"]]
        rows.append(dict(id=b["id"], input=b["input"], gold=b["gold"], syl=b["syllables"] or len(b["gold"]), base=(b["cands"] or [""])[0],
                         pool=pool, gold_g=st["gold_g"], gold_n=st.get("gold_n"), ms=[s["ms"] for s in p["steps"]], ms_neural=st["ms_neural"]))
    return rows


def choose(r, K, lam, tau):
    best, bs = None, -1e18
    base_s = None
    for x in r["pool"]:
        if x["br"] > K and x["lr"] == 0: continue
        if x["br"] == 0 and x["lr"] == 0: continue
        if x["g"] is None: continue
        s = x["g"] + lam * x["n"] * x["nc"]
        if x["t"] == r["base"]: base_s = s
        if s > bs: best, bs = x["t"], s
    if best is None or base_s is None: return r["base"]
    return best if bs - base_s > tau else r["base"]


def evaluate(rows, fn):
    fixed = broken = top1 = base1 = 0
    for r in rows:
        c = fn(r); b = r["base"] == r["gold"]; n = c == r["gold"]
        top1 += n; base1 += b; fixed += n and not b; broken += b and not n
    return dict(n=len(rows), base=base1, new=top1, fixed=fixed, broken=broken, net=fixed - broken, broken_rate=broken / max(1, base1))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--base", required=True)
    ap.add_argument("--proto", required=True)
    ap.add_argument("--max-broken", type=float, default=0.01)
    a = ap.parse_args()
    rows = load(a.base, a.proto)
    even = [r for i, r in enumerate(rows) if i % 2 == 0]; odd = [r for i, r in enumerate(rows) if i % 2 == 1]

    # 1. 生成：正确整句在哪儿
    print("## 正确整句进候选率（按音节数）")
    print("| 音节数 | 句数 | librime 候选里有 | 在原型音节格里（强制解码能拼出） | beam 前4 | 前8 | 前16 | 前32 | 前64 | 池子(前16∪librime) |")
    print("|---|---|---|---|---|---|---|---|---|---|")
    keys = [bucket(lo) for lo, _ in BUCKETS] + ["全部"]
    stat = {}
    for r in rows:
        gb = next((x["br"] for x in r["pool"] if x["t"] == r["gold"] and x["br"] > 0), 0)
        gl = any(x["t"] == r["gold"] and x["lr"] > 0 for x in r["pool"])
        for k in (bucket(r["syl"]), "全部"):
            s = stat.setdefault(k, [0] * 9)
            s[0] += 1; s[1] += gl; s[2] += r["gold_g"] is not None
            for j, K in enumerate((4, 8, 16, 32, 64)): s[3 + j] += 0 < gb <= K
            s[8] += gl or 0 < gb <= 16
    for k in keys:
        if k not in stat: continue
        s = stat[k]; pct = lambda x: f"{100 * x / s[0]:.1f}%"
        print(f"| {k} | {s[0]} | " + " | ".join(pct(x) for x in s[1:]) + " |")

    # librime 漏掉的句子归因
    miss = [r for r in rows if not any(x["t"] == r["gold"] and x["lr"] > 0 for x in r["pool"])]
    lat = sum(r["gold_g"] is None for r in miss)
    inb = sum(any(x["t"] == r["gold"] and 0 < x["br"] <= 64 for x in r["pool"]) for r in miss)
    print(f"\nlibrime 候选里没有正确整句：{len(miss)} 句；其中音节格里就拼不出（词典 / 读音 / 非汉字）{lat}，"
          f"格里有、beam 前 64 里有 {inb}，格里有但被 beam 剪掉 {len(miss) - lat - inb}")
    gn = [r for r in miss if r["gold_g"] is not None]
    better_n = sum(1 for r in gn if r["gold_n"] is not None and r["gold_n"] > max((x["n"] for x in r["pool"] if x["lr"] == 1), default=-99))
    print(f"  格里有的 {len(gn)} 句里，神经模型给金标准的分比 librime 原首选高的：{better_n}")

    # 2. 选首选：偶数半上扫参数
    grid = []
    for K, lam, tau in itertools.product((4, 8, 16, 32, 64), (0, 0.5, 1, 1.5, 2, 3, 4, 6), (0, 0.5, 1, 2, 3, 4, 6)):
        e = evaluate(even, lambda r: choose(r, K, lam, tau))
        grid.append((K, lam, tau, e))
    ok = [g for g in grid if g[3]["broken_rate"] <= a.max_broken]
    K, lam, tau, e = max(ok, key=lambda g: (g[3]["net"], -g[3]["broken"]))
    print(f"\n## 选首选（偶数半选参数：K={K} λ={lam} τ={tau}；偶数半 改对 {e['fixed']} 改坏 {e['broken']}）")
    for name, part in (("奇数半（没参与选参数）", odd), ("全部", rows)):
        x = evaluate(part, lambda r: choose(r, K, lam, tau))
        print(f"- {name}：{x['n']} 句，首选 {x['base']} → {x['new']}（{100 * x['base'] / x['n']:.2f}% → {100 * x['new'] / x['n']:.2f}%），"
              f"改对 {x['fixed']}，改坏 {x['broken']}，改坏率 {100 * x['broken_rate']:.2f}%")
    print("\n| 音节数 | 句数 | 基线首选 | 原型首选 | 改对 | 改坏 |\n|---|---|---|---|---|---|")
    for k in keys:
        part = [r for r in rows if k == "全部" or bucket(r["syl"]) == k]
        if not part: continue
        x = evaluate(part, lambda r: choose(r, K, lam, tau))
        print(f"| {k} | {x['n']} | {100 * x['base'] / x['n']:.1f}% | {100 * x['new'] / x['n']:.1f}% | {x['fixed']} | {x['broken']} |")
    print("\n参数敏感性（全部句子，改坏率 ≤1% 里净提升最大的几组）：")
    allg = []
    for K2, lam2, tau2, _ in grid:
        x = evaluate(rows, lambda r: choose(r, K2, lam2, tau2))
        if x["broken_rate"] <= a.max_broken: allg.append((x["net"], K2, lam2, tau2, x))
    for net, K2, lam2, tau2, x in sorted(allg, key=lambda t: -t[0])[:8]:
        print(f"  K={K2} λ={lam2} τ={tau2}: 首选 {x['new']}（{100 * x['new'] / x['n']:.2f}%）改对 {x['fixed']} 改坏 {x['broken']}")
    # 上限：池子里有金标准就算对
    for K2 in (4, 16, 64):
        orc = sum(1 for r in rows if r["base"] == r["gold"] or any(x["t"] == r["gold"] and (0 < x["br"] <= K2 or x["lr"]) for x in r["pool"]))
        print(f"  上限（池子 K={K2} 里有金标准就算对）：{orc}（{100 * orc / len(rows):.1f}%）")
    # 3. 耗时
    keys_ms = sorted(m for r in rows for m in r["ms"])
    tot = sorted(r["ms"][-1] + r["ms_neural"] for r in rows)
    q = lambda v, p: v[min(len(v) - 1, int(len(v) * p))]
    print(f"\n耗时：beam 每键增量 p50 {q(keys_ms, .5):.3f} p95 {q(keys_ms, .95):.3f} 最大 {keys_ms[-1]:.2f}ms；"
          f"最后一键 beam+神经池打分 p50 {q(tot, .5):.2f} p95 {q(tot, .95):.2f}ms")
    for r in rows:
        if r["id"].startswith("user"):
            c = choose(r, K, lam, tau)
            gb = next((x for x in r["pool"] if x["t"] == r["gold"]), None)
            print(f"用户坏例 {r['input']}：原 {r['base']} → 原型 {c}；金标准 {r['gold']} 语法分 {r['gold_g']} 神经 {r['gold_n']} 池里 {gb}")


if __name__ == "__main__":
    main()
