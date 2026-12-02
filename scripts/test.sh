#!/bin/bash
set -euo pipefail
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
test_root="$(mktemp -d "${TMPDIR:-/tmp}/quiettype-controller.XXXXXX")"
trap 'rm -rf "$test_root"' EXIT  # #90 退出（含失败）时删自己的临时目录
mkdir -p "$test_root/module-cache"
export CLANG_MODULE_CACHE_PATH="$test_root/module-cache"
xcrun clang -fobjc-arc -fmodules -fmodules-cache-path="$CLANG_MODULE_CACHE_PATH" \
    -Wall -Wextra -Wno-unused-parameter -mmacosx-version-min=13.0 \
    -I"$project_dir/engine/include" \
    "$project_dir/tests/controller_test.m" "$project_dir/src/QTRimeEngine.m" "$project_dir/src/QTUserDictionary.m" "$project_dir/src/QTSelectionMemory.m" "$project_dir/src/QTGlossary.m" "$project_dir/src/QTFragmentLearning.m" "$project_dir/src/QTPasteLearning.m" "$project_dir/src/QTPinyinReading.m" "$project_dir/src/QTPreferences.m" "$project_dir/src/QTLocalTools.m" "$project_dir/src/QTPinyinCorrection.m" "$project_dir/src/QTClipboardHistory.m" "$project_dir/src/QTTextClientBridge.m" "$project_dir/src/QTEditingHelpers.m" "$project_dir/src/QTChineseConverter.mm" -lc++ \
    -L"$project_dir/engine/lib" -lrime -Wl,-needed-lrime-lua -Wl,-needed-lrime-octagram -Wl,-rpath,"$project_dir/engine/lib" \
    -framework Cocoa -framework InputMethodKit -framework Carbon -framework Security \
    -o "$test_root/controller-test"
"$test_root/controller-test" "$project_dir/engine/share" "$test_root/profile" \
    "$project_dir/Resources/Translations/english_glosses.json" with-glosses
"$test_root/controller-test" "$project_dir/engine/share" "$test_root/missing-glossary-profile" \
    "$test_root/nonexistent-glossary.json" without-glosses
self_test_json="$("$project_dir/build/Ztype.app/Contents/MacOS/QuietType" --self-test "$test_root/app-profile")"
printf '%s\n' "$self_test_json"
# #35：自检 JSON 带启动分段耗时（只检查字段在，不检查数值）。
printf '%s' "$self_test_json" | python3 -c 'import json, sys
s = json.load(sys.stdin)["startup_ms"]
missing = [k for k in ("engine_setup_ms", "maintenance_needed", "session_ms", "engine_prepare_ms", "ready_at_ms") if k not in s]
assert not missing, missing
print("self-test startup_ms:", json.dumps(s, sort_keys=True))'
xcrun clang -fobjc-arc -fmodules -fmodules-cache-path="$CLANG_MODULE_CACHE_PATH" \
    -Wall -Wextra -Wno-unused-parameter -mmacosx-version-min=13.0 \
    "$project_dir/tests/panel_test.m" "$project_dir/src/QTCandidatePanel.m" \
    -framework Cocoa -framework QuartzCore -o "$test_root/panel-test"
"$test_root/panel-test"
# #44：纠错标记解析、逐音节对齐、拼音行（纯函数，不需要引擎）。
xcrun clang -fobjc-arc -fmodules -fmodules-cache-path="$CLANG_MODULE_CACHE_PATH" \
    -Wall -Wextra -Wno-unused-parameter -mmacosx-version-min=13.0 \
    "$project_dir/tests/pinyin_correction_test.m" "$project_dir/src/QTPinyinCorrection.m" \
    -framework Cocoa -o "$test_root/pinyin-correction-test"
"$test_root/pinyin-correction-test"
xcrun clang -fobjc-arc -fmodules -fmodules-cache-path="$CLANG_MODULE_CACHE_PATH" \
    -Wall -Wextra -Wno-unused-parameter -mmacosx-version-min=13.0 \
    -I"$project_dir/engine/include" "$project_dir/tests/fragment_learning_test.m" \
    -framework Cocoa -framework InputMethodKit -o "$test_root/fragment-learning-test"
"$test_root/fragment-learning-test"
xcrun clang -fobjc-arc -fmodules -fmodules-cache-path="$CLANG_MODULE_CACHE_PATH" \
    -Wall -Wextra -mmacosx-version-min=13.0 \
    -I"$project_dir/src" -I"$project_dir/engine/include" \
    "$project_dir/tests/adjacent_engine_test.m" "$project_dir/src/QTRimeEngine.m" "$project_dir/src/QTUserDictionary.m" "$project_dir/src/QTSelectionMemory.m" "$project_dir/src/QTGlossary.m" \
    -L"$project_dir/engine/lib" -lrime -Wl,-needed-lrime-lua -Wl,-needed-lrime-octagram -Wl,-rpath,"$project_dir/engine/lib" \
    -framework Foundation -o "$test_root/adjacent-engine-test"
"$test_root/adjacent-engine-test" "$project_dir/engine/share" "$test_root/adjacent-engine-profile" train
"$test_root/adjacent-engine-test" "$project_dir/engine/share" "$test_root/adjacent-engine-profile" verify
printf 'Test data: %s\n' "$test_root"
xcrun clang -fobjc-arc -fmodules -fmodules-cache-path="$CLANG_MODULE_CACHE_PATH" \
    -Wall -Wextra -Wno-unused-parameter -mmacosx-version-min=13.0 \
    -I"$project_dir/engine/include" \
    "$project_dir/tests/controller_learning_test.m" "$project_dir/src/QTRimeEngine.m" "$project_dir/src/QTUserDictionary.m" "$project_dir/src/QTSelectionMemory.m" \
    "$project_dir/src/QTGlossary.m" "$project_dir/src/QTFragmentLearning.m" "$project_dir/src/QTPasteLearning.m" "$project_dir/src/QTPinyinReading.m" "$project_dir/src/QTPreferences.m" "$project_dir/src/QTLocalTools.m" "$project_dir/src/QTPinyinCorrection.m" "$project_dir/src/QTClipboardHistory.m" "$project_dir/src/QTTextClientBridge.m" "$project_dir/src/QTEditingHelpers.m" "$project_dir/src/QTChineseConverter.mm" -lc++ \
    -L"$project_dir/engine/lib" -lrime -Wl,-needed-lrime-lua -Wl,-needed-lrime-octagram -Wl,-rpath,"$project_dir/engine/lib" \
    -framework Cocoa -framework InputMethodKit -framework Carbon -framework Security \
    -o "$test_root/controller-learning-test"
"$test_root/controller-learning-test" "$project_dir/engine/share" "$test_root/controller-learning-profile" train
"$test_root/controller-learning-test" "$project_dir/engine/share" "$test_root/controller-learning-profile" verify
xcrun clang -fobjc-arc -Wall -Wextra -mmacosx-version-min=13.0 \
    "$project_dir/tests/selection_memory_test.m" "$project_dir/src/QTSelectionMemory.m" \
    -framework Foundation -o "$test_root/selection-memory-test"
"$test_root/selection-memory-test" "$test_root"
xcrun clang -fobjc-arc -fmodules -fmodules-cache-path="$CLANG_MODULE_CACHE_PATH" \
    -Wall -Wextra -Wno-unused-parameter -mmacosx-version-min=13.0 \
    -I"$project_dir/engine/include" \
    "$project_dir/tests/controller_recency_test.m" "$project_dir/src/QTRimeEngine.m" "$project_dir/src/QTUserDictionary.m" \
    "$project_dir/src/QTSelectionMemory.m" "$project_dir/src/QTGlossary.m" "$project_dir/src/QTFragmentLearning.m" "$project_dir/src/QTPasteLearning.m" "$project_dir/src/QTPinyinReading.m" "$project_dir/src/QTPreferences.m" "$project_dir/src/QTLocalTools.m" "$project_dir/src/QTPinyinCorrection.m" "$project_dir/src/QTClipboardHistory.m" "$project_dir/src/QTTextClientBridge.m" "$project_dir/src/QTEditingHelpers.m" "$project_dir/src/QTChineseConverter.mm" -lc++ \
    -L"$project_dir/engine/lib" -lrime -Wl,-needed-lrime-lua -Wl,-needed-lrime-octagram -Wl,-rpath,"$project_dir/engine/lib" \
    -framework Cocoa -framework InputMethodKit -framework Carbon -framework Security \
    -o "$test_root/controller-recency-test"
"$test_root/controller-recency-test" "$project_dir/engine/share" "$test_root/controller-recency-profile" train
"$test_root/controller-recency-test" "$project_dir/engine/share" "$test_root/controller-recency-profile" verify
# #45 英文联想：英文常用词记录 + 真控制器端到端；Lua 过滤器契约测试。
xcrun clang -fobjc-arc -fmodules -fmodules-cache-path="$CLANG_MODULE_CACHE_PATH" \
    -Wall -Wextra -Wno-unused-parameter -mmacosx-version-min=13.0 \
    -I"$project_dir/engine/include" \
    "$project_dir/tests/english_learning_test.m" "$project_dir/src/QTRimeEngine.m" "$project_dir/src/QTUserDictionary.m" \
    "$project_dir/src/QTSelectionMemory.m" "$project_dir/src/QTGlossary.m" "$project_dir/src/QTFragmentLearning.m" "$project_dir/src/QTPasteLearning.m" "$project_dir/src/QTPinyinReading.m" "$project_dir/src/QTPreferences.m" "$project_dir/src/QTLocalTools.m" "$project_dir/src/QTPinyinCorrection.m" "$project_dir/src/QTClipboardHistory.m" "$project_dir/src/QTTextClientBridge.m" "$project_dir/src/QTEditingHelpers.m" "$project_dir/src/QTChineseConverter.mm" -lc++ \
    -L"$project_dir/engine/lib" -lrime -Wl,-needed-lrime-lua -Wl,-needed-lrime-octagram -Wl,-rpath,"$project_dir/engine/lib" \
    -framework Cocoa -framework InputMethodKit -framework Carbon -framework Security \
    -o "$test_root/english-learning-test"
"$test_root/english-learning-test" "$project_dir/engine/share" "$test_root/english-learning-profile"
/usr/bin/python3 "$project_dir/tests/english_learned_lua_test.py"
# #42 Emoji 候选过滤器（桩）。
/usr/bin/python3 "$project_dir/tests/emoji_lua_test.py"
# #43 v 模式：日期、数字大写、v1–v9 符号组、算式；Lua 候选桥。
bash "$project_dir/tests/run_local_tools.sh"
bash "$project_dir/tests/run_fetch_sources.sh"
bash "$project_dir/tests/run_version_info.sh"
bash "$project_dir/tests/run_upgrade_script.sh"
# #80 设置窗口分页：每个偏好键都在窗口里且能读写、每页放得下不用滚动、切换 / 记住分类、#70 挂载点、打开和切换耗时。
bash "$project_dir/tests/run_settings_window.sh"
# #35 引擎准备期间的按键缓冲；键盘边界（含准备中的 Shift、大写锁定、鼠标）。
bash "$project_dir/tests/run_startup_pending.sh"
bash "$project_dir/scripts/test_keyboard.sh"
# #37 从粘贴的文字学新词。
bash "$project_dir/tests/run_paste_learning.sh"
# #52 导入其他输入法的词库（自己造的微信 LevelDB、文本词库、分批合并）；#91 导入按 1 次写、一次性把虚高的导入次数改回去
#（先备份、只改小、不动 t、只跑一次、打字中途等一等、没改完的下次接着改）；#93 微信记录按真格式逐条读
#（同一拼音下多个词都导、次数 u32 不绕回、ff ff 拼成的人名照旧导）。
bash "$project_dir/tests/run_foreign_dictionary.sh"
bash "$project_dir/tests/run_import_count_repair.sh"
# #56 多音字按词注音：银行 yin hang、重庆 chong qing、长大 zhang da；查不到退回系统转写。
bash "$project_dir/tests/run_pinyin_reading.sh"
# #55 繁体输出按词转换（OpenCC 默认 s2t / t2s）；打好的包里要带 opencc 数据。
bash "$project_dir/tests/run_traditional_output.sh"
for f in s2t.json t2s.json STPhrases.ocd2 STCharacters.ocd2 TSPhrases.ocd2 TSCharacters.ocd2; do
    [[ -f "$project_dir/build/Ztype.app/Contents/Resources/rime/opencc/$f" ]] || { printf 'Missing bundled OpenCC data: %s\n' "$f" >&2; exit 1; }
done
# #46 #9 输入法清理沙盒应用（微信、QQ）的旧输入法缓存：只在应用退出时清它自己的。
bash "$project_dir/tests/run_sandbox_cache_watcher.sh"
# #54 #57（0.14.0 打字准确度）：拼音资源未过期；偏好默认值与校验；更多模糊音；记住改过的错。
/usr/bin/python3 "$project_dir/scripts/generate_pinyin_corrections.py" --check
xcrun clang -fobjc-arc -fmodules -fmodules-cache-path="$CLANG_MODULE_CACHE_PATH" \
    -Wall -Wextra -Wno-unused-parameter -mmacosx-version-min=13.0 \
    "$project_dir/tests/preferences_test.m" "$project_dir/src/QTPreferences.m" \
    -framework Foundation -framework Security -o "$test_root/preferences-test"
mkdir -p "$test_root/preferences"
"$test_root/preferences-test" "$test_root/preferences"
bash "$project_dir/tests/run_fuzzy_more.sh"
bash "$project_dir/tests/run_learned_corrections.sh"
# #60 打字中途的切分歧义（zhuajing 抓紧…、xiexiening 谢谢您…、tamenshuoxian 他们说先、woxianghuang 我想换…）；每键额外耗时 p95 ≤ 3ms。
bash "$project_dir/tests/run_segmentation.sh"
# #62 #63 纠错守门 + 错拼分类型（打字中途的 qizhon 其中 / yuzho 宇宙不被纠错抢首选；wiexin 微信等打错照样纠；学过的照旧优先）；每键额外耗时 p95 ≤ 3ms。
bash "$project_dir/tests/run_correction_guard.sh"
# #69 合法音节换位纠错（zhegejingdia 这个惊呆 / 这个景点；mie 灭、tadouzou 他都走不被抢；0.15 的例子不变）；每键额外耗时 p95 ≤ 3ms。
bash "$project_dir/tests/run_legal_typo.sh"
# #64 首屏来源配额、#66 按输入串+切分记选择（跨进程）、#67 没打完的末音节补全（zhegejingdia 这个景点）、
# #68 首选覆盖整个输入；每键额外耗时 p95 ≤ 3ms。
bash "$project_dir/tests/run_ranking.sh"
# #74 末段是合法音节但没打完按补全排（xiangjinglininha 向经理您好、bowugua 博物馆；呢 哟 啊 句末不动）、
# #75 首屏超额的简拼拼凑句让位给前半截的词（xiangjinglininh 向经理 向井理…）；每键额外耗时 p95 ≤ 3ms。
bash "$project_dir/tests/run_rank_tail.sh"
# #82 首屏不出只换一个字的废整句（woyanwanle 我演完乐 / 我演完勒 / 握演完了 挪到首屏后面；他 / 她、打字中途的下一个字不挪）；每键额外耗时 p95 ≤ 3ms。
bash "$project_dir/tests/run_screen_variant.sh"

# #83 词库缺词：#58 口语短句表真的加载（表头 columns）、词表列声明检查、缺词判定；正写和坏例首选不动；每键额外耗时 p95 ≤ 3ms。
bash "$project_dir/tests/run_lexicon_supplement.sh"
# #86 本机补充词表（translator/packs: quiet_local）：有表才加载、删表后清掉编好的 pack；老首选 / 最近选择 / #57 / 置顶照旧；每键额外耗时 p95 ≤ 3ms。
bash "$project_dir/tests/run_local_supplement.sh"
# #59 本地神经重排：手写推理和 ONNX Runtime 对分；真引擎里只换整句、专名门控、#57 / 最近选择 / 置顶 / 用户词照旧优先、
# 模型缺失 / 坏文件 / 限时 / 低性能退回原排序；每键额外耗时 p95 ≤ 3ms、内存增量 ≤ 60MB。打好的包里要带模型和库。
bash "$project_dir/tests/run_neural_rerank.sh"
for f in lm_step.ort model.json vocab.json; do
    [[ -f "$project_dir/build/Ztype.app/Contents/Resources/rime/quiet_neural/$f" ]] || { printf 'Missing bundled neural model file: %s\n' "$f" >&2; exit 1; }
done
[[ -f "$project_dir/build/Ztype.app/Contents/Frameworks/libquiet_neural.dylib" ]] || { printf '%s\n' 'Missing bundled libquiet_neural.dylib' >&2; exit 1; }
# #81 整句多路解码（第一阶段）+ 两三字词看上文：woxianghetiandele 我想喝甜的了、woyanwanle 我验完了进候选、weili（上文「就以这个」）为例；
# 老例子不变、学过的 / #57 / 置顶照旧优先、上屏学习、只管全拼、降级、长句压力；每键额外耗时 p95 ≤ 3ms、内存增量。
bash "$project_dir/tests/run_decoder.sh"
nm -gU "$project_dir/build/Ztype.app/Contents/Frameworks/libquiet_neural.dylib" | grep -q quiet_neural_test_decode_stats || { printf '%s\n' 'Bundled libquiet_neural.dylib has no decoder' >&2; exit 1; }
# #65 上屏后联想：Lua 契约（阈值、类型过滤、上限、过期、持久化）、真控制器交互回归、每次上屏额外耗时 p95 ≤ 3ms。
bash "$project_dir/tests/run_association.sh"
# #92 上屏后删掉 → 回滚这次学习（照微信）：新词删除 / 次数 −1 / librime 自己撤销 / 联想词对，只回滚最后一次上屏；
# 光标挪走、点鼠标、换输入框、读不准的 App、超过 1 小时、别的窗口中间上屏都不回滚。旧的 3 秒撤销回归一起跑。
bash "$project_dir/tests/run_commit_rollback.sh"
bash "$project_dir/tests/run_controller_undo.sh"
# #76 个人词序（复用 #65 的词对给整句加分）+ #77 光标前上文（神经重排 / 联想 / 词序的上文从输入框读）：Lua 契约、真控制器回归、
# 安全输入 / 终端 / 读不到退回、输入框文字不落盘、置顶优先、每键额外耗时 p95 ≤ 3ms（3 万对）。
bash "$project_dir/tests/run_word_order.sh"

# #72 纠错按类型分别扣分（打对的长句不被纠错整句抢首选、认得出类型、打错照样纠）；每键额外耗时 p95 ≤ 3ms。
bash "$project_dir/tests/run_typo_cost.sh"
# #73 学到的词按天衰减（最近选择、#66 切分、#57 纠错记忆；同一天刷的只算 1 天）；1024 条学习记录下每键额外耗时 p95 ≤ 3ms。
bash "$project_dir/tests/run_learning_decay.sh"
# #94 学过的词照微信按热度排（选 1 次第 1、3 天不用退到第 2、误选 1 天后回来、几秒内连选当下打折、人名 30 天仍第 1）；
# 512 条最近选择 + 1024 条热度下每键额外耗时 p95 ≤ 3ms、记一次选择 p95 ≤ 3ms。
bash "$project_dir/tests/run_learned_heat.sh"
# #70 本机准确度指标（宿主计数、统计文件、QTAccuracyMetricsView、安全输入 / 暂停学习不记）+ #71 隐藏调试显示；每键额外耗时 p95 ≤ 3ms。
bash "$project_dir/tests/run_accuracy_metrics.sh"
# #71 坏例调试：来源标记（关着不多花时间、开着不改排序）+ tools/debug/trace.py 每个过滤器之后的排序快照。
bash "$project_dir/tests/run_debug_trace.sh"
