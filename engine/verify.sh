#!/bin/bash
# Rebuild the C contract tests, use separate fresh test profiles, and optionally
# precompile public dictionary resources. Never touch the real user's dictionary.
set -euo pipefail
engine_dir="$(cd "$(dirname "$0")" && pwd)"
/usr/bin/python3 "$engine_dir/verify_assets.py"
/usr/bin/python3 "$engine_dir/../scripts/generate_pinyin_corrections.py" --check
test_root="$(mktemp -d "${TMPDIR:-/tmp}/quiettype-engine-check.XXXXXX")"
mkdir -p "$test_root/smoke-user" "$test_root/learning-user" \
  "$test_root/composition-user" "$test_root/separate-commits-user" \
  "$test_root/adjacent-commits-user" "$test_root/ranking-user" "$test_root/mixed-input-user" \
  "$test_root/pinyin-correction-user" "$test_root/sentence-user" "$test_root/phonetic-user" \
  "$test_root/domain-user" "$test_root/core-zone-user" "$test_root/core-zone-legacy-user" \
  "$test_root/core-zone-counts-user" "$test_root/u-mode-user"
for source in smoke learning composition_learning ranking mixed_input pinyin_correction sentence phonetic domain core_zone u_mode; do
  /usr/bin/clang -std=c11 -Wall -Wextra \
    -I "$engine_dir/include" "$engine_dir/$source.c" \
    -L "$engine_dir/lib" -lrime -Wl,-needed-lrime-lua -Wl,-needed-lrime-octagram -Wl,-rpath,"$engine_dir/lib" \
    -o "$test_root/$source"
done
"$test_root/smoke" "$engine_dir/share" "$test_root/smoke-user"
/usr/bin/python3 "$engine_dir/verify_phonetic_table.py" \
  "$engine_dir/share" "$test_root/smoke-user"
"$test_root/learning" "$engine_dir/share" "$test_root/learning-user" train
"$test_root/learning" "$engine_dir/share" "$test_root/learning-user" verify
"$test_root/composition_learning" "$engine_dir/share" "$test_root/composition-user" compose-train
"$test_root/composition_learning" "$engine_dir/share" "$test_root/composition-user" compose-verify
# Documents the engine boundary: separate commits do not define a compound.
"$test_root/composition_learning" "$engine_dir/share" "$test_root/separate-commits-user" split-train
"$test_root/composition_learning" "$engine_dir/share" "$test_root/separate-commits-user" split-verify
# Verify the native mechanism usable after the app confirms text adjacency.
"$test_root/composition_learning" "$engine_dir/share" "$test_root/adjacent-commits-user" adjacent-train
"$test_root/composition_learning" "$engine_dir/share" "$test_root/adjacent-commits-user" adjacent-verify
"$test_root/ranking" "$engine_dir/share" "$test_root/ranking-user"
"$test_root/mixed_input" "$engine_dir/share" "$test_root/mixed-input-user"
"$test_root/pinyin_correction" "$engine_dir/share" "$test_root/pinyin-correction-user" train
"$test_root/pinyin_correction" "$engine_dir/share" "$test_root/pinyin-correction-user" verify
"$test_root/sentence" "$engine_dir/share" "$test_root/sentence-user" train
"$test_root/sentence" "$engine_dir/share" "$test_root/sentence-user" verify
"$test_root/phonetic" "$engine_dir/share" "$test_root/phonetic-user" train
"$test_root/phonetic" "$engine_dir/share" "$test_root/phonetic-user" verify
# #38 人名候选：插位、学习、暂停学习不写库（自己建隔离目录）。
bash "$engine_dir/names.sh"
# #42 Emoji 候选：插第 2 位、微信代码、不学习、高频词首选不变（自己建隔离目录）。
bash "$engine_dir/emoji.sh"
# #40: domain words and the default-off taxon-name switch.
"$test_root/domain" "$engine_dir/share" "$test_root/domain-user"
# #48: top-4 core zone; learned words need 3 picks (fresh profile, then old data).
"$test_root/core_zone" "$engine_dir/share" "$test_root/core-zone-user"
"$test_root/core_zone" "$engine_dir/share" "$test_root/core-zone-legacy-user" legacy
"$test_root/core_zone" "$engine_dir/share" "$test_root/core-zone-counts-user" counts
# #43: u + component pinyin / strokes; English and mixed words keep their place.
"$test_root/u_mode" "$engine_dir/share" "$test_root/u-mode-user"
if [ "${1:-}" = "--prebuild" ]; then
  mkdir -p "$engine_dir/share/build"
  # Rime compiles nothing into the user build dir when share/build is already
  # current; that is not a failure.
  if compgen -G "$test_root/smoke-user/build/*.bin" >/dev/null; then
    cp "$test_root/smoke-user/build/"*.bin "$engine_dir/share/build/"
    cp "$test_root/smoke-user/build/"*.yaml "$engine_dir/share/build/"
    printf 'Public dictionary artifacts prebuilt in %s\n' "$engine_dir/share/build"
  else
    printf 'Prebuilt artifacts in %s are already current\n' "$engine_dir/share/build"
  fi
fi
printf 'Isolated test data: %s\n' "$test_root"
