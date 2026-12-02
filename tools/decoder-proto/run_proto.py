#!/usr/bin/env python3
"""#81 原型跑评测集：编 decoder.cpp，喂「上文、拼音、金标准、librime 候选（baseline.py --out 的明细）」，存原型输出。
用法：run_proto.py --base /tmp/d81/base_on.jsonl --out /tmp/d81/proto.jsonl [-- 透传给 decoder 的参数]
前缀：run_proto.py --prefix --base /tmp/d81/prefix_on.jsonl …（每句的前缀按顺序合成一行）
"""
import argparse, json, os, shutil, subprocess, sys, tempfile
HERE = os.path.dirname(os.path.abspath(__file__))
PROJECT = os.path.abspath(os.path.join(HERE, "..", ".."))


def build(tmp):
    W = PROJECT
    subprocess.run(["xcrun", "clang", "-O2", "-w", "-c", W + "/src/neural/QTNeuralModel.c", "-o", tmp + "/nm.o"], check=True)
    exe = tmp + "/decoder"
    subprocess.run(["xcrun", "clang++", "-std=c++17", "-O2", "-w", "-I" + W + "/engine/include", "-I" + W + "/src", HERE + "/decoder.cpp",
                    tmp + "/nm.o", "-L" + W + "/engine/lib", "-lrime", "-lrime-octagram", "-framework", "Accelerate",
                    "-Wl,-rpath," + W + "/engine/lib", "-o", exe], check=True)
    return exe


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--base", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--prefix", action="store_true")
    ap.add_argument("--limit", type=int, default=0)
    a, rest = ap.parse_known_args()
    rest = [x for x in rest if x != "--"]
    rows = [json.loads(l) for l in open(a.base, encoding="utf-8")]
    lines = []
    clean = lambda s: (s or "").replace("\t", " ").replace("\n", " ").replace("\x1e", " ").replace("\x1f", " ")
    if a.prefix:
        groups = []
        for r in rows:
            if not groups or groups[-1][0]["id"] != r["id"] or len(r["input"]) <= len(groups[-1][-1]["input"]): groups.append([r])
            else: groups[-1].append(r)
        for g in groups:
            lines.append("\t".join([clean(g[0]["context"]), g[-1]["input"], "\x1e".join(x["gold"] for x in g),
                                    "\x1e".join("\x1f".join(clean(c) for c in x["cands"][:8]) for x in g)]))
        rest = rest + ["--prefix"]
    else:
        for r in rows:
            lines.append("\t".join([clean(r["context"]), r["input"], r["gold"], "\x1f".join(clean(c) for c in r["cands"][:8])]))
    if a.limit: lines = lines[: a.limit]
    tmp = tempfile.mkdtemp(prefix="neural-eval-proto-")
    try:
        exe = build(tmp)
        with open(a.out, "w", encoding="utf-8") as f:
            p = subprocess.run([exe, PROJECT + "/engine/share", tmp + "/user"] + rest, input="\n".join(lines) + "\n",
                               stdout=f, stderr=subprocess.DEVNULL, text=True, encoding="utf-8")
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    print("done", p.returncode, len(lines))


if __name__ == "__main__":
    main()
