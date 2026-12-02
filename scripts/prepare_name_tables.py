#!/usr/bin/env python3
"""#38 生成人名候选用的两张频率表（姓氏、两字名）。Original code, MIT.

来源：wainshine/Chinese-Names-Corpus 固定提交（Apache-2.0），见 engine/names.lock.json。
语料按 lock 里的 SHA-256 下载到缓存（engine/fetch.py 的同一套下载/校验），
只输出统计结果，不输出、不分发任何全名：

  engine/share/lua/quiet_names_surnames.lua  常见姓氏 → 汉字和出现次数
  engine/share/lua/quiet_names_given.lua     出现 ≥3 次的两字名 → 出现次数

姓氏读音用人工校对表 scripts/name_tables/surname_readings.tsv；两字名读音取
rime-ice 8105 字表（权重超过该字最高读音 5% 的读音，和 Rime 自动注音同一规则）。

  python3 scripts/prepare_name_tables.py            # 生成，并把输出 SHA 写回 lock
  python3 scripts/prepare_name_tables.py --check    # 只重算并和仓库里的文件逐字节比较
"""
import argparse
import collections
import hashlib
import itertools
import json
from pathlib import Path
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
ENGINE = ROOT / "engine"
sys.path.insert(0, str(ENGINE))
import fetch  # noqa: E402  (engine/fetch.py: pinned download + SHA check)

LOCK = ENGINE / "names.lock.json"
READINGS = ROOT / "scripts/name_tables/surname_readings.tsv"
OUT_SURNAMES = ENGINE / "share/lua/quiet_names_surnames.lua"
OUT_GIVEN = ENGINE / "share/lua/quiet_names_given.lua"

TOP_SURNAMES = 300          # 语料前 300 个姓覆盖约 97% 的人名
MANUAL_MIN_COUNT = 100      # 人工表里的多音姓（如 区）出现 ≥100 次也收
COMPOUND_MIN_COUNT = 9      # 复姓出现 ≥9 次才收
GIVEN_MIN_COUNT = 3         # 用户定：只收出现 ≥3 次的两字名
READING_SHARE = 0.05        # 多音字读音权重门槛（同 Rime 自动注音）
MAX_VARIANTS = 4            # 一个两字名最多几种读音组合
COMPOUNDS = ("欧阳 司马 上官 诸葛 东方 皇甫 尉迟 公孙 慕容 长孙 宇文 司徒 夏侯 令狐 端木 "
             "西门 南宫 独孤 轩辕 百里 呼延 万俟 澹台 申屠 公羊 赫连 拓跋 第五 钟离 闻人 太史").split()


def sha256(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def is_han(text):
    return all("一" <= c <= "鿿" for c in text)


def load_char_readings():
    entry = next(e for e in json.loads((ENGINE / "downloads.lock.json").read_text())["files"]
                 if e["path"] == "share/cn_dicts/8105.dict.yaml")
    path = ENGINE / entry["path"]
    if not fetch.file_matches(path, entry):
        raise SystemExit("8105.dict.yaml 缺失或和 downloads.lock.json 不一致；先跑 scripts/bootstrap.sh")
    weights = collections.defaultdict(dict)
    started = False
    for line in path.read_text(encoding="utf-8").splitlines():
        if not started:
            started = line.startswith("...")
            continue
        fields = line.split("\t")
        if len(fields) == 3 and fields[2].isdigit() and len(fields[0]) == 1 and fields[1].isalpha():
            weights[fields[0]][fields[1]] = max(weights[fields[0]].get(fields[1], 0), int(fields[2]))
    readings = {}
    for char, by_reading in weights.items():
        top = max(by_reading.values())
        kept = sorted((r for r, w in by_reading.items() if w > top * READING_SHARE or w == top),
                      key=lambda r: (-by_reading[r], r))
        readings[char] = kept
    syllables = {r for by_reading in weights.values() for r in by_reading}
    return weights, readings, syllables


def load_manual_readings():
    table = {}
    for line in READINGS.read_text(encoding="utf-8").splitlines():
        if not line.strip() or line.startswith("#"):
            continue
        fields = line.split("\t")
        if len(fields) < 2 or not is_han(fields[0]):
            raise SystemExit("人工读音表格式不对：" + line)
        if fields[1] == "-":
            table[fields[0]] = None  # 明确排除
            continue
        values = [" ".join(v.split()) for v in fields[1].split(",")]
        for value in values:
            parts = value.split()
            if len(parts) != len(fields[0]) or not all(p.isalpha() and p.islower() for p in parts):
                raise SystemExit("人工读音表读音不对：" + line)
        table[fields[0]] = values
    return table


def load_corpus(cache):
    lock = json.loads(LOCK.read_text())
    entry = lock["files"][0]
    source = cache / entry["path"]
    fetch.download_entry(entry, source, entry["path"])
    license_entry = lock["license"]
    fetch.download_entry(license_entry, ENGINE / license_entry["path"], license_entry["path"])
    names = []
    for line in source.read_text(encoding="utf-8-sig").splitlines():
        name = line.strip()
        if 2 <= len(name) <= 4 and is_han(name):
            names.append(name)
    return lock, entry, names


def build(cache):
    lock, entry, names = load_corpus(cache)
    char_weights, char_readings, syllables = load_char_readings()
    manual = load_manual_readings()
    compounds = set(COMPOUNDS) | {s for s in manual if len(s) == 2}
    surnames = collections.Counter()
    given = collections.Counter()
    for name in names:
        surname = name[:2] if name[:2] in compounds else name[:1]
        rest = name[len(surname):]
        if not rest:
            continue
        surnames[surname] += 1
        if len(rest) == 2:
            given[rest] += 1

    singles = [s for s, _ in surnames.most_common() if len(s) == 1 and manual.get(s, "") is not None]
    chosen = set(singles[:TOP_SURNAMES])
    chosen |= {s for s, v in manual.items() if v and len(s) == 1 and surnames[s] >= MANUAL_MIN_COUNT}
    chosen |= {s for s in compounds if surnames[s] >= COMPOUND_MIN_COUNT}
    by_spelling = collections.defaultdict(list)
    unresolved = []
    for surname in sorted(chosen, key=lambda s: (-surnames[s], s)):
        if surname in manual:
            values = manual[surname]
        elif len(surname) == 1 and len(char_weights.get(surname, {})) == 1:
            values = list(char_weights[surname])
        elif len(surname) == 2 and all(len(char_weights.get(c, {})) == 1 for c in surname):
            values = [" ".join(next(iter(char_weights[c])) for c in surname)]
        else:
            unresolved.append(surname)
            continue
        for value in values:
            by_spelling[value.replace(" ", "")].append((surname, surnames[surname], value))
    if unresolved:
        raise SystemExit("这些常见姓是多音字或没有读音，先在 surname_readings.tsv 里校对：" + " ".join(unresolved))

    given_by_key = collections.defaultdict(list)
    kept_names = 0
    for name, count in given.items():
        if count < GIVEN_MIN_COUNT:
            continue
        options = [char_readings.get(c) for c in name]
        if not all(options):
            continue
        variants = list(itertools.islice(itertools.product(*options), MAX_VARIANTS))
        added = False
        for parts in variants:
            key = "".join(parts)
            # 拼起来本身是一个音节的（xi+an → xian）会和单字撞，不收。
            if key in syllables:
                continue
            given_by_key[key].append((len(parts[0]), name, count))
            added = True
        kept_names += added

    lines = ["-- Generated by scripts/prepare_name_tables.py; do not hand-edit. (#38)",
             "-- Statistics from wainshine/Chinese-Names-Corpus " + lock["source"]["commit"][:7] +
             " (Apache-2.0, see licenses/Chinese-Names-Corpus-LICENSE).",
             "-- Source SHA-256 " + entry["sha256"] + "; no full names are included.",
             "-- spelling -> {surname, count, ...}; code = syllables of a compound surname.",
             "-- Readings hand-checked in scripts/name_tables/surname_readings.tsv.",
             "return {"]
    for key in sorted(by_spelling):
        rows = sorted(by_spelling[key], key=lambda r: (-r[1], r[0]))
        body = ", ".join(f'"{s}", {c}' for s, c, _ in rows)
        if " " in rows[0][2]:
            body = f'code = "{rows[0][2]}", ' + body
        lines.append(f'  {key} = {{{body}}},' if key.isidentifier() else f'  ["{key}"] = {{{body}}},')
    lines += ["}", ""]
    surname_text = "\n".join(lines)

    lines = ["-- Generated by scripts/prepare_name_tables.py; do not hand-edit. (#38)",
             "-- Two-character given names seen >= %d times in wainshine/Chinese-Names-Corpus %s" %
             (GIVEN_MIN_COUNT, lock["source"]["commit"][:7]),
             "-- (Apache-2.0, see licenses/Chinese-Names-Corpus-LICENSE). Given names only, never full names.",
             "-- spelling -> \"<first syllable length>:<name><count>,...;...\" (most frequent first);",
             "-- one group per syllable split (fangan = fang an / fan gan). Readings from 8105.dict.yaml.",
             "return {"]
    for key in sorted(given_by_key):
        groups = []
        for cut in sorted({r[0] for r in given_by_key[key]}):
            rows = sorted((r for r in given_by_key[key] if r[0] == cut), key=lambda r: (-r[2], r[1]))
            groups.append(f"{cut}:" + ",".join(f"{n}{c}" for _, n, c in rows))
        lines.append(f'  {key}="' + ";".join(groups) + '",')
    lines += ["}", ""]
    given_text = "\n".join(lines)
    stats = {"corpus_names": len(names), "surnames_in_corpus": len(surnames),
             "surnames_kept": len(chosen), "surname_spellings": len(by_spelling),
             "given_two_char_distinct": len(given), "given_kept": kept_names,
             "given_spellings": len(given_by_key)}
    return surname_text, given_text, stats


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--cache", type=Path, default=Path(tempfile.gettempdir()) / "quiettype-name-sources")
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    args.cache.mkdir(parents=True, exist_ok=True)
    surname_text, given_text, stats = build(args.cache)
    outputs = [(OUT_SURNAMES, surname_text), (OUT_GIVEN, given_text)]
    lock = json.loads(LOCK.read_text())
    if args.check:
        pinned = {o["path"]: o["sha256"] for o in lock.get("outputs", [])}
        for path, text in outputs:
            relative = str(path.relative_to(ENGINE))
            if not path.is_file() or path.read_text(encoding="utf-8") != text:
                raise SystemExit("生成结果和仓库里的不一致：" + relative)
            if pinned.get(relative) != sha256(path):
                raise SystemExit("names.lock.json 里的输出 SHA 不一致：" + relative)
        print("Name tables match pinned sources:", json.dumps(stats, ensure_ascii=False))
        return
    lock["outputs"] = []
    for path, text in outputs:
        path.write_text(text, encoding="utf-8")
        lock["outputs"].append({"path": str(path.relative_to(ENGINE)), "sha256": sha256(path),
                                "bytes": path.stat().st_size})
    LOCK.write_text(json.dumps(lock, ensure_ascii=False, indent=2) + "\n")
    print(json.dumps({**stats, "outputs": lock["outputs"]}, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
