#!/usr/bin/env python3
"""#42 生成 Emoji 候选用的数据表 engine/share/lua/quiet_emoji_data.lua。Original code, MIT.

来源（engine/emoji.lock.json 固定版本和 SHA-256，按 engine/fetch.py 的同一套下载/校验放进缓存，
不进仓库、不随包）：
  - 雾凇 iDvel/rime-ice opencc/emoji.txt（GPL-3.0，和随包的雾凇词库同一提交）：中文词 → 系统 Emoji；
  - Unicode emoji-test.txt 17.0（Unicode License v3）：每个 Emoji 的版本号和完整写法（带 FE0F）。
微信表情代码来自本仓库自建的文字表 scripts/emoji_tables/wechat_emoji.tsv（MIT）。

输出表（派生自雾凇数据，按 GPL-3.0 标注，不改标 MIT）：
  system = {["微笑"] = "😊", ...}   只收两个字以上的纯汉字词；值是按雾凇顺序排的候选，
           空格分隔，比 Emoji 14.0（macOS 13.0 能显示的最高版本）新的带 "@版本"，
           排到第一个人人能显示的为止。运行时取第一个不超过系统支持版本的。
  wechat = {["微笑"] = "[微笑]", ...}
  wechat_preview = {["[微笑]"] = "😊", ...}   候选框里代替「[微笑]」文字画的系统 Emoji（只是预览，
           上屏仍是代码）；只收 Emoji 14.0 以内的，写成 emoji-test.txt 里的完整形式；没配的代码不在表里。

  python3 scripts/generate_emoji_resources.py           # 生成，并把输出 SHA 写回 lock
  python3 scripts/generate_emoji_resources.py --check   # 只重算并和仓库里的文件逐字节比较
"""
import argparse
import hashlib
import json
from pathlib import Path
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
ENGINE = ROOT / "engine"
sys.path.insert(0, str(ENGINE))
import fetch  # noqa: E402  (engine/fetch.py: pinned download + SHA check)

LOCK = ENGINE / "emoji.lock.json"
WECHAT = ROOT / "scripts/emoji_tables/wechat_emoji.tsv"
OUTPUT = ENGINE / "share/lua/quiet_emoji_data.lua"
BASELINE_VERSION = 14.0   # macOS 13.0（最低支持系统）能显示到 Emoji 14.0
FE0F = "️"


def sha256(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def is_han(text):
    return bool(text) and all("一" <= c <= "鿿" or "㐀" <= c <= "䶿" for c in text)


def lua_string(text):
    return '"' + text.replace("\\", "\\\\").replace('"', '\\"') + '"'


def fetch_sources(cache):
    lock = json.loads(LOCK.read_text())
    paths = {}
    for entry in lock["files"]:
        path = cache / entry["path"]
        fetch.download_entry(entry, path, entry["path"])
        paths[entry["id"]] = path
    return lock, paths


def load_versions(path):
    """emoji-test.txt: sequence without FE0F -> (fully-qualified text, version)."""
    table = {}
    for line in path.read_text(encoding="utf-8").splitlines():
        if not line or line.startswith("#") or ";" not in line or "#" not in line:
            continue
        codes, rest = line.split(";", 1)
        status, comment = rest.split("#", 1)
        status = status.strip()
        if status == "component":
            continue
        text = "".join(chr(int(c, 16)) for c in codes.split())
        version = float(comment.split()[1].lstrip("E"))
        key = text.replace(FE0F, "")
        if status == "fully-qualified" or key not in table:
            table[key] = (text, version)
    return table


def load_system(path, versions):
    table, stats = {}, {"source_lines": 0, "skipped_not_han_or_single": 0, "skipped_unknown_emoji": 0}
    for line in path.read_text(encoding="utf-8").splitlines():
        if not line.strip():
            continue
        stats["source_lines"] += 1
        word, value = line.split("\t", 1)
        if not is_han(word) or len(word) < 2:
            stats["skipped_not_han_or_single"] += 1
            continue
        if word in table:
            raise SystemExit("emoji.txt 里有重复的词：" + word)
        choices = []
        for token in value.split(" ")[1:]:
            found = versions.get(token.replace(FE0F, ""))
            if not found:
                stats["skipped_unknown_emoji"] += 1
                continue
            text, version = found
            if any(text == c[0] for c in choices):
                continue
            choices.append((text, version))
            if version <= BASELINE_VERSION:
                break
        if choices:
            table[word] = " ".join(t if v <= BASELINE_VERSION else "%s@%g" % (t, v) for t, v in choices)
    return table, stats


def load_wechat(versions):
    table, codes, previews = {}, [], {}
    for line in WECHAT.read_text(encoding="utf-8").splitlines():
        if not line.strip() or line.startswith("#"):
            continue
        fields = line.split("\t")
        if len(fields) != 4 or not (fields[0].startswith("[") and fields[0].endswith("]")) or not fields[3]:
            raise SystemExit("微信表情表格式不对：" + line)
        code = fields[0]
        if code in codes:
            raise SystemExit("微信表情表代码重复：" + code)
        codes.append(code)
        if fields[2]:
            found = versions.get(fields[2].replace(FE0F, ""))
            if not found:
                raise SystemExit("微信表情预览不是 Unicode Emoji：" + line)
            if found[1] > BASELINE_VERSION:
                raise SystemExit("微信表情预览比 Emoji %g 新，老系统显示不了：%s" % (BASELINE_VERSION, line))
            previews[code] = found[0]
        for word in filter(None, fields[1].split(",")):
            if not is_han(word) or len(word) < 2:
                raise SystemExit("微信表情候选词要两个字以上的汉字：" + line)
            if word in table:
                raise SystemExit("微信表情候选词重复：" + word)
            table[word] = code
    return table, codes, previews


def build(cache):
    lock, paths = fetch_sources(cache)
    versions = load_versions(paths["unicode-emoji-test"])
    system, stats = load_system(paths["rime-ice-emoji"], versions)
    wechat, codes, previews = load_wechat(versions)
    source = {e["id"]: e for e in lock["files"]}
    lines = ["-- Generated by scripts/generate_emoji_resources.py; do not hand-edit. (#42)",
             "-- system: derived from iDvel/rime-ice opencc/emoji.txt " + source["rime-ice-emoji"]["commit"][:7] +
             " (SHA-256 " + source["rime-ice-emoji"]["sha256"][:16] + "…),",
             "--   GPL-3.0, see licenses/rime-ice-LICENSE and licenses/rime-ice-ATTRIBUTION.txt. Do not relabel as MIT.",
             "--   Words of two or more Han characters only; emoji in the source order, written fully",
             "--   qualified per Unicode emoji-test.txt 17.0 (Unicode License v3); \"@15.0\" marks emoji newer",
             "--   than Emoji %g, kept only up to the first one every supported macOS can show." % BASELINE_VERSION,
             "-- wechat: Ztype's own text-code table scripts/emoji_tables/wechat_emoji.tsv (MIT); text only.",
             "-- wechat_preview: system Emoji drawn in the candidate box in place of the code (same table, MIT);",
             "--   the code itself is what gets committed. No WeChat images are shipped.",
             "return {",
             "  system = {"]
    for word in sorted(system):
        lines.append("    [%s] = %s," % (lua_string(word), lua_string(system[word])))
    lines += ["  },", "  wechat = {"]
    for word in sorted(wechat):
        lines.append("    [%s] = %s," % (lua_string(word), lua_string(wechat[word])))
    lines += ["  },", "  wechat_preview = {"]
    for code in sorted(previews):
        lines.append("    [%s] = %s," % (lua_string(code), lua_string(previews[code])))
    lines += ["  },", "}", ""]
    stats.update({"system_words": len(system), "wechat_codes": len(codes), "wechat_words": len(wechat),
                  "wechat_previews": len(previews), "wechat_words_with_preview": sum(c in previews for c in wechat.values()),
                  "system_words_with_newer_emoji": sum("@" in v for v in system.values())})
    return "\n".join(lines), stats


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--cache", type=Path, default=Path(tempfile.gettempdir()) / "quiettype-emoji-sources")
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    args.cache.mkdir(parents=True, exist_ok=True)
    text, stats = build(args.cache)
    lock = json.loads(LOCK.read_text())
    relative = str(OUTPUT.relative_to(ENGINE))
    if args.check:
        pinned = {o["path"]: o["sha256"] for o in lock.get("outputs", [])}
        if not OUTPUT.is_file() or OUTPUT.read_text(encoding="utf-8") != text:
            raise SystemExit("生成结果和仓库里的不一致：" + relative)
        if pinned.get(relative) != sha256(OUTPUT):
            raise SystemExit("emoji.lock.json 里的输出 SHA 不一致：" + relative)
        print("Emoji table matches pinned sources:", json.dumps(stats, ensure_ascii=False))
        return
    OUTPUT.write_text(text, encoding="utf-8")
    lock["outputs"] = [{"path": relative, "sha256": sha256(OUTPUT), "bytes": OUTPUT.stat().st_size}]
    LOCK.write_text(json.dumps(lock, ensure_ascii=False, indent=2) + "\n")
    print(json.dumps({**stats, "outputs": lock["outputs"]}, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
