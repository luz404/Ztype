#!/usr/bin/env python3
"""#81 整句多路解码（第一阶段）的真引擎评测：神经开着，解码器关 / 开各跑一遍，比首选。

基线 = 同一个引擎、同一份 share、quiet_decoder=off + quiet_phrase_context=off（就是 integrate/0.18.0 的做法：
#59 神经重排照常）；新 = 两项都开。都带上文。
用法（仓库根目录）：
  decoder_eval.py sentence [--limit N]      整句（3385 句），按音节数分桶，奇偶两半
  decoder_eval.py prefix   [--limit N]      逐字母前缀（92,917 个，算法同 tools/segmentation-eval/prefix_eval.py）
  decoder_eval.py phrase   [--limit N]      两三字词片段：每句按金标准逐字切出 2 / 3 字片段，上文 = 这句的上文 + 片段前的字
  decoder_eval.py user                      用户坏例（tools/decoder-proto/user_cases.jsonl + user_context_cases.jsonl）
  通用：--props-on "quiet_decoder_tau=6;…" 只加给「新」那一遍；--jobs 并行进程数（默认 6）；--out 明细 tsv
不合格（改坏率 > --max-broken-rate 或净提升 ≤ 0）退出码 1。改坏率两种口径都报：改坏 / 总数、改坏 / 基线对的。
临时目录（neural-eval-decoder-*）用完就删。
"""
import argparse, json, os, shutil, subprocess, sys, tempfile, threading
HERE = os.path.dirname(os.path.abspath(__file__))
PROJECT = os.path.abspath(os.path.join(HERE, "..", ".."))
sys.path.insert(0, os.path.join(PROJECT, "tools", "neural-eval"))
sys.path.insert(0, os.path.join(PROJECT, "tools", "segmentation-eval"))
import rerank_eval  # noqa: E402
import prefix_eval  # noqa: E402

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
from eval_set import DEFAULT_TESTSET  # noqa: E402  评测集：环境变量 ZTYPE_EVAL_SET
BUCKETS = [(1, 4), (5, 6), (7, 8), (9, 10), (11, 12), (13, 14), (15, 99)]
OFF = "quiet_decoder=off;quiet_phrase_context=off"


def bucket(n):
    for lo, hi in BUCKETS:
        if lo <= n <= hi: return f"{lo}-{hi}" if hi < 99 else f"{lo}+"
    return "?"


def load_testset(path):
    rows = [json.loads(l) for l in open(path, encoding="utf-8")]
    return [r for r in rows if r["input"].isascii() and r["input"].isalpha()]


def sentence_rows(a):
    rows = load_testset(a.testset)
    for i, r in enumerate(rows):
        r["sent"] = i; r["bucket"] = bucket(r.get("syllables") or len(r["gold"]))
    return rows


def prefix_rows(a):
    readings, syllables = prefix_eval.load_readings(a.share)
    out = []
    for i, row in enumerate(load_testset(a.testset)):
        starts = prefix_eval.align(row["input"], row["gold"], readings, syllables)
        if starts is None: continue
        inp = row["input"]
        for k in range(1, len(inp) + 1):
            touched = sum(1 for s in starts if s < k)
            out.append(dict(input=inp[:k], gold=row["gold"][:touched], context=row.get("context") or "", sent=i,
                            bucket=bucket(row.get("syllables") or len(row["gold"])), last=k == len(inp)))
    return out


def phrase_rows(a):
    readings, syllables = prefix_eval.load_readings(a.share)
    out = []
    for i, row in enumerate(load_testset(a.testset)):
        gold, inp = row["gold"], row["input"]
        starts = prefix_eval.align(inp, gold, readings, syllables)
        if starts is None: continue
        bounds = starts + [len(inp)]
        for j in range(len(gold)):
            for k in (2, 3):
                if j + k > len(gold): continue
                ctx = ((row.get("context") or "") + gold[:j])[-64:]
                out.append(dict(input=inp[bounds[j]:bounds[j + k]], gold=gold[j:j + k], context=ctx, sent=i, bucket=f"{k}字",
                                has_context=bool(ctx.strip())))
    return out


def user_rows(a):
    out = []
    for name in ("user_cases.jsonl", "user_context_cases.jsonl"):
        path = os.path.join(PROJECT, "tools", "decoder-proto", name)
        if not os.path.exists(path):  # 用户坏例含个人输入，公开版不带；没有就跳过
            continue
        for i, line in enumerate(open(path, encoding="utf-8")):
            r = json.loads(line)
            out.append(dict(input=r["input"], gold=r["gold"], context=r.get("context") or "", sent=i, bucket=name.split(".")[0]))
    return out


def run_driver(exe, lib, share, profile, props, rows, jobs):
    """rows 按句子分成 jobs 份并行跑（每份一个进程、一个 profile），返回 [(首选, 原因)]。"""
    groups = {}
    for idx, r in enumerate(rows):
        groups.setdefault(r["sent"] % jobs, []).append(idx)
    result = [None] * len(rows)

    def work(part, idxs):
        env = dict(os.environ, QT_PROPS=props)
        proc = subprocess.Popen([exe, share, f"{profile}-{part}", "on", lib, "", "first"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                stderr=subprocess.DEVNULL, text=True, encoding="utf-8", env=env)
        for idx in idxs:
            r = rows[idx]
            ctx = (r.get("context") or "").replace("\t", " ").replace("\n", " ")
            proc.stdin.write(ctx + "\t" + r["input"] + "\n"); proc.stdin.flush()
            inp, first, reason, _ms = proc.stdout.readline().rstrip("\n").split("\t")
            assert inp == r["input"], (inp, r["input"])
            result[idx] = (first, reason)
        proc.stdin.close(); proc.wait()

    threads = [threading.Thread(target=work, args=(p, idxs)) for p, idxs in groups.items()]
    for t in threads: t.start()
    for t in threads: t.join()
    return result


def stats(rows, off, on, idxs):
    n = len(idxs)
    base = sum(off[i][0] == rows[i]["gold"] for i in idxs)
    new = sum(on[i][0] == rows[i]["gold"] for i in idxs)
    fixed = sum(on[i][0] == rows[i]["gold"] and off[i][0] != rows[i]["gold"] for i in idxs)
    broken = sum(off[i][0] == rows[i]["gold"] and on[i][0] != rows[i]["gold"] for i in idxs)
    changed = sum(off[i][0] != on[i][0] for i in idxs)
    return dict(n=n, base=base, new=new, base_rate=round(base / max(1, n), 4), new_rate=round(new / max(1, n), 4), fixed=fixed,
                broken=broken, net=fixed - broken, changed=changed, broken_rate=round(broken / max(1, n), 5),
                broken_rate_of_base=round(broken / max(1, base), 5))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("mode", choices=["sentence", "prefix", "phrase", "user"])
    ap.add_argument("--testset", default=DEFAULT_TESTSET)
    ap.add_argument("--share", default=PROJECT + "/engine/share")
    ap.add_argument("--limit", type=int, default=0)
    ap.add_argument("--jobs", type=int, default=6)
    ap.add_argument("--props-on", default="")
    ap.add_argument("--props-off", default=OFF)
    ap.add_argument("--out", default=None)
    ap.add_argument("--max-broken-rate", type=float, default=0.01)
    a = ap.parse_args()
    rows = {"sentence": sentence_rows, "prefix": prefix_rows, "phrase": phrase_rows, "user": user_rows}[a.mode](a)
    if a.limit: rows = rows[: a.limit]
    tmp = tempfile.mkdtemp(prefix="neural-eval-decoder-")
    try:
        exe, lib = rerank_eval.build(tmp)
        jobs = 1 if a.mode == "user" else a.jobs
        off = run_driver(exe, lib, a.share, os.path.join(tmp, "p-off"), a.props_off, rows, jobs)
        on = run_driver(exe, lib, a.share, os.path.join(tmp, "p-on"), a.props_on, rows, jobs)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    allidx = list(range(len(rows)))
    summary = dict(mode=a.mode, props_on=a.props_on, all=stats(rows, off, on, allidx),
                   even=stats(rows, off, on, [i for i in allidx if rows[i]["sent"] % 2 == 0]),
                   odd=stats(rows, off, on, [i for i in allidx if rows[i]["sent"] % 2 == 1]))
    keys = sorted({r["bucket"] for r in rows}, key=lambda k: (len(k), k))
    summary["buckets"] = {k: stats(rows, off, on, [i for i in allidx if rows[i]["bucket"] == k]) for k in keys}
    if a.mode == "prefix":
        summary["whole_sentences"] = stats(rows, off, on, [i for i in allidx if rows[i]["last"]])
    if a.mode == "phrase":
        summary["with_context"] = stats(rows, off, on, [i for i in allidx if rows[i]["has_context"]])
        fired = [i for i in allidx if on[i][1].startswith("phrase")]
        summary["phrase_gate_fired"] = stats(rows, off, on, fired)
    reasons = {}
    for o in on:
        tail = o[1].split("| dec ")[1].split(" ")[0] if "| dec " in o[1] else ""
        key = (o[1].split(" ")[0] if o[1] else "-") + ("|dec " + tail if tail else "")
        reasons[key] = reasons.get(key, 0) + 1
    summary["reasons"] = dict(sorted(reasons.items(), key=lambda kv: -kv[1]))
    print(json.dumps(summary, ensure_ascii=False, indent=1))
    print("| 分桶 | 数 | 基线首选 | 新首选 | 改对 | 改坏 |\n|---|---|---|---|---|---|")
    for k in keys + ["全部"]:
        s = summary["buckets"][k] if k != "全部" else summary["all"]
        print(f"| {k} | {s['n']} | {100 * s['base_rate']:.2f}% | {100 * s['new_rate']:.2f}% | {s['fixed']} | {s['broken']} |")
    shown = 0
    for i in allidx:
        if off[i][0] == rows[i]["gold"] and on[i][0] != rows[i]["gold"] and shown < 40:
            print(f"改坏\t{rows[i]['input']}\t{rows[i]['gold']}\t原 {off[i][0]}\t新 {on[i][0]}\t{on[i][1]}"); shown += 1
    shown = 0
    for i in allidx:
        if on[i][0] == rows[i]["gold"] and off[i][0] != rows[i]["gold"] and shown < 20:
            print(f"改对\t{rows[i]['input']}\t{rows[i]['gold']}\t原 {off[i][0]}\t新 {on[i][0]}\t{on[i][1]}"); shown += 1
    if a.mode == "user":
        for i in allidx:
            print(f"用户\t{rows[i]['input']}\t上文「{rows[i]['context']}」\t金标准 {rows[i]['gold']}\t原 {off[i][0]}\t新 {on[i][0]}\t{on[i][1]}")
    if a.out:
        with open(a.out, "w", encoding="utf-8") as f:
            for r, x, y in zip(rows, off, on):
                f.write(f"{r['input']}\t{r['gold']}\t{x[0]}\t{y[0]}\t{y[1]}\t{r.get('context', '')}\n")
    s = summary["all"]
    ok = s["broken_rate_of_base"] <= a.max_broken_rate and s["net"] > 0 if a.mode != "user" else True
    print(f"decoder eval ({a.mode}):", "PASS" if ok else "FAIL")
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
