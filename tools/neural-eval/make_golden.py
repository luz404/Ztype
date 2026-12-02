# #59 用 ONNX Runtime（eval2 的 venv，1.32）给真实候选池打分，生成 tests/data/neural_golden.tsv（id 形式，给 tests/neural_model_test.c 对分）。
# 用法：<装了 onnxruntime 1.32 的 python> -I tools/neural-eval/make_golden.py <离线评测目录> engine/share/quiet_neural tests/data/neural_golden.tsv 400 7
# （离线评测目录里要有 scripts/scorers.py、data/testset.jsonl、results/cands_ms4.jsonl；只在维护者本机）
# 用 ORT 1.32 给 N 个真实候选池打分，写成 id 形式的 golden（上文 ids \t 候选 ids;... \t 分数,...）
import sys, json
sys.path.insert(0, sys.argv[1] + '/scripts')
from scorers import MsimeOrt
B, model_dir, out, n, step = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4]), int(sys.argv[5])
T = [json.loads(l) for l in open(f'{B}/data/testset.jsonl', encoding='utf-8')]
R = [json.loads(l) for l in open(f'{B}/results/cands_ms4.jsonl', encoding='utf-8')]
sc = MsimeOrt(model_dir, 1)
w = open(out, 'w')
k = 0
for i in range(0, len(T), step):
    t, r = T[i], R[i]
    pool = []
    for c in r['cands']:
        if len(c['text']) == t['syllables'] and c['text'] not in pool: pool.append(c['text'])
    pool = pool[:9]
    if len(pool) < 2: continue
    ctx = t.get('context') or ''
    cache = sc.context_cache(ctx)
    s = sc.score(cache, pool)
    ctx_ids = [sc.bos] + sc.ids(ctx[-sc.ctx_chars:])
    w.write(' '.join(map(str, ctx_ids)) + '\t' + ';'.join(' '.join(map(str, sc.ids(c))) for c in pool) + '\t' + ','.join('%.6f' % x for x in s) + '\n')
    k += 1
    if k >= n: break
print('wrote', k)
