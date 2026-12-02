#!/usr/bin/env python3
"""#81 整句和前缀一起选参数：偶数号句子上，整句改坏率（/基线对的）≤1% 且前缀改坏率（/前缀数，#60 口径）≤1%，
整句净提升最大；奇数号句子上报两项。
用法：joint_select.py --base /tmp/d81/base_on.jsonl --proto 整句原型输出 --pbase /tmp/d81/prefix_on.jsonl --pproto 前缀原型输出
"""
import argparse, itertools, os, sys
HERE = os.path.dirname(os.path.abspath(__file__)); sys.path.insert(0, HERE)
import analyze, analyze_prefix  # noqa: E402


def main():
    ap = argparse.ArgumentParser()
    for k in ("base", "proto", "pbase", "pproto"): ap.add_argument("--" + k, required=True)
    ap.add_argument("--Ks", default="8,16,32")
    a = ap.parse_args()
    W = analyze.load(a.base, a.proto); Pf = analyze_prefix.load(a.pbase, a.pproto)
    we = [r for i, r in enumerate(W) if i % 2 == 0]; wo = [r for i, r in enumerate(W) if i % 2 == 1]
    pe = [r for r in Pf if r["sent"] % 2 == 0]; po = [r for r in Pf if r["sent"] % 2 == 1]
    res = []
    for K, lam, tau in itertools.product([int(x) for x in a.Ks.split(",")], (1, 1.25, 1.5, 2), (1, 2, 3, 4)):
        w = analyze.evaluate(we, lambda r: analyze.choose(r, K, lam, tau))
        p = analyze_prefix.ev(pe, K, lam, tau)
        ok = w["broken_rate"] <= 0.01 and p["rate"] <= 0.01
        res.append((ok, w["net"], K, lam, tau, w, p))
        print(f"K={K} λ={lam} τ={tau}: 偶数半 整句 净 {w['net']} 改坏率 {100 * w['broken_rate']:.2f}%；前缀 净 {p['fixed'] - p['broken']} 改坏率 {100 * p['rate']:.2f}%{'' if ok else '  ✗'}")
    ok = [r for r in res if r[0]]
    _, _, K, lam, tau, _, _ = max(ok, key=lambda r: (r[1], -r[2]))
    print(f"\n选定 K={K} λ={lam} τ={tau}")
    for name, w_, p_ in (("奇数半（没参与选）", wo, po), ("全部", W, Pf)):
        w = analyze.evaluate(w_, lambda r: analyze.choose(r, K, lam, tau)); p = analyze_prefix.ev(p_, K, lam, tau)
        print(f"- {name}：整句 {100 * w['base'] / w['n']:.2f}% → {100 * w['new'] / w['n']:.2f}%（改对 {w['fixed']} 改坏 {w['broken']}，"
              f"改坏率 {100 * w['broken_rate']:.2f}%）；前缀 {100 * p['base'] / p['n']:.2f}% → {100 * p['new'] / p['n']:.2f}%（改对 {p['fixed']} 改坏 {p['broken']}，"
              f"改坏 / 前缀 {100 * p['rate']:.2f}%）")


if __name__ == "__main__":
    main()
