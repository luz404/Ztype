#!/usr/bin/env python3
"""Compile a local CC-CEDICT snapshot into exact Chinese-candidate glosses.

Script: MIT. Generated dictionary, editorial additions and source data:
CC BY-SA 4.0. No network access, LLM translation, pinyin-only lookup, or
word-by-word sentence translation is performed by this pipeline.
"""
import argparse
from collections import defaultdict
import gzip
import hashlib
import json
from pathlib import Path
import re
import sys

PROJECT = Path(__file__).resolve().parents[1]
DOWNLOAD_URL = 'https://www.mdbg.net/chinese/export/cedict/cedict_1_0_ts_utf-8_mdbg.txt.gz'
SOURCE_URL = 'https://www.mdbg.net/chinese/dictionary?page=cedict'
FORMAT_URL = 'https://cc-cedict.org/wiki/syntax_v2'
LICENSE_URL = 'https://creativecommons.org/licenses/by-sa/4.0/'
ENTRY = re.compile(r'^(\S+) (\S+) (\[\[?.*?\]\]?) /(.*)/$')
CHINESE = r'\u3400-\u9fff\U00020000-\U0003134f'
REFERENCE = re.compile(r'([' + CHINESE + r']+)(?:\|([' + CHINESE + r']+))?\[\[?[^\]]+\]\]?')
REFERENCE_ONLY = re.compile(r'^(?:old |archaic |ancient |Japanese |simplified )?(?:variant of|form of|same as|see also|see|used in|also written|erhua variant of|erhua form of)\s+[' + CHINESE + r']', re.I)
META_ONLY = re.compile(r'^(?:CL:|Taiwan pr\.|also pr\.|also pronounced|old pr\.)', re.I)
MAX_SENSES = 3
MAX_GLOSS_LENGTH = 220
MAX_SENSE_LENGTH = 180

def json_bytes(value):
    return (json.dumps(value, ensure_ascii=False, separators=(',', ':'), sort_keys=True) + '\n').encode('utf-8')

def sha(data):
    return hashlib.sha256(data).hexdigest()

def normalize_pinyin(pinyin):
    # Canonical identity retains tone and case: Wang2 and wang2 are distinct
    # proper-name and lexical entries in CC-CEDICT. v1/v2 spacing is equivalent.
    return re.sub(r'\s+', '', pinyin.replace('ü', 'u:')).strip()

def parse_source(source_text):
    records = {}
    headers = []
    errors = []
    total = 0
    for line_number, line in enumerate(source_text.splitlines(), 1):
        if not line or line.startswith('#'):
            if line.startswith('#'):
                headers.append(line)
            continue
        total += 1
        matched = ENTRY.fullmatch(line)
        if not matched:
            errors.append({'line': line_number, 'text': line})
            continue
        traditional, simplified, bracketed, definition = matched.groups()
        pinyin = bracketed.strip('[]')
        key = (traditional, simplified, normalize_pinyin(pinyin))
        if key not in records:
            records[key] = {'traditional': traditional, 'simplified': simplified,
                            'pinyin': pinyin, 'senses': []}
        for sense in definition.split('/'):
            if sense and sense not in records[key]['senses']:
                records[key]['senses'].append(sense)
    if errors:
        raise ValueError('Unparsed CC-CEDICT entries: ' + json.dumps(errors[:5], ensure_ascii=False))
    return list(records.values()), headers, total

def compact_synonyms(sense):
    # CC-CEDICT uses / between senses and ; between equivalent glosses.
    # Keep qualifiers and never split semicolons within a parenthetical.
    depth = 0
    parts = []
    start = 0
    for i, char in enumerate(sense):
        if char in '([':
            depth += 1
        elif char in ')]':
            depth = max(depth - 1, 0)
        elif char == ';' and depth == 0:
            parts.append(sense[start:i].strip())
            start = i + 1
    parts.append(sense[start:].strip())
    # Retain up to three synonyms in one sense. This matters for e.g. 权限,
    # whose single sense includes scope of authority and access privileges.
    selected = []
    for part in parts[:3]:
        if len('; '.join(selected + [part])) > MAX_SENSE_LENGTH:
            break
        selected.append(part)
    if not selected:
        return sense.strip()
    result = '; '.join(selected)
    if len(selected) < len(parts):
        result += '; …'
    return result

def compact_sense(sense):
    if META_ONLY.match(sense) or REFERENCE_ONLY.match(sense):
        return None
    # Human-readable references keep their exact Chinese headword while removing
    # CEDICT's dictionary markup. Context labels and disambiguators are retained.
    cleaned = REFERENCE.sub(lambda m: m.group(2) or m.group(1), sense)
    cleaned = re.sub(r'\s+', ' ', compact_synonyms(cleaned)).strip()
    if not re.search('[A-Za-z]', cleaned) or len(cleaned) > MAX_SENSE_LENGTH:
        return None
    return cleaned

def make_gloss(entries):
    # Group by reading only AFTER exact Chinese headword lookup; this is never
    # a lookup by pinyin. Case is preserved for proper-name vs ordinary entries.
    by_reading = defaultdict(list)
    for entry in entries:
        reading = normalize_pinyin(entry['pinyin'])
        for raw in entry['senses']:
            sense = compact_sense(raw)
            if sense and sense not in by_reading[reading]:
                by_reading[reading].append(sense)
    by_reading = {key: value for key, value in by_reading.items() if value}
    if not by_reading:
        return None
    # Ordinary lexical senses precede proper names when the same characters
    # describe both, e.g. apple versus Apple. This is not a frequency model.
    keys = sorted(by_reading, key=lambda item: (any(c.isupper() for c in item), item.lower(), item))
    phonetic_readings = {key.lower() for key in keys}
    label_readings = len(phonetic_readings) > 1
    ordered = []
    for sense_index in range(max(len(by_reading[key]) for key in keys)):
        for key in keys:
            if sense_index < len(by_reading[key]):
                sense = by_reading[key][sense_index]
                if label_readings:
                    sense += ' [' + key.lower() + ']'
                if sense not in ordered:
                    ordered.append(sense)
    selected = []
    for sense in ordered:
        if len(selected) == MAX_SENSES:
            break
        if len('; '.join(selected + [sense])) > MAX_GLOSS_LENGTH:
            continue
        selected.append(sense)
    if not selected:
        return None
    gloss = '; '.join(selected)
    if len(selected) < len(ordered):
        gloss += '; …'
    return gloss

def compile_entries(records, overrides):
    by_word = defaultdict(list)
    for record in records:
        # Only exact upstream headwords become lookup keys. No normalization,
        # splitting, simplified-character guessing, or phonetic fallback.
        for word in set([record['simplified'], record['traditional']]):
            by_word[word].append(record)
    output = {}
    skipped = []
    for word, entries in by_word.items():
        gloss = make_gloss(entries)
        if gloss:
            output[word] = gloss
        else:
            skipped.append(word)
    for word, entry in overrides['entries'].items():
        if not entry['gloss'] or len(entry['gloss']) > MAX_GLOSS_LENGTH:
            raise ValueError('Invalid editorial override: ' + word)
        output[word] = entry['gloss']
    return output, by_word, skipped

def verify_pipeline(mapping):
    # Semantics-oriented fixtures protect exact matching, polyphony, qualifiers,
    # named-entity ambiguity, and refusal to fabricate phrase translations.
    fixture = '\n'.join([
        '蘋果 苹果 [Ping2 guo3] /Apple (American tech company)/',
        '蘋果 苹果 [ping2 guo3] /apple/CL:個|个[ge4]/',
        '行 行 [hang2] /row; line/line of business/',
        '行 行 [[xing2]] /to walk/to be OK/',
        '航 航 [hang2] /to sail/',
        '測試 测试 [ce4 shi4] /(computing) test; testing/to examine/',
        '測試 测试 [[ce4shi4]] /(computing) test; testing/to examine/',
        '變體 变体 [bian4 ti3] /variant of 測試|测试[ce4 shi4]/',
    ])
    entries, _, count = parse_source(fixture)
    assert count == 8 and len(entries) == 7
    result, _, _ = compile_entries(entries, {'entries': {}})
    assert result['苹果'] == 'apple; Apple (American tech company)'
    assert 'row; line [hang2]' in result['行'] and 'to walk [xing2]' in result['行']
    assert result['航'] == 'to sail' and 'to sail' not in result['行']
    assert result['测试'] == '(computing) test; testing; to examine'
    assert '变体' not in result  # reference-only records do not invent a gloss
    assert '苹果测试' not in result and 'ce4shi4' not in result
    assert mapping.get('复盘') == 'retrospective (work); game review (chess/Go)'
    assert mapping.get('项目复盘') == 'project retrospective'
    assert mapping.get('会议复盘') == 'meeting review'
    assert 'bank' in mapping['银行']
    assert 'access rights (computing)' in mapping['权限'] and 'authority' in mapping['权限']
    assert 'apple' in mapping['苹果'] and 'Apple' in mapping['苹果']
    assert 'to walk [xing2]' in mapping['行'] and 'profession [hang2]' in mapping['行']
    assert 'OK / all right [xing2]' in mapping['行']
    assert 'fupan' not in mapping and '今天我们准备开一个新的复盘会议' not in mapping
    return {'passed': True, 'checks': [
        'all non-comment source rows parsed', 'exact Chinese-key lookup only',
        'traditional/simplified/pinyin identity deduplicated',
        'ordinary and proper-name meanings preserved',
        'multiple readings retain distinct meanings and reading labels',
        'sense context qualifiers preserved', 'classifier metadata excluded',
        'reference-only entries omitted, never guessed',
        'unknown whole phrases have no compositional translation',
        '复盘 editorial workplace and game meanings preserved',
    ]}

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--source', type=Path, required=True, help='CC-CEDICT .gz or UTF-8 text snapshot')
    parser.add_argument('--expected-sha256', help='expected SHA-256 of the original downloaded bytes')
    parser.add_argument('--output-dir', type=Path, default=PROJECT / 'Resources/Translations')
    parser.add_argument('--archive-dir', type=Path, default=PROJECT / 'docs/translations')
    parser.add_argument('--overrides', type=Path, default=PROJECT / 'Resources/Translations/editorial_overrides.json')
    args = parser.parse_args()
    original = args.source.read_bytes()
    source_hash = sha(original)
    if args.expected_sha256 and source_hash != args.expected_sha256:
        raise ValueError('Source SHA-256 does not match the pinned snapshot')
    text = (gzip.decompress(original) if original.startswith(b'\x1f\x8b') else original).decode('utf-8-sig')
    records, headers, row_count = parse_source(text)
    metadata = dict(re.findall(r'^#! (\w+)=(.*)$', '\n'.join(headers), re.M))
    if 'entries' in metadata and int(metadata['entries']) != row_count:
        raise ValueError('Source entry count does not match its header')
    overrides = json.loads(args.overrides.read_text())
    mapping, by_word, skipped = compile_entries(records, overrides)
    validation = verify_pipeline(mapping)
    args.output_dir.mkdir(parents=True, exist_ok=True)
    args.archive_dir.mkdir(parents=True, exist_ok=True)
    payload = json_bytes(mapping)
    (args.output_dir / 'english_glosses.json').write_bytes(payload)
    raw_entries = json_bytes(records)
    (args.archive_dir / 'full_entries.json.gz').write_bytes(gzip.compress(raw_entries, compresslevel=9, mtime=0))
    # Archive the exact official snapshot for reproducibility after the mutable
    # upstream download advances. Only the compiled map ships inside the app.
    snapshot_name = 'cedict.u8.gz' if original.startswith(b'\x1f\x8b') else 'cedict.u8.txt'
    if args.source.resolve() != (args.archive_dir / snapshot_name).resolve():
        (args.archive_dir / snapshot_name).write_bytes(original)
    (args.archive_dir / 'omitted_headwords.json').write_bytes(json_bytes(sorted(skipped)))
    validation['source_entries'] = row_count
    validation['deduplicated_entries'] = len(records)
    validation['exact_headwords_in_source'] = len(by_word)
    validation['compiled_glosses'] = len(mapping)
    validation['omitted_headwords'] = len(skipped)
    validation['editorial_override_count'] = len(overrides['entries'])
    validation['json_bytes'] = len(payload)
    validation['examples'] = {word: mapping.get(word) for word in ['复盘', '项目复盘', '会议复盘', '你好', '中国', '苹果', '银行', '权限', '行', '方案', '学习', '先', '西安', '方便']}
    (args.archive_dir / 'validation.json').write_text(json.dumps(validation, ensure_ascii=False, indent=2) + '\n')
    manifest = {
        'format_version': 1, 'lookup': 'exact candidate Unicode text -> English gloss string',
        'source': {'name': 'CC-CEDICT', 'publisher': 'MDBG', 'page': SOURCE_URL,
                   'download_url': DOWNLOAD_URL, 'format': FORMAT_URL,
                   'snapshot_metadata': metadata, 'sha256': source_hash,
                   'archive': 'docs/translations/' + snapshot_name,
                   'original_header': headers},
        'license': 'CC-BY-SA-4.0', 'license_url': LICENSE_URL,
        'attribution': 'CC-CEDICT contributors; published by MDBG; derived from CEDICT, Copyright (C) 1997, 1998 Paul Andrew Denisowski',
        'adaptation': 'QuietType: exact traditional/simplified headword indexing, reading-aware deduplication, removal of pronunciation/classifier/cross-reference-only metadata, up to three synonyms per sense and three senses with preserved qualifiers, explicit polyphone labels, separately authored editorial overrides.',
        'editorial_overrides': {'path': 'editorial_overrides.json', 'sha256': sha(args.overrides.read_bytes()), 'license': 'CC-BY-SA-4.0'},
        'compiled': {'path': 'english_glosses.json', 'sha256': sha(payload), 'entries': len(mapping), 'bytes': len(payload)},
        'limits': ['Lexical meanings, not context-sensitive translation.',
                   'At most three meanings shown; an ellipsis indicates additional meanings.',
                   'Multiple readings can share the same characters; reading labels show alternatives without guessing the intended reading.',
                   'Unknown words, unlisted whole sentences, and metadata-only entries have no annotation.',
                   'No pinyin-only lookup, network translation, or per-character concatenation.',
                   'CC-CEDICT may contain omissions or errors; the compiler does not independently verify every entry.'],
    }
    (args.output_dir / 'source_manifest.json').write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + '\n')
    print(json.dumps(validation, ensure_ascii=False, indent=2))

if __name__ == '__main__':
    try:
        main()
    except Exception as error:
        print('Glossary build failed: ' + str(error), file=sys.stderr)
        raise
