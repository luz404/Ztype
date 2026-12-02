#!/bin/bash
# #59 本地神经重排：手写推理和 ONNX Runtime 对分 + 真引擎回归（门控、优先级、降级、每键耗时 p95 ≤ 3ms、内存）。
# 可选第一个参数：耗时用的 jsonl（每行带 input、context），默认用 engine/sentence_cases*.json。
set -euo pipefail
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
test_root="$(mktemp -d "${TMPDIR:-/tmp}/quiettype-neural.XXXXXX")"
trap 'rm -rf "$test_root"' EXIT  # #90 退出（含失败）时删自己的临时目录
model="$project_dir/engine/share/quiet_neural/lm_step.ort"
[[ -f "$model" ]] || { printf 'Missing %s (run bash scripts/bootstrap.sh --download)\n' "$model" >&2; exit 1; }
xcrun clang -std=c11 -O2 -Wall -Wextra -mmacosx-version-min=13.0 \
  "$project_dir/tests/neural_model_test.c" "$project_dir/src/neural/QTNeuralModel.c" \
  -framework Accelerate -o "$test_root/neural-model-test"
"$test_root/neural-model-test" "$model" "$project_dir/tests/data/neural_golden.tsv"
xcrun clang -fobjc-arc -dynamiclib -O2 -fvisibility=hidden -Wall -Wextra -Wno-unused-parameter -mmacosx-version-min=13.0 \
  "$project_dir/src/neural/QTNeuralModel.c" "$project_dir/src/neural/QTNeuralLua.m" "$project_dir/src/neural/QTDecoder.cpp" \
  -L"$project_dir/engine/lib" -lrime-lua -lrime -lrime-octagram -lc++ -framework Foundation -framework Accelerate \
  -install_name @rpath/libquiet_neural.dylib -o "$test_root/libquiet_neural.dylib"
xcrun clang -fobjc-arc -fmodules -fmodules-cache-path="$test_root/module-cache" \
  -Wall -Wextra -Wno-unused-parameter -mmacosx-version-min=13.0 \
  -I"$project_dir/engine/include" \
  "$project_dir/tests/neural_rerank_test.m" "$project_dir/src/QTRimeEngine.m" \
  "$project_dir/src/QTSelectionMemory.m" "$project_dir/src/QTGlossary.m" "$project_dir/src/QTUserDictionary.m" \
  -L"$project_dir/engine/lib" -lrime -Wl,-needed-lrime-lua -Wl,-needed-lrime-octagram -Wl,-rpath,"$project_dir/engine/lib" \
  -framework Cocoa -o "$test_root/neural-rerank"
"$test_root/neural-rerank" "$project_dir/engine/share" "$test_root/quiettype-neural.profile" "$test_root/libquiet_neural.dylib" ${1:+"$1"}
# 首键冷启动的另一种情况：宿主已在后台预载（输入法里的实际路径）。
QT_NEURAL_PRELOAD=1 "$test_root/neural-rerank" "$project_dir/engine/share" "$test_root/quiettype-neural.preload-profile" "$test_root/libquiet_neural.dylib"
printf 'Neural rerank disposable data: %s\n' "$test_root"
