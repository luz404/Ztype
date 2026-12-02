#!/usr/bin/env python3
"""Build offline English/mixed resources from the bundled pinned dictionaries.

No network or personal profile access. Inputs retain upstream attribution.
"""
import json
from pathlib import Path
import re

SHARE = Path(__file__).resolve().parents[1] / "engine" / "share"


def rows(path):
    for line in path.read_text(encoding="utf-8").splitlines():
        if line and not line.startswith("#") and "\t" in line:
            parts = line.split("\t")
            if len(parts) >= 2:
                yield parts[0], parts[1], parts[2] if len(parts) > 2 else ""


mixed = sorted({(text, code.lower()) for text, code, _ in rows(SHARE / "en_dicts/cn_en.txt")})
mixed_header = """# Generated from pinned Rime Ice en_dicts/cn_en.txt (GPL-3.0).
# Changes: lowercase lookup codes and remove identical text/code pairs.
# Regenerate: python3 scripts/generate_english_resources.py
---
name: quiet_mixed
version: '0.5.0'
sort: by_weight
...
"""
(SHARE / "quiet_mixed.dict.yaml").write_text(
    mixed_header + "".join(f"{text}\t{code}\n" for text, code in mixed), encoding="utf-8")

# The correction index contains English output only. Mixed Chinese phrases must
# never be inferred from approximate Latin input by this translator.
words = {}
for path in [SHARE / "quiet_english_terms.dict.yaml", SHARE / "en_dicts/en_ext.dict.yaml", SHARE / "en_dicts/en.dict.yaml"]:
    for text, code, weight in rows(path):
        code = code.lower()
        if not re.fullmatch(r"[a-z]{5,24}", code) or not text.isascii() or not re.search(r"[A-Za-z]", text):
            continue
        if code not in words:
            words[code] = (text, int(weight) if weight.isdigit() else 1)

lua_header = """-- Generated offline lookup from pinned Rime Ice en/en_ext (GPL-3.0)
-- and QuietType's separately attributed editorial capitalization overlay.
-- Regenerate: python3 scripts/generate_english_resources.py
return {
"""
lua = lua_header + "".join(
    f"[{json.dumps(code)}]={{{json.dumps(text)}, {weight}}},\n"
    for code, (text, weight) in sorted(words.items())) + "}\n"
(SHARE / "lua").mkdir(exist_ok=True)
(SHARE / "lua/quiet_english_words.lua").write_text(lua, encoding="utf-8")
print(json.dumps({"mixed_phrase_codes": len(mixed), "english_correction_codes": len(words)}))
