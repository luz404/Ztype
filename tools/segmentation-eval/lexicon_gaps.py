#!/usr/bin/env python3
"""#83 词库缺词排查：评测里的错有多少是「标准答案里的词不在词库」。Original code, MIT.

输入是 prefix_eval.py run 的明细（前缀、标准、首选、对不对、首屏第几位）。对每个首选错的前缀：
  1. 标准和首选逐字对齐（difflib），标准一侧不一样的字 = 出错的字；
  2. 出错的字在标准里有没有被一个词库词（2–4 字窗口，engine/share 的 quiet_lexicon 全部词表）盖住；
     全盖住 = 词库里有这些词，错在排序 / 语法模型（「不是缺词」）；
     有字没被任何词盖住 = 标准在这儿只能由单字拼出来；
  3. 缺词再按独立词表分两类：独立词表（--ref，例：jieba 词典、zhwiktionary 标题）里有这个词 = 「真缺词」
     （公认的词，雾凇没收）；独立词表都没有 = 「组合」（动补 / 动宾 / 人名等，只能由单字拼）。
  只有「首选在这儿用了一个词库词、标准同位置的几个字不成词」才算缺词（验完 ↔ 演完）；
  只是单字换单字（它 ↔ 他、乐 ↔ 了）算「不是缺词」（排序问题）。
整句 = 每句最后一个前缀（打完整句）。只读评测集，不往任何词表写东西。

  python3 tools/segmentation-eval/lexicon_gaps.py base.tsv [--share engine/share] [--ref jieba_dict.txt ...] [--top 60]
"""
import argparse
import collections
import difflib
import json
import os

HERE = os.path.dirname(os.path.abspath(__file__))
PROJECT = os.path.abspath(os.path.join(HERE, "..", ".."))
TABLES = ["quiet_terms", "cn_dicts/8105", "cn_dicts/base", "cn_dicts/ext", "cn_dicts/tencent", "quiet_domain",
          "quiet_colloquial"]
# 首选里常见的单字虚词：挑「缺的词」时不和它们配对。
FUNCTION = set("的了是我你他她它们在有不也就都和与及而啊吗呢吧呀哦嘛么着过地得这那个一")


def dict_words(path):
    words = set()
    body = False
    with open(path, encoding="utf-8") as f:
        for line in f:
            if not body:
                body = line.strip() == "..."
                continue
            if line and not line.startswith("#"):
                word = line.split("\t", 1)[0].strip()
                if word:
                    words.add(word)
    return words


def lexicon(share, extra=()):
    words = set()
    for name in list(TABLES) + list(extra):
        path = os.path.join(share, name + ".dict.yaml")
        if os.path.exists(path):
            words |= dict_words(path)
    return {w for w in words if 2 <= len(w) <= 8}


def ref_words(path):
    words = set()
    with open(path, encoding="utf-8") as f:
        for line in f:
            word = line.split()[0] if line.strip() else ""
            if 2 <= len(word) <= 8:
                words.add(word)
    return words


def covered(text, i, words):
    for n in (2, 3, 4):
        for s in range(max(0, i - n + 1), min(i, len(text) - n) + 1):
            if text[s:s + n] in words:
                return True
    return False


def analyse(gold, first, words):
    """首选错的地方是不是「首选用了一个词库词、标准在同一位置的字不成词」。返回缺词列表；空 = 不是缺词。

    标准和首选逐字对齐（difflib；等长的替换一一对应）。首选里每个盖住出错字的词库词（2–4 字），
    换成标准里同位置的字：这几个字不是词库词、而且标准里出错的字没被任何词库词盖住 → 缺词（例：首选
    「演完」↔ 标准「验完」）。对不齐的（切分不同，提案 ↔ 甜）退回：标准里出错的字没被词盖住、首选那段
    有词库词 → 缺词，取含这个字、虚字少的 2 字窗口。
    """
    opcodes = difflib.SequenceMatcher(None, gold, first, autojunk=False).get_opcodes()
    to_gold = {}
    gold_diff, first_diff = set(), set()
    loose = []
    for tag, i1, i2, j1, j2 in opcodes:
        if tag == "equal" or (tag == "replace" and i2 - i1 == j2 - j1):
            for k in range(j2 - j1):
                to_gold[j1 + k] = i1 + k
        if tag != "equal":
            gold_diff.update(range(i1, i2))
            first_diff.update(range(j1, j2))
            if not (tag == "replace" and i2 - i1 == j2 - j1):
                loose.append((i1, i2, j1, j2))
    gaps = []
    uncovered = {i for i in gold_diff if i < len(gold) and not covered(gold, i, words)}
    if not uncovered:
        return gaps
    for n in (2, 3, 4):
        for s in range(0, len(first) - n + 1):
            span = range(s, s + n)
            if first[s:s + n] not in words or not any(j in first_diff for j in span):
                continue
            mapped = [to_gold.get(j) for j in span]
            if None in mapped or mapped[-1] - mapped[0] != n - 1:
                continue
            counterpart = gold[mapped[0]:mapped[-1] + 1]
            if counterpart in words or not any(i in uncovered for i in range(mapped[0], mapped[-1] + 1)):
                continue
            if not any(g in counterpart or counterpart in g for g in gaps):
                gaps.append(counterpart)
    for i1, i2, j1, j2 in loose:
        if not any(covered(first, j, words) for j in range(j1, j2)):
            continue
        for i in range(i1, i2):
            if i not in uncovered or any(gold.find(g) <= i < gold.find(g) + len(g) for g in gaps if g in gold):
                continue
            starts = [t for t in (i - 1, i) if 0 <= t and t + 2 <= len(gold)]
            starts.sort(key=lambda t: (sum(c in FUNCTION for c in gold[t:t + 2]), (t if t != i else t + 1) not in gold_diff))
            word = gold[starts[0]:starts[0] + 2] if starts else gold[i]
            if word not in gaps:
                gaps.append(word)
    return gaps


def read_rows(path):
    rows = []
    with open(path, encoding="utf-8") as f:
        for line in f:
            prefix, gold, first, hit = line.rstrip("\n").split("\t")[:4]
            rows.append((prefix, gold, first, hit == "1"))
    return rows


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("tsv", help="prefix_eval.py run 的输出")
    ap.add_argument("--share", default=os.path.join(PROJECT, "engine", "share"))
    ap.add_argument("--extra-table", action="append", default=[], help="额外算进词库的表名（例：quiet_spoken）")
    ap.add_argument("--ref", action="append", default=[], help="独立词表（每行第一列是词）")
    ap.add_argument("--top", type=int, default=60)
    ap.add_argument("--json", help="把缺词频次写成 JSON")
    a = ap.parse_args()
    words = lexicon(a.share, a.extra_table)
    refs = set()
    for path in a.ref:
        refs |= ref_words(path)
    rows = read_rows(a.tsv)
    last = [i + 1 == len(rows) or len(rows[i + 1][0]) == 1 for i in range(len(rows))]
    stats = {"prefix": collections.Counter(), "sentence": collections.Counter()}
    gap_prefix = collections.Counter()
    gap_sentence = collections.Counter()
    gold_has_gap_ok = 0
    for i, (prefix, gold, first, hit) in enumerate(rows):
        kind = "sentence" if last[i] else None
        if hit:
            stats["prefix"]["对"] += 1
            if kind:
                stats["sentence"]["对"] += 1
                # 标准里有没被词盖住的字、引擎照样拼对了（单字拼得出来）
                if any(not covered(gold, k, words) for k in range(len(gold))) and len(gold) >= 2:
                    gold_has_gap_ok += 1
            continue
        gaps = analyse(gold, first, words)
        if not gaps:
            label = "不是缺词"
        elif any(g in refs for g in gaps):
            label = "真缺词"
        else:
            label = "组合"
        stats["prefix"][label] += 1
        for g in gaps:
            gap_prefix[g] += 1
        if kind:
            stats["sentence"][label] += 1
            for g in gaps:
                gap_sentence[g] += 1
    summary = {k: dict(v) for k, v in stats.items()}
    summary["sentence_right_with_uncovered_chars"] = gold_has_gap_ok
    summary["distinct_gap_words_sentence"] = len(gap_sentence)
    summary["distinct_gap_words_in_ref_sentence"] = sum(1 for g in gap_sentence if g in refs)
    print(json.dumps(summary, ensure_ascii=False))
    print(f"--- 整句错里的缺词（前 {a.top}；* = 独立词表里有）---")
    for g, n in gap_sentence.most_common(a.top):
        print(f"{g}{'*' if g in refs else ''}\t{n}\t前缀 {gap_prefix[g]}")
    if a.json:
        with open(a.json, "w", encoding="utf-8") as f:
            json.dump({"summary": summary,
                       "sentence": [[g, n, g in refs] for g, n in gap_sentence.most_common()],
                       "prefix": [[g, n, g in refs] for g, n in gap_prefix.most_common()]}, f, ensure_ascii=False, indent=1)


if __name__ == "__main__":
    main()
