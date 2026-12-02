#!/usr/bin/env python3
"""Require identical native syllable IDs/entries for the read-only alias.

Pinned librime 1.17.0 Table Metadata stores format[32], then uint32_t
dict_file_checksum. The alias name changes that source checksum only. All
other bytes, including the complete syllabary and coded entries, must match.
Source: https://github.com/rime/librime/blob/1.17.0/src/rime/dict/table.h
"""
import hashlib
import sys
from pathlib import Path


def verify(main, alias):
    main, alias = Path(main), Path(alias)
    assert main.stat().st_size == alias.stat().st_size > 36, "Alias table size differs"
    digest = hashlib.sha256()
    with main.open("rb") as original, alias.open("rb") as fallback:
        header = original.read(32)
        assert header == fallback.read(32), "Alias format differs"
        assert header.startswith(b"Rime::Table/4.0\0"), "Unexpected table ABI"
        digest.update(header)
        original.read(4)
        fallback.read(4)
        while block := original.read(1024 * 1024):
            assert block == fallback.read(len(block)), "Alias native code/entry bytes differ"
            digest.update(block)
        assert not fallback.read(1)
    return digest.hexdigest()


if __name__ == "__main__":
    if len(sys.argv) != 3:
        raise SystemExit("Usage: verify_phonetic_table.py SHARED_DATA_DIR USER_DATA_DIR")
    shared, user = (Path(value) for value in sys.argv[1:])
    tables = []
    for name in ("quiet_lexicon", "quiet_pinyin.phonetic"):
        relative = Path("build") / (name + ".table.bin")
        tables.append(user / relative if (user / relative).is_file() else shared / relative)
    print("PASS: phonetic alias native table bytes match except source checksum; "
          + "normalized SHA-256=" + verify(*tables))
