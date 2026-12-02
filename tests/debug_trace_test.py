#!/usr/bin/env python3
"""#71 坏例调试工具 tools/debug/trace.py 的真引擎回归。

- 快照步骤 = translators + quiet_pinyin 的每个过滤器（不含 quiet_debug），每步都有候选；最后一步的顺序就是候选框顺序。
- 用宿主属性造已知的挪动：置顶规则（quiet_rules）、#57 纠错记忆（quiet_learned_correction），
  工具要把挪动算在对的那一步上，别的步骤不背锅。
- 神经重排开着时（打好的包里有 libquiet_neural.dylib）带回引擎的决定。
- --user-dir 只复制不改原目录；临时目录用完删掉。
"""
import json
import os
import re
import subprocess
import sys
import tempfile

PROJECT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TRACE = os.path.join(PROJECT, "tools/debug/trace.py")


def fail(message):
    print("FAIL: " + message, file=sys.stderr)
    sys.exit(1)


def run(args, json_output=True):
    command = [sys.executable, TRACE] + (["--json"] if json_output else []) + args
    completed = subprocess.run(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    if completed.returncode != 0:
        fail("trace.py %s exited %d: %s" % (args, completed.returncode, completed.stderr[-2000:]))
    return json.loads(completed.stdout) if json_output else completed.stdout


def schema_filters():
    text = open(os.path.join(PROJECT, "engine/share/quiet_pinyin.schema.yaml"), encoding="utf-8").read()
    block = re.search(r"^  filters:\n((?:    .*\n|\s*\n)+)", text, re.M).group(1)
    names = []
    for entry in re.findall(r"^    - (\S+)", block, re.M):
        if entry == "lua_filter@*quiet_debug":
            continue
        names.append(entry.split("@")[-1].lstrip("*") if entry.startswith("lua_filter@") else entry)
    return ["translators"] + names


def leftovers():
    root = tempfile.gettempdir()
    return {name for name in os.listdir(root) if name.startswith("quiettype-trace.")}


def movers(result, step):
    for item in result["steps"]:
        if item["step"] == step:
            return item["moved"]
    fail("step %s missing" % step)


def main():
    before = leftovers()
    expected_steps = schema_filters()

    # 1. 结构：每一步都在、都有候选，最后一步 = 候选框。
    results = run(["--neural", "off", "--show", "12", "hendagongren", "xiangjinglininh", "nihaom"])
    for result in results:
        steps = [item["step"] for item in result["steps"]]
        if steps != expected_steps:
            fail("%s steps %s != %s" % (result["input"], steps, expected_steps))
        for item in result["steps"]:
            if not item["candidates"]:
                fail("%s step %s empty" % (result["input"], item["step"]))
        final = [row["text"] for row in result["steps"][-1]["candidates"]][:len(result["menu"])]
        menu = [row["text"] for row in result["menu"]]
        if final[:len(menu)] != menu[:len(final)]:
            fail("%s last snapshot %s != menu %s" % (result["input"], final, menu))
        for row in result["menu"]:
            if not row["source"]:
                fail("%s %s has no source" % (result["input"], row["text"]))
    nihaom = results[2]
    if nihaom["menu"][0]["text"] != "你好吗" or nihaom["menu"][0]["source"] != "abbrev_tail":
        fail("nihaom first 你好吗 (末简), got %s" % nihaom["menu"][0])
    xiang = {row["text"]: row["source"] for row in results[1]["menu"]}
    if xiang.get("向经理您好") != "abbrev_tail" or xiang.get("喜爱那个经理您好") != "abbrev":
        fail("xiangjinglininh sources: 向经理您好 末简, 喜爱那个经理您好 简拼, got %s" % xiang)
    # #75：简拼拼凑句是 quiet_screen 挪出首屏的，要算在它头上。
    screen = movers(results[1], "quiet_screen")
    if not any(m[0] == "喜爱那个经理您好" and m[2] is not None and m[2] < 10 and (m[3] is None or m[3] >= 10) for m in screen):
        fail("quiet_screen should move 喜爱那个经理您好 off the first page: %s" % screen)

    # 2. 置顶规则：只算在 quiet_rules 上。
    rule = "hendagongren\t恨打工人\tpin\n"
    pinned = run(["--neural", "off", "--prop", "quiet_candidate_rules=" + rule, "hendagongren"])[0]
    if pinned["menu"][0]["text"] != "恨打工人":
        fail("pin rule puts 恨打工人 first, got %s" % pinned["menu"][0]["text"])
    for item in pinned["steps"][1:]:
        hit = [m for m in item["moved"] if m[0] == "恨打工人" and m[3] == 1]
        if item["step"] == "quiet_rules" and not hit:
            fail("quiet_rules should move 恨打工人 to 1: %s" % item["moved"])
        if item["step"] != "quiet_rules" and hit:
            fail("%s blamed for the pin: %s" % (item["step"], item["moved"]))

    # 3. #57 纠错记忆（宿主属性 quiet_learned_corrections）：算在 quiet_learned_correction 上。
    learned = run(["--neural", "off", "--prop", "quiet_learned_corrections=hendagongren\t狠打工人\n", "hendagongren"])[0]
    if learned["menu"][0]["text"] != "狠打工人":
        fail("#57 puts 狠打工人 first, got %s" % learned["menu"][0]["text"])
    if not any(m[0] == "狠打工人" and m[3] == 1 for m in movers(learned, "quiet_learned_correction")):
        fail("quiet_learned_correction should move 狠打工人 to 1: %s" % movers(learned, "quiet_learned_correction"))

    # 4. 神经重排开：带回决定（打好的包里有模块才测）。
    module = os.path.join(PROJECT, "build/Ztype.app/Contents/Frameworks/libquiet_neural.dylib")
    if os.path.exists(module):
        neural = run(["--neural", "on", "hendagongren"])[0]
        if not neural["neural"]:
            fail("neural decision missing")
        moved = movers(neural, "quiet_neural")
        if neural["neural"].startswith("moved") and not moved:
            fail("neural moved but the quiet_neural step shows no change")
        # #81：解码器跑了（原因里带「| dec …」）时，没换首选也会在后面补 librime 没有的整句（第 4 位、第 10 位起）。
        if not neural["neural"].startswith("moved") and "| dec" not in neural["neural"] and moved:
            fail("neural kept (%s) but the step shows changes %s" % (neural["neural"], moved))
        print("neural hendagongren (no context): %s, first %s" % (neural["neural"], neural["menu"][0]["text"]))
    else:
        print("SKIP neural part: %s missing (run scripts/build.sh)" % module)

    # 5. 文字报告能出；--user-dir 只复制不改。
    with tempfile.TemporaryDirectory(prefix="quiettype-trace-user.") as user:
        with open(os.path.join(user, "marker.txt"), "w") as handle:
            handle.write("keep")
        listing = sorted(os.listdir(user))
        text = run(["--neural", "off", "--user-dir", user, "xiangjinglininh"], json_output=False)
        if "[translators]" not in text or "最终候选" not in text:
            fail("text report:\n" + text)
        if sorted(os.listdir(user)) != listing:
            fail("--user-dir was modified: %s" % os.listdir(user))
    if leftovers() - before:
        fail("temporary directories left: %s" % (leftovers() - before))
    print("PASS: #71 trace tool (steps = filter chain, last snapshot = menu, pin rule blamed on quiet_rules, "
          "#57 on quiet_learned_correction, neural decision, user dir untouched, temp cleaned)")


if __name__ == "__main__":
    main()
