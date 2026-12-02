#!/usr/bin/env python3
"""#71 坏例调试：一串拼音 → 每个候选的来源、分数，以及每个过滤器之后的排序快照。

用法（在仓库根目录）：
  python3 tools/debug/trace.py hendagongren
  python3 tools/debug/trace.py --context 我觉得他 hendagongren --neural off
  python3 tools/debug/trace.py --user-dir ~/Library/Application\\ Support/QuietType/rime xiangjinglininh
  python3 tools/debug/trace.py --prop quiet_ranking_off=64 --show 15 --json xiangjinglininh

做法：把共享目录（默认 engine/share，也可以给打好的包里的 Ztype.app/Contents/Resources/rime）
克隆一份到临时目录，在 quiet_pinyin 的 filters 链开头和每个过滤器后面插 quiet_debug_trace 快照过滤器，
用真引擎（QTRimeEngine，和输入法里同一套代码）一个键一个键地打，读回每一步的前 N 个候选。
--user-dir 给的学习数据目录也是先复制再用，原目录一个字节都不改。临时目录用完就删。
"""
import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unicodedata

PROJECT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
DRIVER_SOURCES = [
    os.path.join(PROJECT, "tools/debug/candidate_trace.m"),
    os.path.join(PROJECT, "src/QTRimeEngine.m"),
    os.path.join(PROJECT, "src/QTSelectionMemory.m"),
    os.path.join(PROJECT, "src/QTGlossary.m"),
    os.path.join(PROJECT, "src/QTUserDictionary.m"),
]

# 每个过滤器在干什么（报告里「原因」一栏的底子；quiet_neural 另有引擎给的具体决定）。
REASONS = {
    "quiet_phonetic_merge": "读音纠偏候选按词频插位置（学过的紧跟首选）",
    "quiet_names": "人名候选（姓 + 两字名）插第 2、3 位；首选是整词时排到后面",
    "uniquifier": "去掉文字相同的重复候选",
    "quiet_neural": "神经重排：整句之间按上文打分，分差过门槛才换首选",
    "quiet_correction_guard": "纠错守门：精确候选排在键盘纠错前面、首屏纠错限额",
    "quiet_rank": "最近选择 / 单声母字频 / 按切分记的选择",
    "quiet_english_learned": "#45 英文常用词放第 2",
    "quiet_core_zone": "#48 金刚区：学过不到 3 次的词不进前 4",
    "quiet_learned_correction": "#57 记住改过的错：同样打错时排第一",
    "quiet_screen": "#68 首选覆盖整串、#64 首屏来源配额（简拼 / 英文 / 新词各 1）、英文抢首选",
    "quiet_rules": "置顶 / 隐藏规则",
    "quiet_emoji": "Emoji / 微信表情插第 2",
    "quiet_correction_hint": "只加纠错拼音行标记，不排序",
}
LABELS = {
    "learned": "学过", "sentence": "整句", "phrase": "词库", "complete": "补全", "abbrev": "简拼", "abbrev_tail": "末简",
    "typo": "纠错", "phonetic": "读音", "english": "英文", "english_fix": "英纠", "english_learned": "英常",
    "name": "人名", "emoji": "表情", "custom": "短语", "tool": "工具", "u": "u模式", "taxonomy": "分类",
    "punct": "标点", "other": "其他",
}


def neural_text(decision):
    """quiet_neural 写的决定（quiet_neural_last）翻成中文。"""
    if not decision:
        return ""
    parts = decision.split()
    head = parts[0]
    simple = {
        "kept": "模型也选原首选，没换",
        "gate": "没打分：首选不是覆盖整串的整句（词库整词、学过的词、人名…）或太短",
        "pool": "没打分：覆盖整串、同样字数的整句不到 2 条",
        "module": "没打分：模型库没加载（先 bash scripts/build.sh）",
        "budget": "没打分：这一键取候选已经超时",
        "context": "没打分：上文还没算好",
        "loading": "没打分：模型还在加载",
    }
    if head in simple:
        return "%s（%s）" % (head, simple[head])
    if head == "margin" and len(parts) > 1:
        return "%s（模型挑的分差 %s 不到门槛 0.5，没换）" % (decision, parts[1])
    if head == "name" and len(parts) > 1:
        return "%s（专名门控：会拆掉原首选里 ≥3 字的词，分差 %s 不到 1.5，没换）" % (decision, parts[1])
    if head == "moved" and len(parts) > 2:
        return "%s（把第 %s 条整句提到第一，分差 %s）" % (decision, parts[1], parts[2])
    return decision


def width(text):
    return sum(2 if unicodedata.east_asian_width(ch) in "WF" else 1 for ch in text)


def pad(text, size):
    text = str(text)
    return text + " " * max(0, size - width(text))


def build_driver():
    """编译驱动到 build/debug-trace/（被 git 忽略），源码没变就复用。"""
    digest = hashlib.sha1()
    for path in DRIVER_SOURCES:
        with open(path, "rb") as handle:
            digest.update(handle.read())
    out_dir = os.path.join(PROJECT, "build", "debug-trace")
    binary = os.path.join(out_dir, "candidate_trace-" + digest.hexdigest()[:12])
    if os.path.exists(binary):
        return binary
    os.makedirs(out_dir, exist_ok=True)
    for old in os.listdir(out_dir):
        if old.startswith("candidate_trace-"):
            os.remove(os.path.join(out_dir, old))
    cache = tempfile.mkdtemp(prefix="quiettype-trace-build.")
    try:
        command = ["xcrun", "clang", "-fobjc-arc", "-fmodules", "-fmodules-cache-path=" + cache,
                   "-Wall", "-Wextra", "-Wno-unused-parameter", "-mmacosx-version-min=13.0",
                   "-I" + os.path.join(PROJECT, "engine/include")] + DRIVER_SOURCES + [
                   "-L" + os.path.join(PROJECT, "engine/lib"), "-lrime", "-Wl,-needed-lrime-lua",
                   "-Wl,-needed-lrime-octagram", "-Wl,-rpath," + os.path.join(PROJECT, "engine/lib"),
                   "-framework", "Cocoa", "-o", binary]
        subprocess.run(command, check=True)
    finally:
        shutil.rmtree(cache, ignore_errors=True)
    return binary


def filter_name(entry):
    name = entry.split("@")[-1] if entry.startswith("lua_filter@") else entry
    return name.lstrip("*").replace("*", "_")


def inject(schema_path):
    """在 filters 链开头和每个过滤器后面插快照过滤器，返回步骤名。"""
    with open(schema_path, encoding="utf-8") as handle:
        lines = handle.read().split("\n")
    out, steps = [], []
    in_filters = False
    for line in lines:
        if re.match(r"^  filters:\s*$", line):
            in_filters = True
            out.append(line)
            out.append("    - lua_filter@*quiet_debug_trace@translators")
            steps.append("translators")
            continue
        if in_filters and re.match(r"^  \S", line) or (in_filters and re.match(r"^\S", line)):
            in_filters = False
        out.append(line)
        match = re.match(r"^    - (\S+)\s*$", line) if in_filters else None
        if match and match.group(1) != "lua_filter@*quiet_debug":
            step = filter_name(match.group(1))
            out.append("    - lua_filter@*quiet_debug_trace@" + step)
            steps.append(step)
    if len(steps) < 2:
        raise SystemExit("没找到 quiet_pinyin 的 filters 链：" + schema_path)
    with open(schema_path, "w", encoding="utf-8") as handle:
        handle.write("\n".join(out))
    return steps


def key(row):
    return (row["text"], row.get("start"), row.get("end"))


def lcs_keep(previous, current):
    """两个序列的最长公共子序列（按 key）；不在里面的就是这一步挪动 / 插入 / 去掉的。"""
    a, b = [key(r) for r in previous], [key(r) for r in current]
    table = [[0] * (len(b) + 1) for _ in range(len(a) + 1)]
    for i in range(len(a) - 1, -1, -1):
        for j in range(len(b) - 1, -1, -1):
            table[i][j] = table[i + 1][j + 1] + 1 if a[i] == b[j] else max(table[i + 1][j], table[i][j + 1])
    keep, i, j = set(), 0, 0
    while i < len(a) and j < len(b):
        if a[i] == b[j]:
            keep.add(a[i]); i += 1; j += 1
        elif table[i + 1][j] >= table[i][j + 1]:
            i += 1
        else:
            j += 1
    return keep


def changes(previous, current, show):
    """这一步在前 show 名里动了谁：[(文字, 来源, 原位置, 新位置)]，位置 None = 不在快照里。"""
    prev_pos = {key(r): int(r["index"]) for r in previous}
    cur_pos = {key(r): int(r["index"]) for r in current}
    keep = lcs_keep(previous, current)
    moved = []
    seen = set()
    for row in current + previous:
        k = key(row)
        if k in keep or k in seen:
            continue
        seen.add(k)
        before, after = prev_pos.get(k), cur_pos.get(k)
        if (before is None or before > show) and (after is None or after > show):
            continue
        moved.append((row["text"], row.get("source", ""), before, after))
    moved.sort(key=lambda item: (item[3] if item[3] is not None else 999, item[2] or 999))
    return moved


def position(value, depth):
    return str(value) if value is not None else "后面(>%d)" % depth


def report(result, show, depth):
    out = []
    out.append("输入 %s    preedit：%s" % (result["input"], result.get("preedit", "")))
    steps = result["steps"]
    final = steps[-1]["candidates"] if steps else []
    out.append("最终候选（前 %d）：" % show)
    columns = [4, 18, 6, 11, 10, 9]
    out.append("  " + "".join(pad(name, size) for name, size in zip(("#", "文字", "来源", "type", "原生分数", "quality"), columns)) + "preedit")
    for index, item in enumerate(result["menu"][:show]):
        detail = final[index] if index < len(final) and final[index]["text"] == item["text"] else {}
        source = item.get("source") or detail.get("source", "")
        values = (index + 1, item["text"], LABELS.get(source, source), detail.get("type", ""),
                  detail.get("weight", "") or "-", detail.get("quality", ""))
        out.append("  " + "".join(pad(value, size) for value, size in zip(values, columns)) + detail.get("preedit", ""))
    out.append("每一步（只列在前 %d 名里动了的）：" % show)
    first = steps[0]["candidates"] if steps else []
    out.append("  [translators] 翻译器原始顺序：" + "  ".join(
        "%s.%s(%s)" % (r["index"], r["text"], LABELS.get(r["source"], r["source"])) for r in first[:show]))
    quiet = []
    for previous, current in zip(steps, steps[1:]):
        moved = changes(previous["candidates"], current["candidates"], show)
        name = current["step"]
        if not moved:
            quiet.append(name)
            continue
        reason = REASONS.get(name, "")
        if name == "quiet_neural" and result.get("neural"):
            reason += "；这次：" + neural_text(result["neural"])
        out.append("  [%s] %s" % (name, reason))
        for text, source, before, after in moved:
            if before is None:
                what = "新增 → %s" % position(after, depth)
            elif after is None:
                what = "%s → 去掉 / 挪到 %d 名以后" % (before, depth)
            else:
                what = "%s → %s" % (before, after)
            out.append("      %s（%s）%s" % (text, LABELS.get(source, source), what))
    out.append("  没动前 %d 名的步骤：%s" % (show, "、".join(quiet) or "（无）"))
    if result.get("neural"):
        out.append("  神经重排这次：" + neural_text(result["neural"]))
    return "\n".join(out)


def main():
    parser = argparse.ArgumentParser(description="坏例调试：每个候选的来源、分数和每个过滤器之后的排序")
    parser.add_argument("inputs", nargs="+", help="拼音（可以给多个）")
    parser.add_argument("--context", default="", help="上文（神经重排用，同一个输入框里最近上屏的字）")
    parser.add_argument("--prop", action="append", default=[], help="宿主属性 k=v（可多次），例如 quiet_ranking_off=64")
    parser.add_argument("--user-dir", help="学习数据目录（复制一份用，不改原目录），例如 ~/Library/Application Support/QuietType/rime")
    parser.add_argument("--share", default=os.path.join(PROJECT, "engine/share"), help="共享数据目录")
    parser.add_argument("--neural", choices=["on", "off"], default="on", help="神经重排开 / 关（默认开，和设置默认一样）")
    parser.add_argument("--neural-module", default=os.path.join(PROJECT, "build/Ztype.app/Contents/Frameworks/libquiet_neural.dylib"))
    parser.add_argument("--depth", type=int, default=24, help="每一步记前几个候选")
    parser.add_argument("--show", type=int, default=12, help="报告里显示前几个")
    parser.add_argument("--json", action="store_true", help="输出原始 JSON")
    parser.add_argument("--no-cache", action="store_true", help="不用 build/debug-trace/deploy 的编译结果缓存（每次全量编译，慢十几秒）")
    args = parser.parse_args()

    binary = build_driver()
    root = tempfile.mkdtemp(prefix="quiettype-trace.")
    try:
        share = os.path.join(root, "share")
        subprocess.run(["cp", "-cR", os.path.abspath(args.share), share], check=True)
        shutil.rmtree(os.path.join(share, "build"), ignore_errors=True)
        if not os.path.exists(os.path.join(share, "lua", "quiet_debug_trace.lua")):
            shutil.copy(os.path.join(PROJECT, "engine/share/lua/quiet_debug_trace.lua"), os.path.join(share, "lua"))
            shutil.copy(os.path.join(PROJECT, "engine/share/lua/quiet_debug.lua"), os.path.join(share, "lua"))
        steps = inject(os.path.join(share, "quiet_pinyin.schema.yaml"))
        user = os.path.join(root, "user")
        if args.user_dir:
            subprocess.run(["cp", "-cR", os.path.expanduser(args.user_dir), user], check=True)
            shutil.rmtree(os.path.join(user, "build"), ignore_errors=True)
        else:
            os.makedirs(user)
        # 编译结果缓存（build/debug-trace/deploy，被 git 忽略，只留一份）：克隆进来，引擎维护时
        # 按词典校验和跳过没变的，省掉每次十几秒的全量编译。缓存坏了引擎自己会重编。
        cache = os.path.join(PROJECT, "build", "debug-trace", "deploy")
        staging = os.path.join(user, "build")
        if os.path.isdir(cache) and not args.no_cache:
            shutil.rmtree(staging, ignore_errors=True)
            subprocess.run(["cp", "-cR", cache, staging], check=True)
        props = []
        if args.neural == "on" and os.path.exists(args.neural_module):
            props += ["quiet_neural=on", "quiet_neural_module=" + args.neural_module, "quiet_neural_wait=1",
                      "quiet_neural_model=" + os.path.join(share, "quiet_neural"), "quiet_neural_budget_ms=100000"]
        else:
            if args.neural == "on":
                print("（没找到 %s，神经重排按关处理；先 bash scripts/build.sh）" % args.neural_module, file=sys.stderr)
            props.append("quiet_neural=off")
        props.append("quiet_neural_context=" + args.context)
        props += args.prop
        command = [binary, share, user, ",".join(steps), str(args.depth), str(args.show)]
        for prop in props:
            command += ["--prop", prop]
        command += ["--"] + args.inputs
        completed = subprocess.run(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        if completed.returncode != 0:
            sys.stderr.write(completed.stderr[-4000:])
            raise SystemExit(completed.returncode)
        results = json.loads(completed.stdout)
        # 给了学习数据目录时不回写缓存（里面可能有用户自己的 *.custom.yaml 编进去的方案）。
        if not args.no_cache and not args.user_dir and os.path.isdir(staging):
            fresh = cache + ".new"
            shutil.rmtree(fresh, ignore_errors=True)
            subprocess.run(["cp", "-cR", staging, fresh], check=True)
            shutil.rmtree(cache, ignore_errors=True)
            os.rename(fresh, cache)
        for result in results:
            previous = None
            for step in result["steps"]:
                for row in step["candidates"]:
                    row["label"] = LABELS.get(row.get("source", ""), row.get("source", ""))
                # 这一步在前 show 名里动了谁（和文字报告同一个算法）：[文字, 来源, 原位置, 新位置]
                step["moved"] = [list(item) for item in changes(previous, step["candidates"], args.show)] if previous is not None else []
                previous = step["candidates"]
        if args.json:
            print(json.dumps(results, ensure_ascii=False, indent=1))
        else:
            header = "神经重排：%s    上文：%s    学习数据：%s" % (
                "开" if "quiet_neural=on" in props else "关", args.context or "（无）", args.user_dir or "（空白）")
            print(header)
            for result in results:
                print()
                print(report(result, args.show, args.depth))
    finally:
        shutil.rmtree(root, ignore_errors=True)


if __name__ == "__main__":
    main()
