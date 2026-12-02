#!/usr/bin/env python3
"""#94 用户学习回放：照评测集的顺序「打一段 → 看首选 → 选标准答案上屏（引擎学习 + 宿主记录）→ 时钟走 N 分钟」，
新规则（#94 热度）和旧规则（宿主属性 quiet_ranking_off=94 = #48 选够 3 次）各跑一遍，比「打的时候首选就是标准答案」的比例。

片段 = decoder_eval.py phrase 的两三字词片段（带上文），按句子顺序回放；每 --jobs 份各是一个独立用户（各自的 profile）。
用法（仓库根目录）：python3 tools/learned-heat-eval/replay.py [--limit 6000] [--jobs 6] [--minutes 2] [--out 明细.tsv]
临时目录（learned-heat-replay-*）用完就删。
"""
import argparse, os, shutil, subprocess, sys, tempfile, threading
HERE = os.path.dirname(os.path.abspath(__file__))
PROJECT = os.path.abspath(os.path.join(HERE, "..", ".."))
sys.path.insert(0, HERE)
sys.path.insert(0, os.path.join(PROJECT, "tools", "decoder-eval"))
import heat_engine  # noqa: E402
import decoder_eval  # noqa: E402


def run(engine, tmp, rows, idxs, props, minutes, result, key):
    exe, share, template = engine
    profile = tempfile.mkdtemp(prefix="p-", dir=tmp)
    os.rmdir(profile)
    subprocess.run(["cp", "-cR", template, profile], check=True)
    try:
        proc = subprocess.Popen([exe, share, profile, "1"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                text=True, encoding="utf-8")
        for name, value in props:
            proc.stdin.write(f"o {name} {value}\n")
        for i in idxs:
            r = rows[i]
            ctx = (r.get("context") or "").replace(" ", "").replace("\t", "")[-16:]
            proc.stdin.write(f"q {r['input']} {ctx}\n".rstrip() + "\n"); proc.stdin.flush()
            line = proc.stdout.readline().rstrip("\n")
            first = line.split("\t", 1)[1].split(" ")[0] if "\t" in line else ""
            proc.stdin.write(f"s {r['input']} {r['gold']}\nT {minutes / 1440:.8f}\n"); proc.stdin.flush()
            proc.stdout.readline()
            result[key][i] = first
        proc.stdin.close(); proc.wait()
    finally:
        shutil.rmtree(profile, ignore_errors=True)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--testset", default=decoder_eval.DEFAULT_TESTSET)
    ap.add_argument("--share", default=PROJECT + "/engine/share")
    ap.add_argument("--limit", type=int, default=6000)
    ap.add_argument("--jobs", type=int, default=6)
    ap.add_argument("--minutes", type=float, default=2.0)
    ap.add_argument("--out", default=None)
    a = ap.parse_args()
    rows = decoder_eval.phrase_rows(a)
    if a.limit: rows = rows[: a.limit]
    tmp = tempfile.mkdtemp(prefix="learned-heat-replay-")
    try:
        engine = heat_engine.build(tmp)
        groups = {}
        for i, r in enumerate(rows): groups.setdefault(r["sent"] % a.jobs, []).append(i)
        result = {"old": [None] * len(rows), "new": [None] * len(rows)}
        for key, props in (("old", [("quiet_ranking_off", "94")]), ("new", [])):
            threads = [threading.Thread(target=run, args=(engine, tmp, rows, idxs, props, a.minutes, result, key)) for idxs in groups.values()]
            for t in threads: t.start()
            for t in threads: t.join()
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    old, new = result["old"], result["new"]
    n = len(rows)
    base = sum(old[i] == rows[i]["gold"] for i in range(n))
    got = sum(new[i] == rows[i]["gold"] for i in range(n))
    fixed = [i for i in range(n) if new[i] == rows[i]["gold"] and old[i] != rows[i]["gold"]]
    broken = [i for i in range(n) if old[i] == rows[i]["gold"] and new[i] != rows[i]["gold"]]
    print(f"回放 {n} 段（{a.jobs} 个用户，每段后时钟走 {a.minutes:g} 分钟）")
    print(f"首选命中：旧（#48）{base} = {100 * base / n:.2f}%  新（#94）{got} = {100 * got / n:.2f}%  改对 {len(fixed)}  改坏 {len(broken)}")
    for i in broken[:60]:
        print(f"改坏\t{rows[i]['input']}\t上文「{rows[i]['context'][-8:]}」\t金标准 {rows[i]['gold']}\t旧 {old[i]}\t新 {new[i]}")
    for i in fixed[:20]:
        print(f"改对\t{rows[i]['input']}\t上文「{rows[i]['context'][-8:]}」\t金标准 {rows[i]['gold']}\t旧 {old[i]}\t新 {new[i]}")
    if a.out:
        with open(a.out, "w", encoding="utf-8") as f:
            for i, r in enumerate(rows): f.write(f"{r['input']}\t{r['gold']}\t{old[i]}\t{new[i]}\t{r['context'][-16:]}\n")


if __name__ == "__main__":
    main()
