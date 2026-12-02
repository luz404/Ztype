#!/usr/bin/env python3
"""#60 逐字母前缀评测：打字中途每个前缀的首选对不对。

对评测集每句（input/gold），按字母逐个截前缀。标准答案 = 前缀碰到的所有音节对应的汉字：
已打全的音节 + 末尾没打完的音节（按真实的下一个字算）。末尾正好打完一个音节就到那个字为止；
末尾能被看成完整音节的歧义情况（例：zhuajin|gei 截在 zhuajing）也按真实下一个字算（抓紧给）。

用法：
  prefix_eval.py run   --out new.tsv  [--share engine/share]           跑当前引擎
  prefix_eval.py run   --out base.tsv --baseline-ref integrate/0.14.0  用某个提交的 lua/yaml 跑基线
  prefix_eval.py run   --out x.tsv --props quiet_ranking_off=64,67        给会话设宿主属性（逐项对照）
  prefix_eval.py compare base.tsv new.tsv [--max-broken-rate 0.01]     统计改对/改坏，不合格退出码 1
输出每行：前缀、标准、首选、首选对不对、标准在首屏第几位（0 = 不在首屏；#64 看首屏用）。
"""
import argparse
import json
import os
import shutil
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
PROJECT = os.path.abspath(os.path.join(HERE, "..", ".."))
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
from eval_set import DEFAULT_TESTSET  # noqa: E402  评测集：环境变量 ZTYPE_EVAL_SET


def norm(s):
    s = s.replace("ü", "v")
    if s[:1] in "jqxy" and s[1:2] == "v":
        s = s[0] + "u" + s[2:]
    if s in ("nue", "lue"):
        s = s[0] + "ve"
    return s


def load_readings(share):
    readings = {}
    path = os.path.join(share, "cn_dicts", "8105.dict.yaml")
    body = False
    with open(path, encoding="utf-8") as f:
        for line in f:
            line = line.rstrip("\n")
            if line == "...":
                body = True
                continue
            if not body or not line or line.startswith("#"):
                continue
            parts = line.split("\t")
            if len(parts) >= 2 and len(parts[0]) == 1:
                readings.setdefault(parts[0], set()).add(norm(parts[1]))
    syllables = set()
    for r in readings.values():
        syllables |= r
    return readings, syllables


def align(inp, gold, readings, syllables):
    """把 input 切成 len(gold) 段，第 i 段是 gold[i] 的一个读音。返回每段起点或 None。"""
    n = len(gold)

    def solve(allowed):
        # memo[(pos, i)] = 后面能不能切完
        memo = {}

        def go(pos, i):
            if i == n:
                return [] if pos == len(inp) else None
            key = (pos, i)
            if key in memo:
                return memo[key]
            result = None
            for end in range(min(len(inp), pos + 6), pos, -1):
                piece = norm(inp[pos:end])
                if piece in allowed(i):
                    rest = go(end, i + 1)
                    if rest is not None:
                        result = [pos] + rest
                        break
            memo[key] = result
            return result

        return go(0, 0)

    starts = solve(lambda i: readings.get(gold[i], ()))
    if starts is None:
        starts = solve(lambda i: syllables)
    return starts


def build_cases(testset, share):
    readings, syllables = load_readings(share)
    cases = []  # (prefix, gold_prefix)
    skipped = 0
    with open(testset, encoding="utf-8") as f:
        for line in f:
            row = json.loads(line)
            inp, gold = row["input"], row["gold"]
            if not inp.isalpha() or not inp.isascii():
                skipped += 1
                continue
            starts = align(inp, gold, readings, syllables)
            if starts is None:
                skipped += 1
                continue
            for k in range(1, len(inp) + 1):
                touched = sum(1 for s in starts if s < k)
                cases.append((inp[:k], gold[:touched]))
    return cases, skipped


def build_driver(out_dir):
    exe = os.path.join(out_dir, "seg_driver")
    src = PROJECT + "/src"
    cmd = ["xcrun", "clang", "-fobjc-arc", "-fmodules", "-fmodules-cache-path=" + os.path.join(out_dir, "mc"), "-w",
           "-mmacosx-version-min=13.0", "-I" + PROJECT + "/engine/include", "-I" + src,
           os.path.join(HERE, "seg_driver.m")] + [os.path.join(src, n) for n in (
               "QTRimeEngine.m", "QTUserDictionary.m", "QTSelectionMemory.m", "QTGlossary.m", "QTFragmentLearning.m",
               "QTPasteLearning.m", "QTPinyinReading.m", "QTPreferences.m")] + [
           "-L" + PROJECT + "/engine/lib", "-lrime", "-Wl,-needed-lrime-lua", "-Wl,-needed-lrime-octagram",
           "-Wl,-rpath," + PROJECT + "/engine/lib", "-framework", "Cocoa", "-framework", "Security", "-o", exe]
    subprocess.run(cmd, check=True)
    return exe


def baseline_share(ref, tmp):
    """engine/share 的 APFS 克隆，lua 和 yaml 换成 ref 提交里的版本。"""
    share = os.path.join(tmp, "share")
    subprocess.run(["cp", "-cR", os.path.join(PROJECT, "engine", "share"), share], check=True)
    shutil.rmtree(os.path.join(share, "build"), ignore_errors=True)
    files = subprocess.run(["git", "-C", PROJECT, "ls-tree", "-r", "--name-only", ref, "engine/share"],
                           check=True, capture_output=True, text=True).stdout.split()
    current = subprocess.run(["git", "-C", PROJECT, "ls-files", "engine/share"],
                             check=True, capture_output=True, text=True).stdout.split()
    for path in set(current) - set(files):
        target = os.path.join(share, os.path.relpath(path, "engine/share"))
        if os.path.exists(target):
            os.remove(target)
    for path in files:
        data = subprocess.run(["git", "-C", PROJECT, "show", f"{ref}:{path}"], check=True, capture_output=True).stdout
        target = os.path.join(share, os.path.relpath(path, "engine/share"))
        os.makedirs(os.path.dirname(target), exist_ok=True)
        with open(target, "wb") as f:
            f.write(data)
    return share


def cmd_run(args):
    tmp = tempfile.mkdtemp(prefix="seg-eval-")
    try:
        _cmd_run(args, tmp)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)  # #90 跑完删自己的临时目录（含失败）


def _cmd_run(args, tmp):
    share = args.share
    if args.baseline_ref:
        share = baseline_share(args.baseline_ref, tmp)
    cases, skipped = build_cases(args.testset, share)
    if args.limit:
        cases = cases[: args.limit]
    exe = build_driver(tmp)
    argv = [exe, share, os.path.join(tmp, "profile"), "first"] + ([args.props] if args.props else [])
    proc = subprocess.Popen(argv, stdin=subprocess.PIPE,
                            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, encoding="utf-8")
    hits = 0
    times = []
    with open(args.out, "w", encoding="utf-8") as out:
        for prefix, gold in cases:
            proc.stdin.write(prefix + "\n")
            proc.stdin.flush()
            got_prefix, first, ms, page = proc.stdout.readline().rstrip("\n").split("\t")
            assert got_prefix == prefix, (got_prefix, prefix)
            hit = int(first == gold)
            hits += hit
            page = page.split("\x1f")
            rank = page.index(gold) + 1 if gold in page else 0
            times.append(float(ms))
            out.write(f"{prefix}\t{gold}\t{first}\t{hit}\t{rank}\n")
    proc.stdin.close()
    proc.wait()
    times.sort()
    print(json.dumps({"share": share, "prefixes": len(cases), "skipped_sentences": skipped, "hits": hits,
                      "hit_rate": round(hits / len(cases), 4),
                      "set_input_p50_ms": times[len(times) // 2], "set_input_p95_ms": times[int(len(times) * 0.95)]},
                     ensure_ascii=False))


def read(path):
    rows = []
    with open(path, encoding="utf-8") as f:
        for line in f:
            cols = line.rstrip("\n").split("\t")
            prefix, gold, first, hit = cols[:4]
            rank = int(cols[4]) if len(cols) > 4 else -1
            rows.append((prefix, gold, first, hit == "1", rank))
    return rows


def cmd_compare(args):
    base, new = read(args.base), read(args.new)
    assert len(base) == len(new) and all(a[0] == b[0] for a, b in zip(base, new)), "前缀不一致"
    fixed = [(b, n) for b, n in zip(base, new) if not b[3] and n[3]]
    broken = [(b, n) for b, n in zip(base, new) if b[3] and not n[3]]
    changed = sum(1 for b, n in zip(base, new) if b[2] != n[2])
    total = len(base)
    base_hits = sum(b[3] for b in base)
    new_hits = sum(n[3] for n in new)
    summary = {"prefixes": total, "base_hits": base_hits, "base_rate": round(base_hits / total, 4),
               "new_hits": new_hits, "new_rate": round(new_hits / total, 4), "changed_first": changed,
               "fixed": len(fixed), "broken": len(broken), "net": len(fixed) - len(broken),
               "broken_rate": round(len(broken) / total, 5)}
    # 整句（每句最后一个前缀 = 打完整句）的首选命中，看有没有伤到打完的整句。
    full = [i for i in range(total) if i + 1 == total or len(base[i + 1][0]) == 1]
    summary["sentences"] = len(full)
    summary["sentence_base_hits"] = sum(base[i][3] for i in full)
    summary["sentence_new_hits"] = sum(new[i][3] for i in full)
    # #64 首屏：标准答案在首屏前 3 / 前 9 位的前缀数（两边都有第 5 列时才算）。
    if all(r[4] >= 0 for r in base) and all(r[4] >= 0 for r in new):
        for k in (3, 5, 9):
            summary[f"top{k}_base"] = sum(1 for r in base if 0 < r[4] <= k)
            summary[f"top{k}_new"] = sum(1 for r in new if 0 < r[4] <= k)
        summary["page_fixed"] = sum(1 for b, n in zip(base, new) if b[4] == 0 and n[4] > 0)
        summary["page_broken"] = sum(1 for b, n in zip(base, new) if b[4] > 0 and n[4] == 0)
    print(json.dumps(summary, ensure_ascii=False))
    for title, rows in (("改对", fixed), ("改坏", broken)):
        print(f"--- {title} 前 {args.show} 条 ---")
        for b, n in rows[: args.show]:
            print(f"{b[0]}\t标准 {b[1]}\t改前 {b[2]}\t改后 {n[2]}")
    ok = summary["broken_rate"] <= args.max_broken_rate and summary["net"] > 0
    print("合格" if ok else "不合格")
    return 0 if ok else 1


def main():
    p = argparse.ArgumentParser()
    sub = p.add_subparsers(dest="cmd", required=True)
    r = sub.add_parser("run")
    r.add_argument("--out", required=True)
    r.add_argument("--share", default=os.path.join(PROJECT, "engine", "share"))
    r.add_argument("--baseline-ref")
    r.add_argument("--testset", default=DEFAULT_TESTSET)
    r.add_argument("--limit", type=int, default=0)
    r.add_argument("--props", default="", help="会话属性，例 quiet_ranking_off=64,67")
    c = sub.add_parser("compare")
    c.add_argument("base")
    c.add_argument("new")
    c.add_argument("--show", type=int, default=30)
    c.add_argument("--max-broken-rate", type=float, default=0.01)
    args = p.parse_args()
    if args.cmd == "run":
        cmd_run(args)
        return 0
    return cmd_compare(args)


if __name__ == "__main__":
    sys.exit(main())
