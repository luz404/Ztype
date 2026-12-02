#!/usr/bin/env python3
"""#81 / #79 小排序模型实验：在原型候选池上训一个线性（或 1 层隐层）listwise 排序器，偶数号一半训练、奇数号一半测试。
特征都是输入法里每键能拿到的量（语法分、神经分、字数、词数、单字数、beam 名次、librime 名次）；不用金标准。
换首选要过守门：模型给新首选的分比 librime 原首选高 τ 以上才换（τ 也在训练半上选，要求改坏率 ≤ 1%）。
用法：ranker.py --base /tmp/d81/base_on.jsonl --proto /tmp/d81/proto_w50.jsonl [--K 32] [--hidden 0]
"""
import argparse, json, math, os, sys
import numpy as np
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from analyze import load  # noqa: E402
from baseline import bucket, BUCKETS  # noqa: E402

NAMES = ["g-gmax", "n", "n-nmax", "nsum-nsummax", "nc", "words/nc", "singles/nc", "log(br)", "not_in_beam", "lr==1", "lr>0",
         "g-gbase", "n-nbase", "grank", "nrank", "gz", "nz"]


def pool_of(r, K):
    items = [x for x in r["pool"] if x["g"] is not None and ((0 < x["br"] <= K) or x["lr"] > 0)]
    return items


def feats(r, K):
    items = pool_of(r, K)
    if not items: return items, None
    g = np.array([x["g"] for x in items]); n = np.array([x["n"] for x in items]); nc = np.array([x["nc"] for x in items], float)
    ns = n * nc
    base = next((i for i, x in enumerate(items) if x["t"] == r["base"]), None)
    gb = g[base] if base is not None else g.max(); nb = n[base] if base is not None else n.max()
    grank = np.argsort(np.argsort(-g)); nrank = np.argsort(np.argsort(-ns))
    F = np.stack([g - g.max(), n, n - n.max(), ns - ns.max(), nc, np.array([x["w"] for x in items]) / nc,
                  np.array([x["s1"] for x in items]) / nc, np.log([max(1, x["br"]) for x in items]),
                  np.array([x["br"] == 0 for x in items], float), np.array([x["lr"] == 1 for x in items], float),
                  np.array([x["lr"] > 0 for x in items], float), g - gb, n - nb, np.log1p(grank), np.log1p(nrank),
                  (g - g.mean()) / (g.std() + 1e-6), (n - n.mean()) / (n.std() + 1e-6)], 1)
    return items, F


class Model:
    def __init__(self, d, hidden, seed=0):
        rng = np.random.default_rng(seed)
        self.h = hidden
        if hidden:
            self.W1 = rng.normal(0, .1, (d, hidden)); self.b1 = np.zeros(hidden); self.w = rng.normal(0, .1, hidden)
        else:
            self.w = np.zeros(d)
        self.mu = None

    def score(self, F):
        X = (F - self.mu) / self.sd
        if self.h:
            H = np.tanh(X @ self.W1 + self.b1); return H @ self.w
        return X @ self.w

    def fit(self, data, epochs=300, lr=0.05, l2=1e-3):
        allF = np.concatenate([F for F, _ in data]); self.mu = allF.mean(0); self.sd = allF.std(0) + 1e-6
        params = [self.w] + ([self.W1, self.b1] if self.h else [])
        m = [np.zeros_like(p) for p in params]; v = [np.zeros_like(p) for p in params]
        for ep in range(epochs):
            grads = [np.zeros_like(p) for p in params]
            for F, y in data:
                X = (F - self.mu) / self.sd
                if self.h:
                    A = X @ self.W1 + self.b1; H = np.tanh(A); s = H @ self.w
                else:
                    s = X @ self.w
                p = np.exp(s - s.max()); p /= p.sum()
                ds = p.copy(); ds[y] -= 1
                if self.h:
                    grads[0] += H.T @ ds
                    dH = np.outer(ds, self.w) * (1 - H ** 2)
                    grads[1] += X.T @ dH; grads[2] += dH.sum(0)
                else:
                    grads[0] += X.T @ ds
            for i, (p_, g_) in enumerate(zip(params, grads)):
                g_ = g_ / len(data) + l2 * p_
                m[i] = .9 * m[i] + .1 * g_; v[i] = .999 * v[i] + .001 * g_ ** 2
                p_ -= lr * (m[i] / (1 - .9 ** (ep + 1))) / (np.sqrt(v[i] / (1 - .999 ** (ep + 1))) + 1e-8)


def decide(model, r, K, tau):
    items, F = feats(r, K)
    if not items: return r["base"]
    s = model.score(F); i = int(s.argmax())
    b = next((j for j, x in enumerate(items) if x["t"] == r["base"]), None)
    if b is None: return r["base"]
    return items[i]["t"] if s[i] - s[b] > tau else r["base"]


def evaluate(model, rows, K, tau):
    fixed = broken = base = new = 0
    for r in rows:
        c = decide(model, r, K, tau); b = r["base"] == r["gold"]; n = c == r["gold"]
        base += b; new += n; fixed += n and not b; broken += b and not n
    return dict(n=len(rows), base=base, new=new, fixed=fixed, broken=broken, broken_rate=broken / max(1, base))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--base", required=True)
    ap.add_argument("--proto", required=True)
    ap.add_argument("--K", type=int, default=32)
    ap.add_argument("--hidden", type=int, default=0)
    ap.add_argument("--swap", action="store_true", help="反过来：奇数半训练、偶数半测试")
    a = ap.parse_args()
    rows = load(a.base, a.proto)
    tr = [r for i, r in enumerate(rows) if i % 2 == (1 if a.swap else 0)]; te = [r for i, r in enumerate(rows) if i % 2 == (0 if a.swap else 1)]
    data = []
    for r in tr:
        items, F = feats(r, a.K)
        if F is None: continue
        y = next((i for i, x in enumerate(items) if x["t"] == r["gold"]), None)
        if y is None: continue  # 池子里没有金标准的句子不参与训练
        data.append((F, y))
    model = Model(data[0][0].shape[1], a.hidden); model.fit(data)
    best = None
    for tau in (0, .25, .5, 1, 1.5, 2, 3, 4):
        e = evaluate(model, tr, a.K, tau)
        if e["broken_rate"] <= 0.01 and (best is None or e["new"] > best[1]["new"]): best = (tau, e)
    tau, e = best
    print(f"训练半：{len(tr)} 句（池里有金标准 {len(data)}），τ={tau}：首选 {e['base']} → {e['new']}，改对 {e['fixed']} 改坏 {e['broken']}")
    x = evaluate(model, te, a.K, tau)
    print(f"测试半（没见过）：{x['n']} 句，首选 {x['base']} → {x['new']}（{100 * x['base'] / x['n']:.2f}% → {100 * x['new'] / x['n']:.2f}%），"
          f"改对 {x['fixed']} 改坏 {x['broken']}，改坏率 {100 * x['broken_rate']:.2f}%")
    print("| 音节数 | 测试句数 | 基线首选 | 排序器首选 | 改对 | 改坏 |\n|---|---|---|---|---|---|")
    for k in [bucket(lo) for lo, _ in BUCKETS] + ["全部"]:
        part = [r for r in te if k == "全部" or bucket(r["syl"]) == k]
        if part:
            y = evaluate(model, part, a.K, tau)
            print(f"| {k} | {y['n']} | {100 * y['base'] / y['n']:.1f}% | {100 * y['new'] / y['n']:.1f}% | {y['fixed']} | {y['broken']} |")
    if not a.hidden:
        print("权重（标准化后）：" + "，".join(f"{n} {w:+.2f}" for n, w in zip(NAMES, model.w)))
    nparam = model.w.size + (model.W1.size + model.b1.size if a.hidden else 0)
    print(f"参数个数 {nparam}")
    for r in rows:
        if r["id"].startswith("user"): print(f"用户坏例 {r['input']}：→ {decide(model, r, a.K, tau)}（金标准 {r['gold']}）")


if __name__ == "__main__":
    main()
