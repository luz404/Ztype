#!/usr/bin/env python3
"""#81 基线：真引擎（神经重排开）整句首选、首屏、候选里有没有正确整句，按音节数分桶。

把「首选不对」拆成两类：
  生成问题 = 正确整句根本不在候选列表里（前 300 个都没有）；
  排序问题 = 在候选里但没排第一。
用法：baseline.py [--testset …] [--neural on|off] [--out 明细.tsv] [--extra 额外用例.jsonl]
"""
import argparse, json, os, shutil, subprocess, sys, tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
PROJECT = os.path.abspath(os.path.join(HERE, "..", ".."))
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
from eval_set import DEFAULT_TESTSET  # noqa: E402  评测集：环境变量 ZTYPE_EVAL_SET
BUCKETS = [(1, 4), (5, 6), (7, 8), (9, 10), (11, 12), (13, 14), (15, 99)]


def build(tmp):
    src = PROJECT + "/src"
    lib = os.path.join(tmp, "libquiet_neural.dylib")
    subprocess.run(["xcrun", "clang", "-fobjc-arc", "-dynamiclib", "-O2", "-fvisibility=hidden", "-w", "-mmacosx-version-min=13.0",
                    src + "/neural/QTNeuralModel.c", src + "/neural/QTNeuralLua.m", src + "/neural/QTDecoder.cpp", "-L" + PROJECT + "/engine/lib", "-lrime-lua", "-lrime", "-lrime-octagram", "-lc++",
                    "-framework", "Foundation", "-framework", "Accelerate", "-install_name", "@rpath/libquiet_neural.dylib",
                    "-o", lib], check=True)
    exe = os.path.join(tmp, "cand_dump")
    subprocess.run(["xcrun", "clang", "-fobjc-arc", "-fmodules", "-fmodules-cache-path=" + os.path.join(tmp, "mc"), "-w",
                    "-mmacosx-version-min=13.0", "-I" + PROJECT + "/engine/include", "-I" + src, os.path.join(HERE, "cand_dump.m")] +
                   [os.path.join(src, n) for n in ("QTRimeEngine.m", "QTUserDictionary.m", "QTSelectionMemory.m", "QTGlossary.m",
                                                   "QTFragmentLearning.m", "QTPasteLearning.m", "QTPinyinReading.m", "QTPreferences.m")] +
                   ["-L" + PROJECT + "/engine/lib", "-lrime", "-Wl,-needed-lrime-lua", "-Wl,-needed-lrime-octagram",
                    "-Wl,-rpath," + PROJECT + "/engine/lib", "-framework", "Cocoa", "-framework", "Security", "-o", exe], check=True)
    return exe, lib


def dump(exe, lib, share, profile, mode, rows, maxc=300):
    proc = subprocess.Popen([exe, share, profile, mode, lib, str(maxc)], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                            stderr=subprocess.DEVNULL, text=True, encoding="utf-8")
    out = []
    for row in rows:
        ctx = (row.get("context") or "").replace("\t", " ").replace("\n", " ")
        proc.stdin.write(ctx + "\t" + row["input"] + "\n"); proc.stdin.flush()
        inp, cands, ms = proc.stdout.readline().rstrip("\n").split("\t")
        assert inp == row["input"], (inp, row["input"])
        out.append((cands.split("\x1f") if cands else [], float(ms)))
    proc.stdin.close(); proc.wait()
    return out


def bucket(n):
    for lo, hi in BUCKETS:
        if lo <= n <= hi: return f"{lo}-{hi}" if hi < 99 else f"{lo}+"
    return "?"


def load_rows(testset, extra=None):
    rows = [json.loads(l) for l in open(testset, encoding="utf-8")]
    if extra and os.path.exists(extra): rows += [json.loads(l) for l in open(extra, encoding="utf-8")]
    return [r for r in rows if r["input"].isascii() and r["input"].isalpha()]


def summarize(rows, ranks):
    """ranks[i] = 正确整句在候选里的位置（1 起），0 = 不在。"""
    table = {}
    for r, k in zip(rows, ranks):
        for key in (bucket(r.get("syllables") or len(r["gold"])), "全部"):
            t = table.setdefault(key, dict(n=0, top1=0, page=0, inlist=0))
            t["n"] += 1; t["top1"] += k == 1; t["page"] += 1 <= k <= 9; t["inlist"] += k >= 1
    order = [bucket(lo) for lo, _ in BUCKETS] + ["全部"]
    return [(key, table[key]) for key in order if key in table]


def print_table(summary, title):
    print(f"\n## {title}")
    print("| 音节数 | 句数 | 首选对 | 首屏有 | 候选里有 | 首选错：生成问题（不在候选里） | 首选错：排序问题（在但不是第一） |")
    print("|---|---|---|---|---|---|---|")
    for key, t in summary:
        n = t["n"]; wrong = n - t["top1"]; gen = n - t["inlist"]; rank = t["inlist"] - t["top1"]
        pct = lambda x: f"{100 * x / n:.1f}%"
        share = lambda x: f"{x}（{100 * x / max(1, wrong):.0f}%）"
        print(f"| {key} | {n} | {pct(t['top1'])} | {pct(t['page'])} | {pct(t['inlist'])} | {share(gen)} | {share(rank)} |")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--testset", default=DEFAULT_TESTSET)
    ap.add_argument("--extra", default=os.path.join(HERE, "user_cases.jsonl"))
    ap.add_argument("--share", default=PROJECT + "/engine/share")
    ap.add_argument("--neural", default="on")
    ap.add_argument("--limit", type=int, default=0)
    ap.add_argument("--out", default=None)
    a = ap.parse_args()
    rows = load_rows(a.testset, a.extra)
    if a.limit: rows = rows[: a.limit]
    tmp = tempfile.mkdtemp(prefix="neural-eval-decoder-")
    try:
        exe, lib = build(tmp)
        res = dump(exe, lib, a.share, os.path.join(tmp, "profile"), a.neural, rows)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    ranks = [(c.index(r["gold"]) + 1) if r["gold"] in c else 0 for r, (c, _) in zip(rows, res)]
    print_table(summarize(rows, ranks), f"整句（神经重排 {a.neural}，{len(rows)} 句）")
    ms = sorted(m for _, m in res)
    print(f"\n整串一次出候选耗时 p50 {ms[len(ms) // 2]:.2f}ms p95 {ms[int(len(ms) * .95)]:.2f}ms")
    for r, (c, _), k in zip(rows, res, ranks):
        if r["group"] == "user":
            print(f"用户坏例 {r['input']}：金标准 {r['gold']} 位置 {k or '不在'}；前 4：{' / '.join(c[:4])}")
    if a.out:
        with open(a.out, "w", encoding="utf-8") as f:
            for r, (c, ms_), k in zip(rows, res, ranks):
                f.write(json.dumps(dict(id=r["id"], input=r["input"], gold=r["gold"], syllables=r.get("syllables"),
                                        context=r.get("context") or "", rank=k, cands=c[:40], ms=ms_), ensure_ascii=False) + "\n")


if __name__ == "__main__":
    main()
