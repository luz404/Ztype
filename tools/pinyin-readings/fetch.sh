#!/bin/bash
# 下载生成多音字词表所需的 mozillazg/phrase-pinyin-data（MIT），按提交号固定并核对 SHA-256。
# 用法: bash tools/pinyin-readings/fetch.sh <空目录>
# 下载的是外部数据：放在单独的空目录里，不要在里面运行任何脚本。
set -euo pipefail
out="${1:?usage: fetch.sh <空目录>}"
mkdir -p "$out"
if [[ -n "$(ls -A "$out")" ]]; then
    printf '%s 不是空目录\n' "$out" >&2
    exit 1
fi
commit=99b9fa87503f6598c94dd7c083c170b71675410b
files=(
    "LICENSE 89ac55df747e4776088c3e77531ef61b973a1a59dd8e6a4548a58996da9a4f70"
    "pinyin.txt 8dc18f4d07772759d8a96ca3a0882d5aa8b5db012fe654c71ed5e48a6a457aa8"
    "large_pinyin.txt 6d88cd05ad11fcd4f855eea2a5a9c639a3c2edc3ea754d2ab402ba128dbe3d2b"
)
for item in "${files[@]}"; do
    name="${item%% *}"; expected="${item##* }"
    if ! curl -sSfL --max-time 300 -o "$out/$name" "https://raw.githubusercontent.com/mozillazg/phrase-pinyin-data/$commit/$name"; then
        curl -sSfL --max-time 300 -o "$out/$name" "https://cdn.jsdelivr.net/gh/mozillazg/phrase-pinyin-data@$commit/$name"
    fi
    actual="$(shasum -a 256 "$out/$name" | cut -d' ' -f1)"
    if [[ "$actual" != "$expected" ]]; then
        printf '%s 的 SHA-256 不对：%s\n' "$name" "$actual" >&2
        exit 1
    fi
done
printf 'phrase-pinyin-data %s 已下载到 %s\n' "$commit" "$out"
