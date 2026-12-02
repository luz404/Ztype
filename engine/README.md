# QuietType 本地引擎

引擎是官方 **librime 1.17.0** macOS universal 预编译包，加载核心及官方 **librime-lua / librime-octagram**；不加载predict。字词数据固定于iDvel/rime-ice提交 `99662ba01e3affa6a0f009174ca530b887bac3b6`：8105/base/ext/tencent合计1,872,860条源记录；英文与中英混合数据来自同一提交。原始文件、许可与归属均保留。腾讯扩展来自开放的词向量词表，只作为本机字典，不包含腾讯服务。

原创Lua过滤器`quiet_rank`在Rime分页前对单声母候选使用AOSP来源字频，再考虑宿主提供的近期明确选词。它保留候选对象，最多预看256项，随后继续输出全部剩余候选，不按英文释义筛选。`quiet_english_correct`对6–24字母输入给出最多3个一次编辑纠正；准确英文和中文仍由各自词典产生。短期优先规则是QuietType自己的设计，不等于复原了微信输入法的专有模型权重。

`QTSelectionMemory`用本机JSON保存最多512个输入对应的最近选择，7天后不再作为短期优先。Rime原生userdb继续保存长期词频。分两次提交的相邻单字经客户端光标和已提交正文校验后，用独立引擎会话学成词；最多检查256个候选；40毫秒是枚举与选择循环的软预算，不包含会话预热，不能抢占一次native API调用。教学会话在引擎启动时预热并复用，与正在输入的会话隔离。无法确认文本相邻时放弃额外组词，正常输入不受影响。

`quiet_pinyin.schema.yaml` 提供全拼、简拼、`v` 输入 ü、音节切分、9 个一页的候选、输入中的补全与组句，以及本地用户词频学习。0.6 使用未修改的 RIME-LMDG 万象 LTS 简体搭配模型（398,354,476 字节，CC BY 4.0），在当前组合串内为不同切分和同音字词评分，并保留最多4条整句备选。`contextual_suggestions: false`，不把跨编辑位置的旧提交历史冒充宿主前文，不使用NNLM或云端。模型缺失会明确拒绝启动，构建前验证资源SHA，避免静默回到旧排序。

专业词库（#40）：`quiet_domain.dict.yaml`（常开：医药、生物学术语、计算机、AI、新能源汽车、品牌商标）低权重 import 进 `quiet_lexicon`；`quiet_taxonomy.dict.yaml`（生物分类名 ××属、××科，默认关）是独立的表，由 `lua/quiet_taxonomy.lua` 在选项 `quiet_taxonomy`（设置「收录生物分类名」）打开时才查，不学习、只出整词。两张表由 `scripts/prepare_domain_lexicon.py` 从锁定版本的输入生成（`domain-lexicon.lock.json`：中文维基词条标题子集、2025 国家医保药品目录通用名、THUOCL 医学；加 `domain-lexicon/` 下的商品名、品牌小表和读音校对表），**自己重新注音**，不用 zhwiki 原注音；雾凇已有的词跳过。读音纠偏候选（`quiet_phonetic`）不再固定插在第 2–5 位，由 `quiet_phonetic_merge.lua` 按词频和正确拼音的整词比较后再插（学过的仍紧跟首选），`zhengji` 的「政绩」、`shiyan` 的「试验」回到前 3。

中文错拼由公开419音节生成3260条受限单次编辑边（邻键、换位、重复键、漏非首字母；换位和漏字母只在由音节表推出的合法字母对上做；#63 起不再派生正好是别的音节开头的错拼，如 zhi→zho）。2419条与两侧合法音节边界都不冲突的映射使用native `fuzz`（0.5），让完整错拼路径优先于随机简拼扩句；793条可能与后续音节拼接的映射保留`correction`（0.01）。#69 另有48条错拼结果本身是合法音节的换位（dai→dia、guo→gou…），用`correction`再加4次 log(0.5)，守门规则让它们排在精确或补全候选之后（见 docs/技术评估/69-合法音节换位纠错.md）。生成脚本支持按错拼类型再加 log(0.5) 的代价（TYPE_STEPS），评测后都取 0。#62 纠错守门（lua/quiet_correction_guard.lua）让精确候选排在纠错候选前面。除 #69 的48条换位外不扩展已有合法音节，不连锁改写，不包含单词或句子例外。所有候选仍有原生拼音码，选择后可正常学习。此版本没有上屏后的下一词预测。没有云词库、账号、自动更新、遥测或同步任务。

人名候选（#38，`lua/quiet_names.lua`）：当前这段拼音是「常见姓氏 + 两个音节」、两个音节在两字名频率表里有、而且主路首选是拼出来的句子（不是整词）时，给最多2个「姓 + 两字名」候选，插在第2、3位；首选是整词（如`zhangwei`→张伟）时首屏不变，人名排在主路前12个之后。只在人名之间按「姓氏次数×两字名次数」排，不改整句模型。选中后用`Memory:update_userdict`记进个人词库，暂停学习（`quiet_pause_learning`、`quiet_pinyin_paused`）时不写，上屏后马上退格会和主翻译器的学习一起撤销。数据是`scripts/prepare_name_tables.py`从Chinese-Names-Corpus固定提交统计出的姓氏频率表（324个姓）和出现≥3次的两字名频率表（53,618个），不含全名；姓氏读音人工校对表在`scripts/name_tables/surname_readings.tsv`，来源和SHA见`names.lock.json`。测试：`bash engine/names.sh`（`verify.sh`会调用）。

金刚区（#48，`lua/quiet_core_zone.lua`）：每个输入不受学习影响的首屏前4（`quiet_static`：同一部词典、不开用户词库，再按`quiet_phonetic_merge`插入没学过的读音纠偏候选）里，整段、真词条、静态权重≥-8.5（≈词频20,400，第3,000个常用字的词频）的算常用词。学过的字词（Rime用户词库`commit_count`、学过的读音纠偏、宿主最近选择次数、#45英文常用词次数，取最大）选够3次才能进前4，不够时排在常用词后面，最多第5；常用词没被选够3次时也保持静态顺序。够3次的也只能排在次数比它多或相等的常用词后面（常用词没选过算0），例：仕5次、是28次时打`shi`是「是 仕 时 事」。前4里一个常用词都没有（如`lingshijie`的令世界、零食界）就不保护。首屏前4没有次数不够的学习候选时原样输出，不查静态词典。测试：`engine/core_zone.c`（`verify.sh`会调用，含旧用户词库一组）；评估和数据见`docs/技术评估/48-高频字词金刚区.md`。

Emoji 候选（#42，`lua/quiet_emoji.lua`，挂在`quiet_rules`之后）：第1个候选覆盖整段输入、至少两个字、表里有时，在第2位插它的表情（一个词最多1个，原第2位起顺延，第1位不动）；单字不给。宿主按当前应用设会话属性`quiet_emoji_mode`：`system`给系统Emoji，`wechat`（微信`com.tencent.xinWeChat`、`com.tencent.xWeChat`）给`[微笑]`这类文字代码、没有代码的词给系统Emoji，`off`/空不出（设置「Emoji 候选」，默认开）；`quiet_emoji_max_version`是这台macOS能显示到的Emoji版本，更新的不给。表情是独立的`Candidate`，不进Rime词频；comment是宿主专用标记`\x1EQTE1\x1F`，宿主见到就不写最近选择、不学相邻词、不转繁体。数据`lua/quiet_emoji_data.lua`由`scripts/generate_emoji_resources.py`从雾凇`opencc/emoji.txt`（GPL-3.0）和Unicode `emoji-test.txt` 17.0生成，微信代码表是自建的`scripts/emoji_tables/wechat_emoji.tsv`（109个，只有文字）；来源和SHA见`emoji.lock.json`。测试：`bash engine/emoji.sh`（`verify.sh`会调用，含高频3000词开/关表情首选对照）、`tests/emoji_lua_test.py`。

繁体输出（#55）：引擎、Lua 过滤器和学习全程只处理简体；宿主 `src/QTChineseConverter.mm` 直接调用 librime 里静态链接的 OpenCC（`opencc::Config` / `Converter`），用 `share/opencc/` 的 OpenCC 默认 `s2t.json` / `t2s.json` 按词转换候选显示、上屏和选中文字。没用 librime 的 `simplifier`：它会把 `get_commit` 的上屏文字也变成繁体，宿主的最近选择和片段学习会记成繁体。数据取自 BYVoid/OpenCC 556ed22（与 librime 1.17.0 编进去的版本一致，Apache-2.0，许可证 `licenses/opencc-LICENSE`），`.ocd2` 由 `scripts/prepare_opencc_data.py`（`--fetch` 先下载）用同一个 librime 生成，来源和 SHA 见 `opencc-data.lock.json`，`verify_assets.py` 校验。数据缺失时退回系统的逐字转换。测试：`tests/run_traditional_output.sh`。

## 应用集成

- `include/rime_api.h`：公开 C ABI。
- `lib/librime.dylib` → `librime.1.dylib` → `librime.1.17.0.dylib`：复制到 `.app/Contents/Frameworks`，保留符号链接；主程序添加 `@executable_path/../Frameworks` 到 rpath。
- `share/`（包括离线`.gram`）：完整复制到 `.app/Contents/Resources/rime`。
- `licenses/`：随应用一起分发；`upstream/` 和 lock JSON 提供来源记录。
- 核心 dylib 仅链接系统 `libSystem.B.dylib` 和 `libc++.1.dylib`；其他依赖静态并入官方构建。二进制含 arm64 与 x86_64。最低系统版本由 Mach-O 声明为 arm64 11.0、x86_64 10.15；应用自己的最低版本另行决定。

初始化顺序是 `rime_get_api()` → `setup(&traits)` → `initialize(&traits)` → `start_maintenance(...)` / `join_maintenance_thread()` → `create_session()` → `select_schema(session, "quiet_pinyin")`。输入走 `process_key`；按顺序读取 `get_commit` 和 `get_context`，成对调用 `free_commit`、`free_context`。上下文中的候选有的只覆盖输入串前一部分，选择后可能继续组词，不能把任意候选直接当成最终上屏文本。应用应以上述 `get_commit` 的结果作为最终上屏内容。

将 `shared_data_dir` 指向应用内资源；将 `user_data_dir` 指向独立的本地用户目录；将 `app_name` 设为 `rime.quiettype`。应用设 `min_log_level=2`，日志目录为用户数据内的 `logs`，仅保留错误诊断，不记录按键或候选正文。每个输入上下文保有独立 session，所有 API 调用应由应用串行调度。销毁 session 后在进程退出时 `finalize()`。

字典与长期用户词频持久化发生在用户数据目录中的 `quiet_pinyin.userdb/`，近期偏好存入同目录的 `quiettype_choices.json`，不应打进分发包。不要调用 `sync_user_data()`。新部署可能在用户目录生成构建缓存与安装标识；共享预编译字典在 `share/build/`。

## 可复现验证

只需 macOS 的 Command Line Tools，无需 Homebrew 或额外编译依赖：

```sh
bash engine/verify.sh --prebuild
```

脚本在临时隔离目录编译C测试，包含原生分页、泛化单字排序、近期选择覆盖、英文产品名与一次编辑纠错、中英文分段组合、中文拼音纠错及跨进程学习、整句模型与备选句学习；基础测试验证 `nihao → 你好`、`zhongguo → 中国`、`xian` 多候选、翻页、上屏、退格、取消；再验证 `weibo` 默认首选“微博”，选择非首位的“微波”20次，关闭并重启后“微波”升至首位。测试记录在 `verification.txt`。测试资料不包含用户的真实输入历史。

执行 `bash engine/quality.sh` 可重跑59个手工诊断输入：0.5为57/59首选、58/59首屏，0.6为58/59首选、59/59首屏。开发时固定的50句为39→44首选、39→47首屏；其中1条参考拼写有误，排除后的有效分母为49，分子不变。另25句预先固定检查在首次模型评估中18→20首选、18→25首屏；之后修复中文纠错集成时将这25句作为回归重跑，结果不变，未根据它们修改模型参数。它们都不是代表性准确率评估。

`meifenxiwan`、`wozhuzailiwu`现在首选“没分析完”“我住在里屋”。模型仍可能选错，例如“不需要联网也可以使用”“前面这个词选错了”在25句检查里分别降为第4、第3，已完整记录于`../validation/sentence-holdout-regression-v060.json`。1983条合法词拼写首选仅`linqiao`从“林巧”变“林桥”（两者都需语境），200条中英碰撞输入首选保持不变。

升级验证用合成0.5用户目录及旧schema/prism缓存，调用非强制maintenance加载0.6后，新模型/纠错生效，已学习的“微波”仍首选，近期记忆JSON逐字节不变；见`../validation/upgrade-v060.json`。不删除或重置长期userdb。一次新测试profile的部署约144ms，首个session约72ms，进程峰值RSS约205MiB；这不是OS冷缓存或完整GUI应用内存测量。资源和逐键耗时证据在`../validation/`。

恢复引擎资源时才需要网络：

```sh
python3 engine/fetch.py
```

下载脚本只取 lock JSON 内固定版本与提交的文件，逐个校验 SHA-256（有字节数的同时校验字节数）。整句模型上游 LTS 会原地换文件，所以 lock 里给它列了多个来源按顺序试：先是本项目私有仓库 Release `assets-wanxiang-20f968df`（用 GitHub CLI `gh release download`，需要先 `gh auth login`；gh 不在 PATH 时可设 `ZTYPE_GH`），最后才是上游地址；哪个来源都必须字节完全一致，失败的半截文件会删掉。拿不到时用 `scripts/bootstrap.sh --from-source` 从完整源码包恢复。恢复后可再次执行验证脚本。不会安装输入法、改变系统设置或写入全局库目录。

## 来源与许可

- [librime 1.17.0](https://github.com/rime/librime/releases/tag/1.17.0)：BSD-3-Clause。
- [librime-octagram 固定提交](https://github.com/lotem/librime-octagram/tree/dfcc151)：官方release插件，仓库LICENSE为BSD-3-Clause；源wrapper头的历史GPL标注差异原样记录在`sentence-model.lock.json`。
- [RIME-LMDG 万象LTS](https://github.com/amzxyz/RIME-LMDG/releases/tag/LTS)：CC BY 4.0，模型不修改；完整许可、作者归属及SHA随包附带。
- [Rime Ice 固定提交](https://github.com/iDvel/rime-ice/tree/99662ba01e3affa6a0f009174ca530b887bac3b6)：运行时核心词库，GPL-3.0。
- [pinyin-simp 固定提交](https://github.com/rime/rime-pinyin-simp/tree/0c6861ef7420ee780270ca6d993d18d4101049d0)：Apache-2.0，字典源自 Android 开源拼音项目。
- [Chinese-Names-Corpus 固定提交](https://github.com/wainshine/Chinese-Names-Corpus/tree/47d4af8d816f6212787ddfc49173cac3b994b58d)：Apache-2.0；只随包分发统计出的姓氏、两字名频率表，语料本身不进仓库，见`licenses/Chinese-Names-Corpus-ATTRIBUTION.txt`。
- 专业词库（#40）：`share/quiet_domain.dict.yaml`、`share/quiet_taxonomy.dict.yaml` 含[中文维基百科](https://zh.wikipedia.org)词条标题子集（维基百科编者；经 [felixonmars/fcitx5-pinyin-zhwiki](https://github.com/felixonmars/fcitx5-pinyin-zhwiki) 0.3.1 / zhwiki-20261018），按 **CC BY-SA 4.0** 发布，署名与改动说明见 `licenses/zhwiki-ATTRIBUTION.txt`，许可全文 `licenses/CC-BY-SA-4.0.txt`；只约束这两个数据文件。药名另取自 2025 国家医保药品目录（官方文件）和 [THUOCL](https://github.com/thunlp/THUOCL/tree/a30ce79)（MIT，`licenses/THUOCL-LICENSE`）。设置「关于 Ztype」的「专业词库」一行显示来源和致谢。
- 口语短句（#58）：`share/quiet_colloquial.dict.yaml` 由 `scripts/prepare_colloquial_phrases.py` 从 [LCCC-base](https://github.com/thu-coai/CDial-GPT)（清华 thu-coai，**MIT**，原文为清洗过的微博对话）统计 2–6 字小句的出现对话数生成，只补雾凇、`quiet_terms`、`quiet_domain` 没有的短句，统一低权重，不改雾凇任何词条；语料只在开发时下载、不进仓库、不随包，只随包分发短句表。固定版本和 SHA 见 `colloquial.lock.json`，许可 `licenses/LCCC-LICENSE`，出处和改动说明 `licenses/LCCC-ATTRIBUTION.txt`；人名和刷屏句排除表在 `scripts/colloquial_tables/exclude.txt`。表头必须写明 `columns: text / weight`（0.14.0–0.17.0 漏写，权重被当成编码，整张表没生效；0.18.0 #83 修好，见 `docs/技术评估/83-词库缺词排查和补词.md`）。
- 依赖的许可证原文见 `licenses/`，固定来源见 `dependency-licenses.lock.json`。Marisa 提供 BSD / LGPL 双许可，此处按 BSD 条款分发。Boost 的原始 release 元数据没有记录精确头文件版本，附 BSL-1.0 文本并在 lock 中明确记录这一局限。
- `quiet_pinyin.schema.yaml` 从上游方案裁剪改编，沿用 Apache-2.0，并在文件头注明改动；其他自写的 QuietType 配置、下载脚本与测试采用项目 MIT 许可。没有使用微信输入法的私有词库、模型或代码。
