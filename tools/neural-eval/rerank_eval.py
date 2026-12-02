#!/usr/bin/env python3
"""#59 神经重排在真引擎链路上的整句评测（3385 句，带上文）。

同一个引擎、同一份 share，开 / 关 quiet_neural 各跑一遍（关 = 原排序基线），比首选。
用法：
  rerank_eval.py [--testset 评测集.jsonl，缺省 $ZTYPE_EVAL_SET] [--out /tmp/neural.tsv]
                 [--max-broken-rate 0.01] [--limit N] [--context-chars N] [--model-context-chars N]
  #77：--context-chars N 只给上文的最后 N 个字（0 = 不给上文，模拟读不到光标前文字的旧做法）；
       --model-context-chars N 临时改模型的上文窗口（model.json 的 context_chars，引擎上限 128），只给评测用。
不合格（改坏率 > 上限或净提升 ≤ 0）退出码 1。改坏率 = 改坏 / 基线首选对的句数。
"""
import argparse, json, os, shutil, subprocess, sys, tempfile, math

HERE = os.path.dirname(os.path.abspath(__file__))
PROJECT = os.path.abspath(os.path.join(HERE, "..", ".."))
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
from eval_set import DEFAULT_TESTSET  # noqa: E402  评测集：环境变量 ZTYPE_EVAL_SET


def build(tmp):
    src = PROJECT + "/src"
    lib = os.path.join(tmp, "libquiet_neural.dylib")
    subprocess.run(["xcrun", "clang", "-fobjc-arc", "-dynamiclib", "-O2", "-fvisibility=hidden", "-w", "-mmacosx-version-min=13.0",
                    src + "/neural/QTNeuralModel.c", src + "/neural/QTNeuralLua.m", src + "/neural/QTDecoder.cpp", "-L" + PROJECT + "/engine/lib", "-lrime-lua", "-lrime", "-lrime-octagram", "-lc++",
                    "-framework", "Foundation", "-framework", "Accelerate", "-install_name", "@rpath/libquiet_neural.dylib",
                    "-o", lib], check=True)
    exe = os.path.join(tmp, "neural_driver")
    subprocess.run(["xcrun", "clang", "-fobjc-arc", "-fmodules", "-fmodules-cache-path=" + os.path.join(tmp, "mc"), "-w",
                    "-mmacosx-version-min=13.0", "-I" + PROJECT + "/engine/include", "-I" + src, os.path.join(HERE, "neural_driver.m")] +
                   [os.path.join(src, n) for n in ("QTRimeEngine.m", "QTUserDictionary.m", "QTSelectionMemory.m", "QTGlossary.m",
                                                   "QTFragmentLearning.m", "QTPasteLearning.m", "QTPinyinReading.m", "QTPreferences.m")] +
                   ["-L" + PROJECT + "/engine/lib", "-lrime", "-Wl,-needed-lrime-lua", "-Wl,-needed-lrime-octagram",
                    "-Wl,-rpath," + PROJECT + "/engine/lib", "-framework", "Cocoa", "-framework", "Security", "-o", exe], check=True)
    return exe, lib


def clip_context(rows, chars):
    """#77：上文只留最后 chars 个字（None = 原样）。"""
    if chars is None: return rows
    return [dict(r, context=(r.get("context") or "")[-chars:] if chars > 0 else "") for r in rows]


def model_dir(tmp, context_chars):
    """#77：复制一份模型目录（大文件用符号链接），只改 context_chars。None = 用随包的。"""
    if not context_chars: return ""
    src = os.path.join(PROJECT, "engine", "share", "quiet_neural")
    dst = os.path.join(tmp, f"model-{context_chars}")
    os.makedirs(dst, exist_ok=True)
    for name in os.listdir(src):
        if name != "model.json": os.symlink(os.path.join(src, name), os.path.join(dst, name))
    config = json.load(open(os.path.join(src, "model.json"), encoding="utf-8"))
    config["context_chars"] = context_chars
    json.dump(config, open(os.path.join(dst, "model.json"), "w", encoding="utf-8"))
    return dst


def run(exe, lib, share, profile, mode, rows, model=""):
    proc = subprocess.Popen([exe, share, profile, mode, lib, model, "first"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                            stderr=subprocess.DEVNULL, text=True, encoding="utf-8")
    out = []
    for row in rows:
        ctx = (row.get("context") or "").replace("\t", " ").replace("\n", " ")
        proc.stdin.write(ctx + "\t" + row["input"] + "\n"); proc.stdin.flush()
        inp, first, reason, ms = proc.stdout.readline().rstrip("\n").split("\t")
        assert inp == row["input"], (inp, row["input"])
        out.append((first, reason, float(ms)))
    proc.stdin.close(); proc.wait()
    return out


def mcnemar(b, c):
    n = b + c
    if n == 0: return 1.0
    k = min(b, c)
    return min(1.0, 2 * sum(math.comb(n, i) for i in range(k + 1)) / 2 ** n)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--testset", default=DEFAULT_TESTSET)
    ap.add_argument("--share", default=PROJECT + "/engine/share")
    ap.add_argument("--out", default=None)
    ap.add_argument("--limit", type=int, default=0)
    ap.add_argument("--max-broken-rate", type=float, default=0.01)
    ap.add_argument("--context-chars", type=int, default=None)
    ap.add_argument("--model-context-chars", type=int, default=0)
    a = ap.parse_args()
    rows = [json.loads(l) for l in open(a.testset, encoding="utf-8")]
    rows = [r for r in rows if r["input"].isascii() and r["input"].isalpha()]
    if a.limit: rows = rows[: a.limit]
    rows = clip_context(rows, a.context_chars)
    tmp = tempfile.mkdtemp(prefix="neural-eval-")
    try:
        main_with(a, rows, tmp)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def main_with(a, rows, tmp):
    exe, lib = build(tmp)
    model = model_dir(tmp, a.model_context_chars)
    off = run(exe, lib, a.share, os.path.join(tmp, "profile-off"), "off", rows, model)
    on = run(exe, lib, a.share, os.path.join(tmp, "profile-on"), "on", rows, model)
    base = [o[0] == r["gold"] for o, r in zip(off, rows)]
    new = [o[0] == r["gold"] for o, r in zip(on, rows)]
    fixed = [i for i in range(len(rows)) if new[i] and not base[i]]
    broken = [i for i in range(len(rows)) if base[i] and not new[i]]
    changed = sum(1 for x, y in zip(off, on) if x[0] != y[0])
    reasons = {}
    for o in on:
        key = o[1].split(" ")[0] if o[1] else "-"
        reasons[key] = reasons.get(key, 0) + 1
    def half(h):
        idx = [i for i in range(len(rows)) if i % 2 == h]
        f = sum(1 for i in fixed if i % 2 == h); b = sum(1 for i in broken if i % 2 == h)
        return dict(n=len(idx), base=sum(base[i] for i in idx), fixed=f, broken=b)
    groups = {}
    for i, r in enumerate(rows):
        g = groups.setdefault(r["group"], dict(n=0, base=0, new=0, fixed=0, broken=0))
        g["n"] += 1; g["base"] += base[i]; g["new"] += new[i]; g["fixed"] += i in fixed; g["broken"] += i in broken
    summary = dict(context_chars=a.context_chars, model_context_chars=a.model_context_chars or None, sentences=len(rows), base_top1=sum(base), base_rate=round(sum(base) / len(rows), 4),
                   new_top1=sum(new), new_rate=round(sum(new) / len(rows), 4), changed_first=changed,
                   fixed=len(fixed), broken=len(broken), net=len(fixed) - len(broken),
                   broken_rate=round(len(broken) / max(1, sum(base)), 4), mcnemar_p=mcnemar(len(fixed), len(broken)),
                   even_half=half(0), odd_half=half(1), reasons=reasons, groups=groups)
    print(json.dumps(summary, ensure_ascii=False))
    for tag, lst in (("改坏", broken), ("改对", fixed[:20])):
        for i in lst:
            print(f"{tag}\t{rows[i]['id']}\t{rows[i]['input']}\t金标准 {rows[i]['gold']}\t原 {off[i][0]}\t新 {on[i][0]}\t{on[i][1]}")
    if a.out:
        with open(a.out, "w", encoding="utf-8") as f:
            for r, x, y in zip(rows, off, on):
                f.write(f"{r['id']}\t{r['input']}\t{r['gold']}\t{x[0]}\t{y[0]}\t{y[1]}\n")
    ok = summary["broken_rate"] <= a.max_broken_rate and summary["net"] > 0
    print("neural rerank eval:", "PASS" if ok else "FAIL")
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
