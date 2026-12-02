#!/usr/bin/env python3
"""#62 #63 纠错评测：正确输入的误纠率 + 「打错」输入的纠错召回率。

两套输入，都来自评测集（环境变量 ZTYPE_EVAL_SET，只读）：
  1. 正确输入：和 #60 前缀评测完全相同的 92,917 个逐字母前缀（tools/segmentation-eval/prefix_eval.py
     的 build_cases）。看首选对不对（改对 / 改坏，和 prefix_eval compare 同一口径），以及首选 / 首屏
     有没有键盘纠错候选（误纠）。
  2. 打错输入：每句、每类错误各造一条「带一处错」的输入，固定随机种子（--seed，默认 63），可复现。
     四类错误和 scripts/generate_pinyin_corrections.py 的四类一样：
       neighbor 同一行左右邻键替换一个字母；swap 音节内相邻两个不同字母互换；
       repeat 某个字母多按一次；omit 漏掉一个非首字母。
     错误只落在一个音节里（每音节最多一处错，整条输入也只有一处）。两种长度：
       full  整句；short 句首 2–4 个音节（随机，种子固定），≤3 字的短词正是 #62 守门管的范围。
     看标准答案在不在首选 / 首屏（9 个）。错拼后的串本身也可能是合法拼音（标准答案就难对），
     照样算进去：这是真实打错的样子；另外单独报一份「错串不是合法拼音」的子集。

纠错候选的认法：#44 quiet_correction_hint 在 comment 里写的宿主标记（flags a / ac = 键盘纠错，
- = 读音纠偏）。驱动 corr_driver.m 把首屏每个候选标成 k / p / -。

用法：
  typo_eval.py run --out new.tsv [--share engine/share | --baseline-ref <提交>] [--limit N]
  typo_eval.py report base.tsv new.tsv [--max-broken-rate 0.01]   两边对比，不合格退出码 1
  typo_eval.py cases --out cases.tsv                              只生成打错输入（检查复现）
"""
import argparse
import json
import os
import random
import re
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
PROJECT = os.path.abspath(os.path.join(HERE, "..", ".."))
sys.path.insert(0, os.path.join(PROJECT, "tools", "segmentation-eval"))
import prefix_eval  # noqa: E402

TYPES = ("neighbor", "swap", "repeat", "omit")
PAGE = 9
ROWS = ("qwertyuiop", "asdfghjkl", "zxcvbnm")
NEIGHBORS = {}
for _row in ROWS:
    for _i, _c in enumerate(_row):
        NEIGHBORS[_c] = _row[max(0, _i - 1):_i] + _row[_i + 1:_i + 2]


def edits(syllable, kind):
    """一个音节里某一类错误的所有可能结果（去掉和原音节相同的）。"""
    out = []
    n = len(syllable)
    if kind == "neighbor":
        for i, c in enumerate(syllable):
            out += [syllable[:i] + x + syllable[i + 1:] for x in NEIGHBORS.get(c, "")]
    elif kind == "swap":
        out = [syllable[:i] + syllable[i + 1] + syllable[i] + syllable[i + 2:]
               for i in range(n - 1) if syllable[i] != syllable[i + 1]]
    elif kind == "repeat":
        out = [syllable[:i] + syllable[i] + syllable[i:] for i in range(n)]
    elif kind == "omit":
        out = [syllable[:i] + syllable[i + 1:] for i in range(1, n)]
    return sorted(set(x for x in out if x != syllable))


def valid_pinyin(text, syllables):
    reach = {0}
    for i in range(len(text)):
        if i in reach:
            for j in range(i + 1, min(len(text), i + 6) + 1):
                if text[i:j] in syllables:
                    reach.add(j)
    return len(text) in reach


def build_typo_cases(testset, share, seed):
    readings, syllables = prefix_eval.load_readings(share)
    rng = random.Random(seed)
    cases = []  # (set, kind, input, gold, typo_is_valid_pinyin)
    with open(testset, encoding="utf-8") as f:
        for line in f:
            row = json.loads(line)
            inp, gold = row["input"], row["gold"]
            if not inp.isalpha() or not inp.isascii():
                continue
            starts = prefix_eval.align(inp, gold, readings, syllables)
            if starts is None:
                continue
            bounds = starts + [len(inp)]
            pieces = [inp[bounds[i]:bounds[i + 1]] for i in range(len(starts))]
            k = min(len(pieces), rng.randint(2, 4))
            for name, count in (("full", len(pieces)), ("short", k)):
                for kind in TYPES:
                    choices = [(i, e) for i in range(count) if len(pieces[i]) >= 2 for e in edits(pieces[i], kind)]
                    if not choices:
                        continue
                    i, typo = rng.choice(choices)
                    text = "".join(pieces[:i]) + typo + "".join(pieces[i + 1:count])
                    cases.append((name, kind, text, gold[:count], int(valid_pinyin(text, syllables))))
                clean = "".join(pieces[:count])
                cases.append((name, "clean", clean, gold[:count], 1))
    return cases


def build_driver(out_dir):
    exe = os.path.join(out_dir, "corr_driver")
    src = PROJECT + "/src"
    cmd = ["xcrun", "clang", "-fobjc-arc", "-fmodules", "-fmodules-cache-path=" + os.path.join(out_dir, "mc"), "-w",
           "-mmacosx-version-min=13.0", "-I" + PROJECT + "/engine/include", "-I" + src,
           os.path.join(HERE, "corr_driver.m")] + [os.path.join(src, n) for n in (
               "QTRimeEngine.m", "QTUserDictionary.m", "QTSelectionMemory.m", "QTGlossary.m", "QTFragmentLearning.m",
               "QTPasteLearning.m", "QTPinyinReading.m", "QTPreferences.m")] + [
           "-L" + PROJECT + "/engine/lib", "-lrime", "-Wl,-needed-lrime-lua", "-Wl,-needed-lrime-octagram",
           "-Wl,-rpath," + PROJECT + "/engine/lib", "-framework", "Cocoa", "-framework", "Security", "-o", exe]
    subprocess.run(cmd, check=True)
    return exe


def cmd_cases(args):
    share = args.share
    cases = build_typo_cases(args.testset, share, args.seed)
    with open(args.out, "w", encoding="utf-8") as out:
        for c in cases:
            out.write("\t".join(map(str, c)) + "\n")
    print(len(cases))


def cmd_run(args):
    tmp = tempfile.mkdtemp(prefix="corr-eval-")
    share = args.share
    if args.baseline_ref:
        share = prefix_eval.baseline_share(args.baseline_ref, tmp)
    # 用当前仓库的字表造输入，基线和改后输入完全一样。
    prefixes, _ = prefix_eval.build_cases(args.testset, args.share if not args.baseline_ref else share)
    rows = [("prefix", "clean", p, g, 1) for p, g in prefixes]
    rows += build_typo_cases(args.testset, share, args.seed)
    if args.limit:
        rows = rows[: args.limit]
    exe = build_driver(tmp)
    proc = subprocess.Popen([exe, share, os.path.join(tmp, "profile")], stdin=subprocess.PIPE,
                            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, encoding="utf-8")
    with open(args.out, "w", encoding="utf-8") as out:
        for name, kind, text, gold, valid in rows:
            proc.stdin.write(text + "\n")
            proc.stdin.flush()
            got, ms, page, detail = proc.stdout.readline().rstrip("\n").split("\t")
            assert got == text, (got, text)
            out.write(f"{name}\t{kind}\t{text}\t{gold}\t{valid}\t{ms}\t{page}\t{detail}\n")
    proc.stdin.close()
    proc.wait()
    print(json.dumps({"share": share, "rows": len(rows), "out": args.out}, ensure_ascii=False))


def read(path):
    rows = []
    with open(path, encoding="utf-8") as f:
        for line in f:
            name, kind, text, gold, valid, ms, page, *detail = line.rstrip("\n").split("\t")
            cands = [(c[0], c[1:]) for c in page.split("\x1f")] if page else []
            rows.append({"set": name, "kind": kind, "input": text, "gold": gold, "valid": valid == "1",
                         "ms": float(ms), "cands": cands, "detail": detail[0] if detail else ""})
    return rows


def first(row):
    return row["cands"][0][1] if row["cands"] else ""


def stats(rows):
    """一组行的指标。"""
    n = len(rows)
    if not n:
        return {}
    top1 = sum(first(r) == r["gold"] for r in rows)
    page = sum(any(t == r["gold"] for _, t in r["cands"]) for r in rows)
    k_first = sum(bool(r["cands"]) and r["cands"][0][0] == "k" for r in rows)
    k_first_wrong = sum(bool(r["cands"]) and r["cands"][0][0] == "k" and first(r) != r["gold"] for r in rows)
    k_page = sum(sum(f == "k" for f, _ in r["cands"]) for r in rows)
    k_any = sum(any(f == "k" for f, _ in r["cands"]) for r in rows)
    return {"n": n, "top1": top1, "top1_rate": round(top1 / n, 4), "page": page, "page_rate": round(page / n, 4),
            "k_first": k_first, "k_first_wrong": k_first_wrong, "k_first_wrong_rate": round(k_first_wrong / n, 5),
            "k_any_page": k_any, "k_per_page": round(k_page / n, 4)}


def p95(values):
    values = sorted(values)
    return values[int(len(values) * 0.95)] if values else 0


def cmd_report(args):
    base, new = read(args.base), read(args.new)
    assert len(base) == len(new) and all(a["input"] == b["input"] for a, b in zip(base, new)), "输入不一致"
    result = {}
    # 1. 正确输入（前缀）：改对 / 改坏 + 误纠。
    pb = [r for r in base if r["set"] == "prefix"]
    pn = [r for r in new if r["set"] == "prefix"]
    fixed = [(b, n) for b, n in zip(pb, pn) if first(b) != b["gold"] and first(n) == n["gold"]]
    broken = [(b, n) for b, n in zip(pb, pn) if first(b) == b["gold"] and first(n) != n["gold"]]
    total = len(pb)
    result["prefix"] = {"prefixes": total, "base": stats(pb), "new": stats(pn),
                        "changed_first": sum(first(b) != first(n) for b, n in zip(pb, pn)),
                        "fixed": len(fixed), "broken": len(broken), "net": len(fixed) - len(broken),
                        "broken_rate": round(len(broken) / total, 5) if total else 0}
    # 2. 打错输入：每类、每种长度。
    typo = {}
    for name in ("short", "full"):
        for kind in ("clean",) + TYPES:
            for subset in ("all", "invalid"):
                sel = [i for i, r in enumerate(base) if r["set"] == name and r["kind"] == kind and
                       (subset == "all" or not r["valid"])]
                if not sel or (kind == "clean" and subset == "invalid"):
                    continue
                typo[f"{name}/{kind}/{subset}"] = {"base": stats([base[i] for i in sel]),
                                                   "new": stats([new[i] for i in sel])}
    result["typo"] = typo
    result["ms_p95"] = {"base": p95([r["ms"] for r in base]), "new": p95([r["ms"] for r in new])}
    print(json.dumps(result, ensure_ascii=False, indent=1))
    print("--- 表：打错输入（首选 / 首屏命中，基线 → 改后） ---")
    for key, v in typo.items():
        b, n = v["base"], v["new"]
        print(f"{key:24s} n={b['n']:5d}  首选 {b['top1_rate']:.2%} → {n['top1_rate']:.2%}"
              f"  首屏 {b['page_rate']:.2%} → {n['page_rate']:.2%}"
              f"  首选是纠错 {b['k_first']} → {n['k_first']}  首屏纠错/条 {b['k_per_page']} → {n['k_per_page']}")
    pr = result["prefix"]
    print("--- 正确输入（前缀） ---")
    print(f"首选命中 {pr['base']['top1']} → {pr['new']['top1']}，改对 {pr['fixed']}，改坏 {pr['broken']}，"
          f"净 {pr['net']}，改坏率 {pr['broken_rate']:.3%}")
    print(f"误纠（首选是纠错且不对） {pr['base']['k_first_wrong']} → {pr['new']['k_first_wrong']}；"
          f"首选是纠错 {pr['base']['k_first']} → {pr['new']['k_first']}；"
          f"首屏有纠错 {pr['base']['k_any_page']} → {pr['new']['k_any_page']}；"
          f"首屏纠错/条 {pr['base']['k_per_page']} → {pr['new']['k_per_page']}")
    for title, rows in (("改对", fixed), ("改坏", broken)):
        print(f"--- 前缀{title} 前 {args.show} 条 ---")
        for b, n in rows[: args.show]:
            print(f"{b['input']}\t标准 {b['gold']}\t改前 {first(b)}\t改后 {first(n)}")
    ok = pr["broken_rate"] <= args.max_broken_rate and pr["new"]["k_first_wrong"] < pr["base"]["k_first_wrong"]
    print("合格（改坏率、误纠率）" if ok else "不合格（改坏率或误纠率）")
    return 0 if ok else 1


def main():
    p = argparse.ArgumentParser()
    sub = p.add_subparsers(dest="cmd", required=True)
    r = sub.add_parser("run")
    r.add_argument("--out", required=True)
    r.add_argument("--share", default=os.path.join(PROJECT, "engine", "share"))
    r.add_argument("--baseline-ref")
    r.add_argument("--testset", default=prefix_eval.DEFAULT_TESTSET)
    r.add_argument("--seed", type=int, default=63)
    r.add_argument("--limit", type=int, default=0)
    c = sub.add_parser("cases")
    c.add_argument("--out", required=True)
    c.add_argument("--share", default=os.path.join(PROJECT, "engine", "share"))
    c.add_argument("--testset", default=prefix_eval.DEFAULT_TESTSET)
    c.add_argument("--seed", type=int, default=63)
    rp = sub.add_parser("report")
    rp.add_argument("base")
    rp.add_argument("new")
    rp.add_argument("--show", type=int, default=20)
    rp.add_argument("--max-broken-rate", type=float, default=0.01)
    args = p.parse_args()
    if args.cmd == "run":
        cmd_run(args)
        return 0
    if args.cmd == "cases":
        cmd_cases(args)
        return 0
    return cmd_report(args)


if __name__ == "__main__":
    sys.exit(main())
