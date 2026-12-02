#!/usr/bin/env python3
"""Build a bounded native Rime spelling graph from the bundled public syllabary.

No word, sentence, personal dictionary, or network lookup is involved. Corrected
spellings keep their native Rime phonetic code and correction penalty, allowing
normal candidate selection and user-dictionary learning.
"""
import argparse
import hashlib
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / "engine/share/cn_dicts/8105.dict.yaml"
OUTPUT = ROOT / "engine/share/quiet_spelling.yaml"
TAILS_OUTPUT = ROOT / "engine/share/lua/quiet_correction_tails.lua"
LEGAL_OUTPUT = ROOT / "engine/share/lua/quiet_correction_legal.lua"
PHONETIC_OUTPUT = ROOT / "engine/share/quiet_phonetic_spelling.yaml"
ALIAS_OUTPUT = ROOT / "engine/share/quiet_pinyin.phonetic.dict.yaml"


def public_syllables():
    source = SOURCE.read_bytes()
    syllables = set()
    for line in source.decode("utf-8").splitlines():
        fields = line.split("\t")
        if len(fields) >= 3 and re.fullmatch("[a-z]+", fields[1]):
            syllables.add(fields[1])
    return source, syllables


# #63 错拼按类型给代价。数字是在 native 的 fuzz / correction 之外再加几次 log(0.5)，由
# tools/correction-eval 的「打错」评测和前缀评测定，见 docs/技术评估/62-63-纠错守门和错拼代价.md
# （评测上按类型再加代价都不赚：漏字母 +1 档就改坏 33 个正确前缀，所以四类都取 0）。
TYPE_STEPS = {"neighbor": 0, "swap": 0, "repeat": 0, "omit": 0}
# 九宫格邻键：Ztype 只有 26 键，没有九宫格。将来加九宫格时，
# 九宫格的邻键错拼单独成一类，放在这里，代价至少和 omit 一样重。
T9_NEIGHBOR_STEPS = None
# 错拼串正好是某个合法音节的开头（zho 是 zhong / zhou 的开头）时，打在输入末尾会让 librime
# 不再做补全（整串都「认得」了），打字中途的 zho 就被纠成「只」。"own"：只留漏字母后正好是
# 自己开头的（zhon → zhong，和补全同一个音节）；"none"：都不要；"all"：都留（0.14 的做法）。
KEEP_PREFIX_TYPOS = "own"
# 可能和后一个音节接上的错拼（native correction 那一档）再加几次 log(0.5)。
BOUNDARY_STEPS = 0
# #69 合法音节纠错：错拼结果本身也是合法音节（dai 打成 dia：zhegejingdia → 这个惊呆）。
# Ztype 先只放开 LEGAL_TYPES 里的类型（评测定，见
# docs/技术评估/69-合法音节换位纠错.md），两边都至少 3 个字母（an/na、en/ne、er/re 太短不做）。
# 这类错拼不新增拼写串（dia 本来就是音节），切分不变、补全不变，只是 dia 这个拼写多认一个音节 dai，
# 所以 0.15 去掉「别的音节开头」那条（zho）的理由管不到它们。
# 代价：native LEGAL_NATIVE 那一档，再加 LEGAL_STEPS 次 log(0.5)。
LEGAL_TYPES = {"swap"}
LEGAL_NATIVE = "correction"
LEGAL_STEPS = 4


def legal_letter_pairs(spoken):
    """#63 白名单，全部由音节表推出（不用任何外部表）。

    swap：拼音里合法的相邻字母转移 = 音节内部相邻两字母 + 前一音节末字母接后一音节首字母。
    insert：漏掉的字母两边的一对字母，中间补一个字母能成为某个音节的一段（a?c）。
    Ztype 按音节生成错拼，生成出来的换位 / 漏字母本来就落在白名单里；白名单显式写出来、
    写进文件头，保证以后改生成规则（比如跨音节）时也不越界。
    """
    intra = {(s[i], s[i + 1]) for s in spoken for i in range(len(s) - 1)}
    cross = {(a[-1], b[0]) for a in spoken for b in spoken}
    skip = {(s[i], s[i + 2]) for s in spoken for i in range(len(s) - 2)}
    return intra | cross, skip


def correction_edges():
    """(source, syllables, swap_pairs, insert_pairs, {(syllable, typo): (type, native kind)})."""
    source, syllables = public_syllables()
    # These conventional u/v spellings are accepted below without a penalty.
    valid = set(syllables)
    for syllable in syllables:
        if re.fullmatch("[nl]ve", syllable):
            valid.add(syllable.replace("v", "u"))
        if re.match("[jqxy]u", syllable):
            valid.add(syllable[0] + "v" + syllable[2:])

    # A typo must not steal a valid segmentation, including one that spans the
    # preceding syllable boundary. For example, replacing quan with wuan would
    # collide with wu+an; replacing rou with rpu would collide with er+pu after e.
    # These are consequences of the syllabary, not word-specific exceptions.
    spoken = valid - {"hm", "m", "n", "ng"}
    extensions = {long[len(short):] for short in spoken for long in spoken
                  if len(long) > len(short) and long.startswith(short)}

    def parses_normally(text):
        reachable = {0}
        for start in range(len(text)):
            if start in reachable:
                for end in range(start + 1, len(text) + 1):
                    if text[start:end] in spoken:
                        reachable.add(end)
        return len(text) in reachable

    def collides_with_normal_spelling(typo):
        return parses_normally(typo) or any(
            typo.startswith(extension) and len(typo) > len(extension)
            and parses_normally(typo[len(extension):])
            for extension in extensions)

    prefixes = {word[:end] for word in spoken for end in range(1, len(word))}

    def can_finish_normally(text):
        """Could a following key complete a normal syllable at the right edge?"""
        reachable = {0}
        for start in range(len(text)):
            if start not in reachable:
                continue
            if text[start:] in prefixes:
                return True
            for end in range(start + 1, len(text) + 1):
                if text[start:end] in spoken:
                    reachable.add(end)
        return len(text) in reachable

    def may_overlap_following_boundary(typo):
        return can_finish_normally(typo) or any(
            typo.startswith(extension) and len(typo) > len(extension)
            and can_finish_normally(typo[len(extension):])
            for extension in extensions)

    neighbors = {}
    for row in ("qwertyuiop", "asdfghjkl", "zxcvbnm"):
        for index, letter in enumerate(row):
            neighbors[letter] = row[max(0, index - 1):index] + row[index + 1:index + 2]

    swap_pairs, insert_pairs = legal_letter_pairs(spoken)
    edges = {}  # (syllable, typo) -> (error type, native kind, legal)
    for syllable in syllables:
        if len(syllable) < 3:
            continue  # Short syllables/initials are too ambiguous to expand.
        alternatives = {}
        for index, letter in enumerate(syllable):
            if index + 1 < len(syllable) and (letter, syllable[index + 1]) in swap_pairs:
                alternatives.setdefault(syllable[:index] + syllable[index + 1] + letter + syllable[index + 2:], "swap")
            alternatives.setdefault(syllable[:index] + letter + syllable[index:], "repeat")
            # Never infer a missing initial. The engine re-inserts the omitted
            # letter between the previous and the next key (#63 whitelist).
            following = syllable[index + 1] if index + 1 < len(syllable) else None
            if index > 0 and (following is None or (syllable[index - 1], following) in insert_pairs):
                alternatives.setdefault(syllable[:index] + syllable[index + 1:], "omit")
            for neighbor in neighbors.get(letter, ""):
                alternatives.setdefault(syllable[:index] + neighbor + syllable[index + 1:], "neighbor")
        for typo, kind in alternatives.items():
            if len(typo) >= 3 and typo in spoken:
                # #69: the typo is itself a legal syllable. No new spelling string is
                # added, so segmentation and completion are unchanged.
                if kind in LEGAL_TYPES:
                    edges[(syllable, typo)] = (kind, LEGAL_NATIVE, True)
                continue
            # Excluding every canonical source also prevents rule chaining:
            # a generated typo cannot be input to another correction rule.
            if typo in prefixes and not (KEEP_PREFIX_TYPOS == "all" or
                                         (KEEP_PREFIX_TYPOS == "own" and syllable.startswith(typo))):
                continue
            if len(typo) >= 3 and typo not in valid and not collides_with_normal_spelling(typo):
                native = "correction" if may_overlap_following_boundary(typo) else "fuzz"
                edges[(syllable, typo)] = (kind, native, False)
    return source, syllables, swap_pairs, insert_pairs, edges


def generated_text():
    source, syllables, swap_pairs, insert_pairs, edges = correction_edges()
    counts = {kind: sum(1 for k, _, _ in edges.values() if k == kind) for kind in TYPE_STEPS}
    legal = {kind: sum(1 for k, _, l in edges.values() if k == kind and l) for kind in TYPE_STEPS}
    lines = [
        "# Generated by scripts/generate_pinyin_corrections.py; do not hand-edit.",
        "# Public syllabary: pinned Rime Ice cn_dicts/8105.dict.yaml (GPL-3.0).",
        f"# Source SHA-256: {hashlib.sha256(source).hexdigest()}",
        f"# {len(syllables)} syllables; {len(edges)} bounded, single-edit correction edges:",
        "# " + ", ".join(f"{kind} {counts[kind]}" for kind in TYPE_STEPS) + ".",
        "# #69 of which the typo is itself a legal syllable (native " + LEGAL_NATIVE + f" +{LEGAL_STEPS}): "
        + ", ".join(f"{kind} {legal[kind]}" for kind in TYPE_STEPS) + ".",
        "# Requires librime >= 1.17 derive/.../.../correction support.",
        "# Paths isolated from both normal syllable boundaries use native fuzz (0.5).",
        "# Paths that could overlap a following syllable keep correction (0.01).",
        "# This lets complete typos beat speculative initials without stealing clean pinyin.",
        "# Same-row neighbor, adjacent swap, repeated key, or omitted noninitial key.",
        f"# Swaps only on the {len(swap_pairs)} legal pinyin letter transitions; omissions only",
        f"# where the gap is one of the {len(insert_pairs)} legal letter-skip pairs or a syllable end.",
        "# #63 per-type cost: each typo is spelled in UPPERCASE first (so no rule can chain",
        "# on it: one error per syllable), then each trailing ~ costs one more log(0.5):",
        "# " + ", ".join(f"{kind} +{steps}" for kind, steps in TYPE_STEPS.items()) + ".",
        "# No expansion of short initials or correction chaining.",
        "# Other typos that parse as valid pinyin (incl. preceding-boundary overlap) are excluded.",
        "algebra:",
        "  - erase/^hm$/",
        "  - erase/^m$/",
        "  - erase/^n$/",
        "  - erase/^ng$/",
        "  - abbrev/^([a-z]).+$/$1/",
        "  - abbrev/^([zcs]h).+$/$1/",
        "  - derive/^([nl])ve$/$1ue/",
        "  - derive/^([jqxy])u/$1v/",
        "  - derive/^([nl])ue$/$1ve/",
        "  - derive/^([jqxy])v/$1u/",
    ]
    for (syllable, typo), (kind, native, is_legal) in sorted(edges.items()):
        extra = TYPE_STEPS[kind] + (LEGAL_STEPS if is_legal else BOUNDARY_STEPS if native == "correction" else 0)
        lines.append(f"  - derive/^{syllable}$/{typo.upper()}{'~' * extra}/{native}")
    # Peel one ~ per round; Rime adds each round's log(0.5) to the spelling.
    # Intermediate spellings that still carry a ~ are erased, then lowercased.
    steps = max(TYPE_STEPS.values()) + max(BOUNDARY_STEPS, LEGAL_STEPS)
    lines += ["  - fuzz/^([A-Z]+)~(~*)$/$1$2/"] * steps
    if steps:
        lines.append("  - erase/^[A-Z]+~+$/")
    lines.append("  - xlit/ABCDEFGHIJKLMNOPQRSTUVWXYZ/abcdefghijklmnopqrstuvwxyz/")
    return "\n".join(lines) + "\n"


def tails_text():
    """#62 守门用：可能和后一个音节接上的错拼串（native correction 那一档）。

    这些串打在输入末尾时，多半是还没打完、后面的字母是下一个字的开头（chengg = cheng + g…，
    diann = dian + n…），不是打错。quiet_correction_guard 只在输入末尾用它。
    """
    source, _, _, _, edges = correction_edges()
    tails = sorted({typo for (_, typo), (_, native, is_legal) in edges.items()
                    if native == "correction" and not is_legal})
    lines = ["-- Generated by scripts/generate_pinyin_corrections.py; do not hand-edit.",
             f"-- Source SHA-256: {hashlib.sha256(source).hexdigest()}",
             f"-- {len(tails)} keyboard-typo spellings that could also be the start of the next syllable.",
             "return {"]
    for index in range(0, len(tails), 8):
        lines.append("  " + " ".join(f'{t}=true,' for t in tails[index:index + 8]))
    lines.append("}")
    return "\n".join(lines) + "\n"


def legal_text():
    """#69 守门用：本身就是合法音节的错拼串（dia 也是 dai 的换位）。

    quiet_correction_guard 认出「首位纠错里有一段是合法音节」，按 LEGAL_FIRST 决定排第几。
    值 "open"：这个串也是更长音节的开头（dia → dian / diao），打在输入末尾时多半是还没打完。
    """
    source, syllables, _, _, edges = correction_edges()
    legal = sorted({typo for (_, typo), (_, _, is_legal) in edges.items() if is_legal})
    opens = {typo for typo in legal if any(s != typo and s.startswith(typo) for s in syllables)}
    lines = ["-- Generated by scripts/generate_pinyin_corrections.py; do not hand-edit.",
             f"-- Source SHA-256: {hashlib.sha256(source).hexdigest()}",
             f"-- {len(legal)} keyboard-typo spellings that are themselves legal syllables (#69).",
             "return {"]
    for index in range(0, len(legal), 8):
        lines.append("  " + " ".join(t + ('="open",' if t in opens else "=true,") for t in legal[index:index + 8]))
    lines.append("}")
    return "\n".join(lines) + "\n"


# #54 default-off pronunciation contrasts (switches checked in lua/quiet_phonetic.lua).
# f/h: the same final after either initial (fan/han), plus the f <-> hu readings
# common in southern speech (fei/hui, fen/hun, feng/hong). Keep this table equal
# to FH_HU in quiet_phonetic.lua.
FH_HU = {"fa": "hua", "fan": "huan", "fang": "huang", "fei": "hui", "fen": "hun",
         "feng": "hong", "fo": "huo", "fu": "hu"}
FH_HU.update({target: source for source, target in list(FH_HU.items())})


def optional_alternates(syllable):
    found = set()
    if syllable[0] in "fh":
        found.add(("h" if syllable[0] == "f" else "f") + syllable[1:])
        if syllable in FH_HU:
            found.add(FH_HU[syllable])
    if syllable[0] in "rl":
        found.add(("l" if syllable[0] == "r" else "r") + syllable[1:])
    if syllable in ("huang", "wang"):
        found.add("wang" if syllable == "huang" else "huang")
    found.discard(syllable)
    return found


def phonetic_text():
    """A separate whole-syllable prism; never broaden the main sentence graph.

    Only one named pronunciation contrast is available per syllable.
    Uppercase intermediate spellings prevent a generated reading being input to
    another derive rule. There are no initials, completion or keyboard edits.
    Native fuzz is confined to the read-only fallback translator, where only
    bounded complete dictionary Phrases survive; it cannot change main decoding.
    """
    source, syllables = public_syllables()
    pairs = set()
    for syllable in syllables:
        alternate = None
        if syllable.startswith(("zh", "ch", "sh")):
            alternate = syllable[0] + syllable[2:]
        elif syllable[0] in "zcs":
            alternate = syllable[0] + "h" + syllable[1:]
        elif syllable[0] in "nl":
            alternate = ("l" if syllable[0] == "n" else "n") + syllable[1:]
        if (alternate in syllables and len(syllable) >= 2
                and len(alternate) >= 2):
            pairs.add((syllable, alternate))
        # Front/back nasal contrasts include an/ang, en/eng, in/ing and
        # their medial forms (ian/iang, uan/uang). Require two public syllables;
        # do not synthesize invalid finals such as on/ong or un/ung.
        nasal = syllable[:-1] if syllable.endswith("ng") else (syllable + "g" if syllable.endswith("n") else None)
        if nasal in syllables and len(syllable) >= 2 and len(nasal) >= 2:
            pairs.add((syllable, nasal))
        for alternate in optional_alternates(syllable):
            if alternate in syllables and len(syllable) >= 2 and len(alternate) >= 2:
                pairs.add((syllable, alternate))
    lines = [
        "# Generated by scripts/generate_pinyin_corrections.py; do not hand-edit.",
        "# Public syllabary: pinned Rime Ice cn_dicts/8105.dict.yaml (GPL-3.0).",
        f"# Source SHA-256: {hashlib.sha256(source).hexdigest()}",
        f"# {len(pairs)} complete-syllable edges: z/zh, c/ch, s/sh, n/l, front/back nasals;",
        "# default-off f/h (incl. f/hu), r/l and huang/wang (#54).",
        "# Used ONLY by quiet_phonetic, not by the main sentence translator.",
        "# No abbreviations, keyboard-typo composition, or recursive derivation.",
        "algebra:",
        "  - erase/^hm$/", "  - erase/^m$/",
        "  - erase/^n$/", "  - erase/^ng$/",
    ]
    lines += [f"  - derive/^{source}$/{target.upper()}/fuzz"
              for source, target in sorted(pairs)]
    lines.append("  - xlit/ABCDEFGHIJKLMNOPQRSTUVWXYZ/abcdefghijklmnopqrstuvwxyz/")
    return "\n".join(lines) + "\n"


def alias_dictionary_text():
    # The main user dictionary is named quiet_pinyin. Native Memory recognizes
    # dictionary language prefixes, so this read-only alias has that same
    # language without opening a second writable user database. Keep imports
    # and their order identical: native syllable IDs must match the main table.
    original = (ROOT / "engine/share/quiet_lexicon.dict.yaml").read_text()
    assert original.count("name: quiet_lexicon\n") == 1
    return ("# Generated read-only phonetic alias; same imports/code IDs as quiet_lexicon.\n"
            + original.replace("name: quiet_lexicon\n", "name: quiet_pinyin.phonetic\n"))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", help="verify the shipped resource without changing it")
    parser.add_argument("--share", help="experiment / test only: write into this engine/share copy instead")
    parser.add_argument("--legal", help="experiment only: #69 LEGAL_TYPES, e.g. swap,neighbor or none")
    parser.add_argument("--legal-native", choices=("fuzz", "correction"), help="experiment only: #69 LEGAL_NATIVE")
    parser.add_argument("--legal-steps", type=int, help="experiment only: #69 LEGAL_STEPS")
    parser.add_argument("--steps", help="experiment only: override TYPE_STEPS, e.g. neighbor=0,swap=1,repeat=1,omit=2")
    args = parser.parse_args()
    if args.check and (args.legal is not None or args.legal_native or args.legal_steps is not None):
        raise SystemExit("--legal* are for experiments; --check verifies the shipped settings")
    if args.legal is not None:
        LEGAL_TYPES.clear()
        LEGAL_TYPES.update(t for t in args.legal.split(",") if t and t != "none")
        if LEGAL_TYPES - set(TYPE_STEPS):
            raise SystemExit("unknown legal type")
    if args.legal_native:
        global LEGAL_NATIVE
        LEGAL_NATIVE = args.legal_native
    if args.legal_steps is not None:
        global LEGAL_STEPS
        LEGAL_STEPS = args.legal_steps
    if args.steps:
        if args.check:
            raise SystemExit("--steps is for experiments; --check verifies the shipped TYPE_STEPS")
        for item in args.steps.split(","):
            kind, value = item.split("=")
            if kind not in TYPE_STEPS:
                raise SystemExit(f"unknown type {kind}")
            TYPE_STEPS[kind] = int(value)
    if args.share:
        if args.check:
            raise SystemExit("--share is for experiments; --check verifies the shipped resources")
        global OUTPUT, TAILS_OUTPUT, LEGAL_OUTPUT, PHONETIC_OUTPUT, ALIAS_OUTPUT
        share = Path(args.share)
        OUTPUT, PHONETIC_OUTPUT, ALIAS_OUTPUT = (share / OUTPUT.name, share / PHONETIC_OUTPUT.name,
                                                 share / ALIAS_OUTPUT.name)
        TAILS_OUTPUT, LEGAL_OUTPUT = share / "lua" / TAILS_OUTPUT.name, share / "lua" / LEGAL_OUTPUT.name
    resources = {OUTPUT: generated_text(), TAILS_OUTPUT: tails_text(), LEGAL_OUTPUT: legal_text(),
                 PHONETIC_OUTPUT: phonetic_text(),
                 ALIAS_OUTPUT: alias_dictionary_text()}
    if args.check:
        for path, text in resources.items():
            if not path.exists() or path.read_text() != text:
                raise SystemExit(f"Pinyin resource is stale; regenerate {path.name}.")
        print("PASS: deterministic keyboard correction, phonetic prism and dictionary alias")
    else:
        for path, text in resources.items():
            path.write_text(text)
            print(path)


if __name__ == "__main__":
    main()
