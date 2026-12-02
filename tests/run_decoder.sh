#!/bin/bash
# #81 整句多路解码（第一阶段）+ 两三字词看上文：真引擎回归（用户坏例、0.15–0.17 老例子不变、学过的 / #57 / 置顶 / 最近选择照旧优先、
# 学习、只管全拼、降级、长句压力）；每键额外耗时 p95 ≤ 3ms（神经 + 解码 对 神经关）、内存增量。
# 可选第一个参数：耗时用的 jsonl（每行带 input、context），全量对照用评测集（"$ZTYPE_EVAL_SET"）；
# 第二个参数 latency-only：只量耗时和内存。
set -euo pipefail
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
test_root="$(mktemp -d "${TMPDIR:-/tmp}/quiettype-decoder.XXXXXX")"
trap 'rm -rf "$test_root"' EXIT
[[ -f "$project_dir/engine/share/quiet_neural/lm_step.ort" ]] || { printf '%s\n' 'Missing neural model (run bash scripts/bootstrap.sh --download)' >&2; exit 1; }
xcrun clang -fobjc-arc -dynamiclib -O2 -fvisibility=hidden -Wall -Wextra -Wno-unused-parameter -mmacosx-version-min=13.0 \
  "$project_dir/src/neural/QTNeuralModel.c" "$project_dir/src/neural/QTNeuralLua.m" "$project_dir/src/neural/QTDecoder.cpp" \
  -L"$project_dir/engine/lib" -lrime-lua -lrime -lrime-octagram -lc++ -framework Foundation -framework Accelerate \
  -install_name @rpath/libquiet_neural.dylib -o "$test_root/libquiet_neural.dylib"
xcrun clang -fobjc-arc -fmodules -fmodules-cache-path="$test_root/module-cache" \
  -Wall -Wextra -Wno-unused-parameter -mmacosx-version-min=13.0 \
  -I"$project_dir/engine/include" \
  "$project_dir/tests/decoder_test.m" "$project_dir/src/QTRimeEngine.m" \
  "$project_dir/src/QTSelectionMemory.m" "$project_dir/src/QTGlossary.m" "$project_dir/src/QTUserDictionary.m" \
  -L"$project_dir/engine/lib" -lrime -Wl,-needed-lrime-lua -Wl,-needed-lrime-octagram -Wl,-rpath,"$project_dir/engine/lib" \
  -framework Cocoa -o "$test_root/decoder-test"
"$test_root/decoder-test" "$project_dir/engine/share" "$test_root/quiettype-decoder.profile" "$test_root/libquiet_neural.dylib" "$@"
