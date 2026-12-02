#!/usr/bin/env python3
"""#76 个人词序给整句加分：「学习 → 测试」评测（真引擎全链路，神经重排照默认开着，隔离的临时用户目录）。

评测集没有用户的个人历史，所以造历史：把评测集的句子当成用户上屏过的（像用户一样打拼音、逐段选出金标准），
再测另一批句子的首选。开 / 关 quiet_word_order 两个隔离目录喂同样的历史（原生用户词库、#65 词对两边都学），只差加分。

  word_order_eval.py split   [--split halves|interleave|halves-reverse|interleave-odd]
                                                          前一半（或偶数号）当历史，后一半（或奇数号）测首选；-reverse / -odd 反过来
  word_order_eval.py repeat                               全部当历史，再把同样的句子打一遍
  word_order_eval.py empty                                空历史：开 / 关首选必须完全一样（对前缀评测无害的前提）
  word_order_eval.py prefix  [--split ...]                同 split，但测后一半每个字母前缀的首选（和 prefix_eval 同口径）
  word_order_eval.py latency [--stress-pairs 30000]       学满全部 + 合成词对到上限，逐键开 / 关对照，每键额外耗时 p95
通用：[--testset ...] [--limit N] [--no-neural] [--out 明细.tsv]；门槛可用 QT_WORD_ORDER_MIN / QT_WORD_ORDER_MARGIN 覆盖。
合格（split / repeat / prefix）：改坏率 ≤ 1%（改坏 / 基线对的）、净提升 > 0；empty：0 处不同；latency：p95 ≤ 3ms。不合格退出码 1。
"""
import argparse, json, math, os, random, shutil, subprocess, sys, tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
PROJECT = os.path.abspath(os.path.join(HERE, "..", ".."))
sys.path.insert(0, os.path.join(PROJECT, "tools", "segmentation-eval"))
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
from eval_set import DEFAULT_TESTSET  # noqa: E402  评测集：环境变量 ZTYPE_EVAL_SET


def build(tmp):
    src = PROJECT + "/src"
    lib = os.path.join(tmp, "libquiet_neural.dylib")
    subprocess.run(["xcrun", "clang", "-fobjc-arc", "-dynamiclib", "-O2", "-fvisibility=hidden", "-w", "-mmacosx-version-min=13.0",
                    src + "/neural/QTNeuralModel.c", src + "/neural/QTNeuralLua.m", src + "/neural/QTDecoder.cpp", "-L" + PROJECT + "/engine/lib", "-lrime-lua", "-lrime", "-lrime-octagram", "-lc++",
                    "-framework", "Foundation", "-framework", "Accelerate", "-install_name", "@rpath/libquiet_neural.dylib",
                    "-o", lib], check=True)
    exe = os.path.join(tmp, "word_order_driver")
    subprocess.run(["xcrun", "clang", "-fobjc-arc", "-fmodules", "-fmodules-cache-path=" + os.path.join(tmp, "mc"), "-w",
                    "-mmacosx-version-min=13.0", "-I" + PROJECT + "/engine/include", "-I" + src, os.path.join(HERE, "word_order_driver.m")] +
                   [os.path.join(src, n) for n in ("QTRimeEngine.m", "QTUserDictionary.m", "QTSelectionMemory.m", "QTGlossary.m",
                                                   "QTFragmentLearning.m", "QTPasteLearning.m", "QTPinyinReading.m", "QTPreferences.m")] +
                   ["-L" + PROJECT + "/engine/lib", "-lrime", "-Wl,-needed-lrime-lua", "-Wl,-needed-lrime-octagram",
                    "-Wl,-rpath," + PROJECT + "/engine/lib", "-framework", "Cocoa", "-framework", "Security", "-o", exe], check=True)
    return exe, lib


class Driver:
    def __init__(self, exe, lib, share, profile, mode, neural):
        self.p = subprocess.Popen([exe, share, profile, mode, "on" if neural else "off", lib if neural else ""],
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, encoding="utf-8")

    def cmd(self, *fields):
        clean = [str(x).replace("\t", " ").replace("\n", " ") for x in fields]
        self.p.stdin.write("\t".join(clean) + "\n"); self.p.stdin.flush()
        return self.p.stdout.readline().rstrip("\n").split("\t")

    def close(self):
        self.p.stdin.close(); self.p.wait()


def load(testset, limit):
    rows = [json.loads(l) for l in open(testset, encoding="utf-8")]
    rows = [r for r in rows if r["input"].isascii() and r["input"].isalpha()]
    return rows[:limit] if limit else rows


def learn(d, rows):
    ok = 0
    for r in rows:
        if not r.get("context"): d.cmd("B")
        out = d.cmd("L", r.get("context") or "", r["input"], r["gold"])
        ok += out[1] == r["gold"]
    return ok


def test(d, cases):
    return [d.cmd("T", c.get("context") or "", c["input"]) for c in cases]


def mcnemar(b, c):
    n = b + c
    if n == 0: return 1.0
    return min(1.0, 2 * sum(math.comb(n, i) for i in range(min(b, c) + 1)) / 2 ** n)


def compare(cases, off, on, label):
    base = [o[1] == c["gold"] for o, c in zip(off, cases)]
    new = [o[1] == c["gold"] for o, c in zip(on, cases)]
    fixed = [i for i in range(len(cases)) if new[i] and not base[i]]
    broken = [i for i in range(len(cases)) if base[i] and not new[i]]
    moved = sum(1 for o in on if o[2].startswith("moved"))
    times = sorted(float(o[3]) - float(f[3]) for o, f in zip(on, off))
    summary = dict(scenario=label, cases=len(cases), base_top1=sum(base), base_rate=round(sum(base) / max(1, len(cases)), 4),
                   new_top1=sum(new), new_rate=round(sum(new) / max(1, len(cases)), 4),
                   changed_first=sum(1 for x, y in zip(off, on) if x[1] != y[1]), moved=moved,
                   fixed=len(fixed), broken=len(broken), net=len(fixed) - len(broken),
                   broken_rate=round(len(broken) / max(1, sum(base)), 4), mcnemar_p=round(mcnemar(len(fixed), len(broken)), 5))
    return summary, fixed, broken


def split_rows(rows, how):
    """interleave：偶数号当历史、奇数号测（同一篇里的话题接得上）；interleave-odd 反过来。
    halves：前一半当历史、后一半测（话题基本不重叠）；halves-reverse 反过来。"""
    even = [r for i, r in enumerate(rows) if i % 2 == 0]
    odd = [r for i, r in enumerate(rows) if i % 2 == 1]
    half = len(rows) // 2
    return {"interleave": (even, odd), "interleave-odd": (odd, even),
            "halves": (rows[:half], rows[half:]), "halves-reverse": (rows[half:], rows[:half])}[how]


def prefix_cases(rows, share):
    import prefix_eval
    readings, syllables = prefix_eval.load_readings(share)
    out = []
    for r in rows:
        starts = prefix_eval.align(r["input"], r["gold"], readings, syllables)
        if starts is None: continue
        for k in range(1, len(r["input"]) + 1):
            touched = sum(1 for s in starts if s < k)
            out.append(dict(input=r["input"][:k], gold=r["gold"][:touched], context=r.get("context") or "", last=k == len(r["input"])))
    return out


def run_pair(a, tmp, exe, lib, history, cases, label):
    results = {}
    for mode in ("off", "on"):
        d = Driver(exe, lib, a.share, os.path.join(tmp, f"{label}-{mode}"), mode, not a.no_neural)
        learned = learn(d, history) if history else 0
        results[mode] = test(d, cases)
        d.close()
        shutil.rmtree(os.path.join(tmp, f"{label}-{mode}"), ignore_errors=True)
    summary, fixed, broken = compare(cases, results["off"], results["on"], label)
    summary["history"] = len(history); summary["history_committed_exactly"] = learned
    print(json.dumps(summary, ensure_ascii=False))
    for tag, lst in (("改坏", broken[:40]), ("改对", fixed[:20])):
        for i in lst:
            print(f"{tag}\t{cases[i]['input']}\t金标准 {cases[i]['gold']}\t原 {results['off'][i][1]}\t新 {results['on'][i][1]}\t{results['on'][i][2]}")
    if a.out:
        with open(a.out, "a", encoding="utf-8") as f:
            for c, x, y in zip(cases, results["off"], results["on"]):
                if x[1] != y[1]: f.write(f"{label}\t{c['input']}\t{c['gold']}\t{x[1]}\t{y[1]}\t{y[2]}\n")
    return summary


def stress_file(path, pairs, rng):
    # 合成词对补到上限（真实学到的保留），键和词都是随机汉字串。
    existing = 0
    if os.path.exists(path):
        existing = sum(1 for l in open(path, encoding="utf-8") if not l.startswith("#"))
    day = int(__import__("time").time() // 86400)
    han = lambda n: "".join(chr(rng.randint(0x4E00, 0x9FA5)) for _ in range(n))
    with open(path, "a", encoding="utf-8") as f:
        for _ in range(max(0, pairs - existing)):
            key = ("u:" + han(rng.randint(1, 4))) if rng.random() < 0.6 else ("t:" + han(2))
            f.write(f"{key}\t{han(rng.randint(1, 3))}\t{rng.randint(1, 9)}\t{day - rng.randint(0, 170)}\n")


def latency(a, tmp, exe, lib, rows):
    rng = random.Random(76)
    profiles = {}
    # 两边都学满全部句子，再补合成词对到上限：只差开关。
    for mode in ("off", "on"):
        prof = os.path.join(tmp, f"lat-{mode}")
        d = Driver(exe, lib, a.share, prof, mode, not a.no_neural)
        learn(d, rows)
        d.close()
        profiles[mode] = prof
    pairs_learned = sum(1 for l in open(os.path.join(profiles["on"], "quiet_association.txt"), encoding="utf-8") if not l.startswith("#"))
    for mode in ("off", "on"):
        stress_file(os.path.join(profiles[mode], "quiet_association.txt"), a.stress_pairs, random.Random(76))
    sample = rows[:: max(1, len(rows) // a.latency_sentences)][: a.latency_sentences]
    keys = {}
    for mode in ("off", "on"):
        d = Driver(exe, lib, a.share, profiles[mode], mode, not a.no_neural)
        per = []
        for r in sample:
            best = None
            for _ in range(3):
                t = [float(x) for x in d.cmd("K", r.get("context") or "", r["input"])[2].split(",")]
                best = t if best is None else [min(x, y) for x, y in zip(best, t)]
            per.append(best)
        d.close()
        keys[mode] = per
    extra = sorted(y - x for off, on in zip(keys["off"], keys["on"]) for x, y in zip(off, on))
    on_all = sorted(y for on in keys["on"] for y in on)
    p = lambda v, q: v[min(len(v) - 1, max(0, math.ceil(q * len(v)) - 1))]
    summary = dict(scenario="latency", sentences=len(sample), keys=len(extra), pairs_learned=pairs_learned, pairs_total=a.stress_pairs,
                   extra_p50_ms=round(p(extra, 0.5), 3), extra_p95_ms=round(p(extra, 0.95), 3), extra_max_ms=round(extra[-1], 3),
                   on_p95_ms=round(p(on_all, 0.95), 3),
                   file_bytes=os.path.getsize(os.path.join(profiles["on"], "quiet_association.txt")))
    print(json.dumps(summary, ensure_ascii=False))
    for prof in profiles.values(): shutil.rmtree(prof, ignore_errors=True)
    return summary


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("what", choices=["split", "repeat", "empty", "prefix", "latency"])
    ap.add_argument("--testset", default=DEFAULT_TESTSET)
    ap.add_argument("--share", default=PROJECT + "/engine/share")
    ap.add_argument("--split", default="halves", choices=["halves", "interleave", "halves-reverse", "interleave-odd"])
    ap.add_argument("--limit", type=int, default=0)
    ap.add_argument("--no-neural", action="store_true")
    ap.add_argument("--out", default=None)
    ap.add_argument("--max-broken-rate", type=float, default=0.01)
    ap.add_argument("--stress-pairs", type=int, default=30000)
    ap.add_argument("--latency-sentences", type=int, default=200)
    a = ap.parse_args()
    rows = load(a.testset, a.limit)
    tmp = tempfile.mkdtemp(prefix="word-order-eval-")
    try:
        exe, lib = build(tmp)
        if a.what == "latency":
            s = latency(a, tmp, exe, lib, rows)
            ok = s["extra_p95_ms"] <= 3.0
        elif a.what == "empty":
            s = run_pair(a, tmp, exe, lib, [], rows, "empty")
            ok = s["changed_first"] == 0
        else:
            if a.what == "repeat": history, tests = rows, rows
            else: history, tests = split_rows(rows, a.split)
            cases = prefix_cases(tests, a.share) if a.what == "prefix" else tests
            s = run_pair(a, tmp, exe, lib, history, cases, f"{a.what}-{a.split}" if a.what != "repeat" else "repeat")
            ok = s["broken_rate"] <= a.max_broken_rate and s["net"] > 0
        print("word order eval:", "PASS" if ok else "FAIL")
        sys.exit(0 if ok else 1)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    main()
