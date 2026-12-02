#!/usr/bin/env python3
"""#65 上屏后联想评测（真引擎 + 真 lua，隔离的临时用户目录，不碰真实数据）。

样本：评测集每句的 gold 用随包词库做最大概率切词（只为造样本，产品里不切词），
相邻两个词 = 「上文 → 下一词」。标点、数字、英文单独成段（用来测类型过滤）。

  assoc_eval.py hit      [--testset ...]        首屏命中率、显示率、误弹率（边打边学一遍 + 同样内容再打一遍）
  assoc_eval.py latency  [--inputs FILE|testset] 每次上屏额外耗时（同一会话开 / 关对照，每句 3 次取最小）
  assoc_eval.py stress   [--commits 100000]      长期压力：N 次上屏后文件大小，再冷启动测加载耗时和内存
  assoc_eval.py all                              以上全部，打印合格判断，不合格退出码 1
"""
import shutil
import argparse
import json
import math
import os
import re
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
PROJECT = os.path.abspath(os.path.join(HERE, "..", ".."))
SHARE = os.path.join(PROJECT, "engine", "share")
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
from eval_set import DEFAULT_TESTSET  # noqa: E402  评测集：环境变量 ZTYPE_EVAL_SET
HAN = re.compile(r"^[一-鿿]+$")

# 合格线（评估页第 4 节）。
MAX_EXTRA_P95_MS = 3.0
MAX_FILE_BYTES = 2 * 1024 * 1024
MAX_LOAD_MS = 200.0
MAX_LOAD_RSS_MB = 40.0
MIN_RETYPE_FIRST_SCREEN = 0.30
MAX_FILTER_SHOWN = 0


def read_dict(path):
    words, body = {}, False
    with open(path, encoding="utf-8") as f:
        for line in f:
            line = line.rstrip("\n")
            if line == "...":
                body = True
                continue
            if not body or not line or line.startswith("#"):
                continue
            parts = line.split("\t")
            if not HAN.match(parts[0]):
                continue
            try:
                weight = int(parts[-1])
            except ValueError:
                weight = 0
            if words.get(parts[0], -1) < weight:
                words[parts[0]] = weight
    return words


def vocabulary():
    vocab = {}
    for name in ("8105", "ext", "base"):
        vocab.update(read_dict(os.path.join(SHARE, "cn_dicts", name + ".dict.yaml")))
    return vocab


def segment(text, vocab, maxlen=8):
    n = len(text)
    best = [(-1e18, -1)] * (n + 1)
    best[0] = (0.0, -1)
    for i in range(1, n + 1):
        for k in range(1, min(maxlen, i) + 1):
            w = text[i - k:i]
            if w in vocab or k == 1:
                s = best[i - k][0] + math.log((vocab.get(w, 0) + 1) / 1e9) - 0.5
                if s > best[i][0]:
                    best[i] = (s, i - k)
    out, i = [], n
    while i > 0:
        j = best[i][1]
        out.append(text[j:i])
        i = j
    return out[::-1]


def sentences(testset):
    vocab = vocabulary()
    out = []
    with open(testset, encoding="utf-8") as f:
        for line in f:
            gold = json.loads(line)["gold"]
            words = []
            for m in re.finditer(r"[一-鿿]+|[A-Za-z]+|[0-9]+|\S", gold):
                t = m.group(0)
                words += segment(t, vocab) if HAN.match(t) else [t]
            out.append(words)
    return out


def build_driver(out_dir):
    exe = os.path.join(out_dir, "assoc_driver")
    src = os.path.join(PROJECT, "src")
    cmd = ["xcrun", "clang", "-fobjc-arc", "-fmodules", "-fmodules-cache-path=" + os.path.join(out_dir, "mc"),
           "-mmacosx-version-min=13.0", "-I" + os.path.join(PROJECT, "engine", "include"),
           os.path.join(HERE, "assoc_driver.m")] + [os.path.join(src, n) for n in (
               "QTRimeEngine.m", "QTSelectionMemory.m", "QTGlossary.m", "QTUserDictionary.m")] + [
           "-L" + os.path.join(PROJECT, "engine", "lib"), "-lrime", "-Wl,-needed-lrime-lua",
           "-Wl,-needed-lrime-octagram", "-Wl,-rpath," + os.path.join(PROJECT, "engine", "lib"),
           "-framework", "Cocoa", "-o", exe]
    subprocess.run(cmd, check=True)
    return exe


def drive(exe, profile, mode, stdin_text="", extra=()):
    proc = subprocess.run([exe, SHARE, profile, mode, *extra], input=stdin_text, capture_output=True,
                          text=True, encoding="utf-8")
    if proc.returncode:
        sys.stderr.write(proc.stderr[-2000:])
        raise SystemExit(f"driver {mode} failed")
    return json.loads(proc.stdout.strip().splitlines()[-1])


FILTER_TOKENS = ["，", "。", "？", "2026", "3", "agent", "OK", "😊"]


def with_filter_cases(sents):
    """每句再复制一份，在第 1、2 个词之间插一个标点 / 数字 / 英文 / 表情：插入之后的那个词不该有联想。"""
    out = list(sents)
    for i, words in enumerate(sents):
        if len(words) >= 2:
            out.append([words[0], FILTER_TOKENS[i % len(FILTER_TOKENS)]] + words[1:])
    return out


def run_hit(exe, tmp, sents):
    clean = drive(exe, os.path.join(tmp, "hit"), "hit", "\n".join("\t".join(s) for s in sents) + "\n")
    mixed = drive(exe, os.path.join(tmp, "hit-filter"), "hit", "\n".join("\t".join(s) for s in with_filter_cases(sents)) + "\n")
    clean["type_filter"] = {k: mixed[k]["filter_cases"] for k in ("pass1_prequential",)}
    clean["type_filter"]["shown_after_filter_token"] = mixed["pass1_prequential"]["filter_shown"] + mixed["pass2_retype"]["filter_shown"]
    clean["type_filter"]["cases_both_passes"] = mixed["pass1_prequential"]["filter_cases"] + mixed["pass2_retype"]["filter_cases"]
    return clean


def run_latency(exe, tmp, inputs):
    return drive(exe, os.path.join(tmp, "latency"), "latency", "\n".join(inputs) + "\n")


def run_stress(exe, tmp, sents, commits):
    profile = os.path.join(tmp, "stress")
    stress = drive(exe, profile, "stress", "\n".join("\t".join(s) for s in sents) + "\n", (str(commits),))
    load = drive(exe, profile, "load")
    empty = drive(exe, os.path.join(tmp, "empty"), "load")
    return {"stress": stress, "load": load, "load_empty_profile": empty}


def latency_inputs(path):
    if path.endswith(".jsonl"):
        with open(path, encoding="utf-8") as f:
            return [json.loads(line)["input"] for line in f if line.strip()]
    with open(path, encoding="utf-8") as f:
        return [line.strip() for line in f if line.strip()]


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("mode", choices=["hit", "latency", "stress", "all"])
    parser.add_argument("--testset", default=DEFAULT_TESTSET)
    parser.add_argument("--inputs", help="latency 用：每行拼音，或 jsonl（取 input）；默认评测集")
    parser.add_argument("--commits", type=int, default=100000)
    args = parser.parse_args()
    tmp = tempfile.mkdtemp(prefix="quiettype-assoc-eval.")
    exe = build_driver(tmp)
    report, ok = {}, True
    sents = sentences(args.testset) if args.mode in ("hit", "stress", "all") else None
    if args.mode in ("hit", "all"):
        report["hit"] = run_hit(exe, tmp, sents)
        ok &= report["hit"]["type_filter"]["cases_both_passes"] > 0
        ok &= report["hit"]["type_filter"]["shown_after_filter_token"] <= MAX_FILTER_SHOWN
        ok &= report["hit"]["pass2_retype"]["first_screen_rate"] >= MIN_RETYPE_FIRST_SCREEN
    if args.mode in ("latency", "all"):
        report["latency"] = run_latency(exe, tmp, latency_inputs(args.inputs or args.testset))
        ok &= report["latency"]["extra_p95_ms"] <= MAX_EXTRA_P95_MS
    if args.mode in ("stress", "all"):
        report["stress"] = run_stress(exe, tmp, sents, args.commits)
        ok &= report["stress"]["stress"]["file_bytes"] <= MAX_FILE_BYTES
        ok &= report["stress"]["load"]["first_commit_with_load_ms"] <= MAX_LOAD_MS
        ok &= report["stress"]["load"]["load_rss_delta_mb"] <= MAX_LOAD_RSS_MB
    print(json.dumps(report, ensure_ascii=False, indent=1, sort_keys=True))
    if ok:
        shutil.rmtree(tmp, ignore_errors=True)  # #90 通过就删临时目录（约 135MB）；失败才留着排查
        print("PASS")
    else:
        print("FAIL", "(data kept:", tmp + ")")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
