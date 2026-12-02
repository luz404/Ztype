#!/bin/bash
# Cold-profile acceptance checks. Never reads or trains the installed user DB.
set -euo pipefail
engine_dir="$(cd "$(dirname "$0")" && pwd)"
test_root="$(mktemp -d "${TMPDIR:-/tmp}/quiettype-quality.XXXXXX")"
mkdir -p "$test_root/user"
/usr/bin/clang -std=c11 -Wall -Wextra \
  -I "$engine_dir/include" "$engine_dir/quality_probe.c" \
  -L "$engine_dir/lib" -lrime -Wl,-needed-lrime-lua -Wl,-needed-lrime-octagram -Wl,-rpath,"$engine_dir/lib" \
  -o "$test_root/probe"
/usr/bin/python3 - "$engine_dir/quality_cases.json" "$test_root/inputs.txt" "$engine_dir/domain_cases.json" <<'PY'
import json, sys
from pathlib import Path
cases = json.loads(Path(sys.argv[1]).read_text())['cases']
# #40: professional-domain and correction-ordering cases share the same cold profile.
cases += json.loads(Path(sys.argv[3]).read_text())['cases']
Path(sys.argv[2]).write_text('\n'.join(dict.fromkeys(case['input'] for case in cases)) + '\n')
PY
"$test_root/probe" "$engine_dir/share" "$test_root/user" quiet_pinyin \
  < "$test_root/inputs.txt" > "$test_root/results.jsonl"
/usr/bin/python3 - "$engine_dir/quality_cases.json" "$test_root/results.jsonl" "${1:-$test_root/report.json}" "$engine_dir/domain_cases.json" <<'PY'
import collections, json, statistics, sys
from pathlib import Path
test_set = json.loads(Path(sys.argv[1]).read_text())
raw = [json.loads(line) for line in Path(sys.argv[2]).read_text().splitlines()]
lookup = {case['input']: case for case in raw if case['kind'] == 'case'}
groups = collections.defaultdict(lambda: {'count': 0, 'top1': 0, 'top9': 0})
results = []
for case in test_set['cases']:
    probe = lookup[case['input']]
    candidates = probe['candidates']
    rank = candidates.index(case['expected']) + 1 if case['expected'] in candidates else None
    result = {**case, 'expected_rank_in_first_100': rank,
              'top9': candidates[:9], 'typing_ms': probe['typing_ms'],
              'slowest_key_ms': probe['slowest_key_ms'], 'unhandled_keys': probe['unhandled_keys']}
    results.append(result)
    for group in ('all', case['group']):
        groups[group]['count'] += 1
        groups[group]['top1'] += rank == 1
        groups[group]['top9'] += rank is not None and rank <= 9
# Focused nonambiguous coverage regressions plus the explicit project defaults.
required_top1 = {'weixin', 'weibo', 'houxuanci', 'dashuju', 'fupan', 'shuangpin', 'quanpin', 'wozhuzailiwu'}
failures = [row['input'] for row in results if
            (row['input'] in required_top1 and row['expected_rank_in_first_100'] != 1)
            or row['unhandled_keys']]
# 59 hand-authored diagnostics, not a representative accuracy benchmark.
# Ambiguous didi is not required top1; the sentence model must resolve liwu.
if groups['all']['top1'] < 58 or groups['all']['top9'] < 59:
    failures.append('diagnostic acceptance floor')
# #40: each domain / correction-ordering case must reach its max_rank.
domain_results = []
for case in json.loads(Path(sys.argv[4]).read_text())['cases']:
    candidates = lookup[case['input']]['candidates']
    rank = candidates.index(case['expected']) + 1 if case['expected'] in candidates else None
    domain_results.append({**case, 'rank': rank, 'top9': candidates[:9]})
    if rank is None or rank > case['max_rank']:
        failures.append('domain: %s -> %s rank %s > %d' % (case['input'], case['expected'], rank, case['max_rank']))
domain_groups = collections.defaultdict(lambda: {'count': 0, 'passed': 0})
for row in domain_results:
    domain_groups[row['group']]['count'] += 1
    domain_groups[row['group']]['passed'] += row['rank'] is not None and row['rank'] <= row['max_rank']
report = {'passed': not failures, 'description': test_set['description'],
          'profile': str(Path(sys.argv[2]).parent / 'user'),
          'metadata': raw[0], 'groups': dict(groups),
          'required_top1': sorted(required_top1), 'failures': failures,
          'median_sequence_typing_ms': statistics.median(row['typing_ms'] for row in results),
          'max_single_key_ms': max(row['slowest_key_ms'] for row in results),
          'domain_groups': dict(domain_groups),
          'cases': results, 'domain_cases': domain_results}
destination = Path(sys.argv[3])
destination.parent.mkdir(parents=True, exist_ok=True)
destination.write_text(json.dumps(report, ensure_ascii=False, indent=2) + '\n')
print(json.dumps({key: report[key] for key in ['passed', 'groups', 'domain_groups', 'failures', 'median_sequence_typing_ms', 'max_single_key_ms']}, ensure_ascii=False, indent=2))
print('Report:', destination)
sys.exit(bool(failures))
PY
