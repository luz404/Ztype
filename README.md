# Ztype

**一个完全跑在你 Mac 上的中文输入法：打字、语音、学习、神经模型，全部在本机完成。**

没有云候选，没有账号，没有遥测。你打的每个字、学会的每个词，都只存在你自己的电脑里。

> 我们想要的是一个隐私可控、每个人自己用着顺手的输入法——从语音输入，到为了打得准所需的模型，全在本机。

适用于 Apple Silicon Mac。打字要求 macOS 13 及以上，语音输入要求 macOS 26 及以上。当前版本 0.18.0。

## 亮点

### 🧠 把 Mac 的端侧算力用起来

- **自研的小型 Transformer，跑在 Accelerate 上**。随包附带一个 6 层的中文语言模型，8MB（uint8 量化）。推理代码是我们用纯 C 写的，基于系统自带的 Accelerate 矩阵库，整个推理库只有 **92KB**，不依赖 onnxruntime 之类的运行时。打字时每按一个键，模型会结合光标前的文字，给几条整句候选打分，每键 p95 只要 **1.5 毫秒**。
- **整句多路解码**。语法模型和神经模型一起给几条整句路径打分，长句不会因为一步走错就整句错到底：`woxianghetiandele` →「我想喝甜的了」。
- **系统端侧语音识别**。长按 Fn 说话，松开就上屏，用的是 macOS 26 自带的端侧识别（SpeechAnalyzer），声音不离开本机。在 FLEURS 中文测试集上，最终字错率 9.2%。
- **Apple Intelligence 整理语音文字**。系统支持 Apple Intelligence 时，会再用端侧大模型去掉口头禅、改正同音错字。最多等 1.5 秒；改动太大就不采用，退回原文。不支持的地区只用本地规则和词库处理。

### 🎯 用数字说话，每次改动都过评测

- 内部评测集共 **3,385 句**，涵盖聊天、朗读、公文，再逐字母截成 **92,917 个前缀**。0.18.0 的成绩：整句首选 **77.52%**，打字过程中每个前缀的首选 **44.85%**。
- 每一项排序改动，都要报告「改对了几条、改坏了几条、每键多花几毫秒」。改坏率超过门槛，就不合并。
- 评测工具全部开源，换上你自己的语料就能跑（见下文「评测」）。

### 🪄 越用越懂你，而且你说了算

- **按「最近用没用」排序**：选过 1 次就排第 1；一阵子不用，会退到第 2～4 位，但不会掉出第一屏。人名、自造词选 1 次，以后一直排第 1。
- **选错了能撤回**：上屏后马上删掉，这次选择就不算数。
- **记得你改过的错**：拼音打错后选了纠正的词，下次同样打错，正确的词直接排第一。
- **搬家不用从头来**：可以直接读取**微信输入法**的个人词库，也能导入搜狗导出的词库和文本词库。合并前会自动备份。

### 🔒 隐私是默认设置，不是选项

- 所有功能默认离线。唯一会联网的是「AI 翻译 / 润色」：要你自己填 API Key，并在独立窗口里亲手点按钮，才会发送那个窗口里的文字。
- 剪贴板历史默认关闭。准确度统计只记次数，不记文字，随时可以清空。

### 🛠 好改、好查

- 引擎基于成熟的 [librime](https://github.com/rime/librime)。排序、纠错、学习都是独立的 Lua 过滤器，每个都能单独关掉对比效果。
- `tools/debug/trace.py` 能打印任意一串拼音在每一步之后的候选和来源，排查「为什么这个词排第一」只需要一条命令。
- 46 组专项测试，一条命令跑完全套（约 20 分钟）。测试只用临时目录和造出来的数据，不读你的真实词库。

## 完整功能

**打字**
- 全拼、简拼、中英文混输（`woyongobsidian` →「我用Obsidian」）；单按 Shift 或 Shift + 空格切换中英文，Caps Lock 临时大写。
- 整句多路解码：几条整句同时用语法模型和本地神经模型打分，长句不会一步走错全错（`woxianghetiandele` →「我想喝甜的了」）。
- 本地神经重排：随包一个 8MB 的小模型（不联网），结合光标前的文字在几条整句里挑更通顺的那条；两三字的词也看上文（「就以这个」后 `weili` →「为例」）。
- 纠错：键盘错拼（邻键、换位、重复、漏字母）、打反了但也是合法拼音的（`zhegejingdia` →「这个惊呆」）、可选的模糊音（平翘舌、前后鼻音、n/l、f/h 等）；打对的词不会被纠错抢走首选。
- 打字中途按整句挑切分（`zhuajing` →「抓紧…」），没打完的末音节按补全排（`bowugua` →「博物馆」）。
- 拼音行：候选框上方显示拼音，打错的字母标出来（多打划掉、漏打补上）。
- 候选旁可显示离线英文释义（CC-CEDICT），只作阅读提示，上屏仍是中文。
- 繁体输出（OpenCC，按词转换）。

**学习（都在本机）**
- 选过的词按「最近用没用」排：选 1 次就排第 1，一阵子不用就退到第 2～4，不会掉出第一屏；人名、自造词选 1 次一直第 1。
- 记住改过的错：打错拼音选了纠正后的词，下次同样打错直接排第一。
- 上屏后马上删掉，这次学习就撤回（选错了不会被记住）。
- 个人词序、上屏后联想下一个词（默认关）、分开打过的字下次整串打出、粘贴进输入框的新词自动学。
- **导入其他输入法的词库**：支持直接读取**微信输入法**的个人词库，也支持搜狗输入法导出的词库和「词 拼音 次数」这类文本词库；合并前自动备份，后台分批导入，可取消。导入的词按选过 1 次写，不会把对方的次数当成你在 Ztype 里的选择。

**扩展输入**
- 专业词库（医药、生物、计算机、AI、新能源汽车、品牌）、人名候选。
- Emoji 候选；在微信聊天里给微信表情代码（上屏 `[微笑]`，候选框显示对应的系统 Emoji 预览），别的应用给系统 Emoji。
- u 模式拆字 / 笔画（`utututu` → 垚、`uhspn` → 木），v 模式日期（附农历）、数字大写、v1–v9 符号、算式。

**语音和可选服务**
- 语音输入：长按 Fn 说话、松开上屏，用 macOS 自带的端侧识别；上屏前去掉口头词，用本地词库改同音错字。
- AI 翻译 / 润色：默认不执行，需自己配置服务，只有在独立窗口里点「翻译」或「润色」才发送窗口里的文字。
- 剪贴板历史默认关。设置里能看本机准确度统计（首选命中率、每字按键数等，只记次数不记文字，可清空）。

## 评测

排序、词库、模型的改动都要过评测，工具在仓库里公开：

| 工具 | 看什么 |
|---|---|
| `tools/decoder-eval/decoder_eval.py` | 整句首选（`sentence`）、逐字母前缀首选（`prefix`）、两三字词片段（`phrase`） |
| `tools/segmentation-eval/prefix_eval.py` | 打字中途每个前缀的首选，新旧版本逐条对比（改对 / 改坏） |
| `tools/correction-eval/typo_eval.py` | 造出的打错输入能不能纠回来、正确输入会不会被误纠 |
| `tools/neural-eval/`、`tools/word-order-eval/`、`tools/association-eval/` | 神经重排、个人词序、联想 |
| `tools/learned-heat-eval/replay.py` | 用户学习回放：按顺序「打 → 看首选 → 选标准答案 → 时间往前走」 |
| `engine/sentence_cases.json`、`engine/sentence_holdout_cases.json` | Ztype 自己的整句用例和留出集（随仓库公开） |

**评测集不公开**，这里只说明构成和规模。共 **3,385 句**：

| 来源 | 句数 |
|---|---|
| 聊天（KdConv、CrossWOZ、RiSAWOZ 对话） | 1,450 |
| FLEURS 中文朗读稿 | 825 |
| 公文（政府公开文件） | 1,035 |
| Ztype 用例 + 留出集 | 50 + 25 |

逐字母截成前缀共 **92,917** 个。0.18.0 在这套评测上：整句首选 **77.52%**，逐字母前缀首选 **44.85%**（神经重排和整句解码都开）。评测工具从环境变量 **`ZTYPE_EVAL_SET`** 读评测集路径，也可以每次用 `--testset 文件` 指定。用你自己的数据时，文件是 jsonl，每行一个 JSON：`input` 拼音（只含字母）、`gold` 标准答案、可选 `context` 上文，例如：

```sh
export ZTYPE_EVAL_SET=~/my-evalset.jsonl
python3 tools/decoder-eval/decoder_eval.py sentence
python3 tools/segmentation-eval/prefix_eval.py run
```

没设这个变量也没给 `--testset` 时，工具会报错提示要设它。

## 下载安装

不想自己编译的话，到 [Releases](https://github.com/luz404/Ztype/releases/latest) 下载 `Ztype-<版本>-macos-arm64.dmg`。安装包经过 Apple 公证，打开后双击「安装 Ztype」，按提示操作即可。装过旧版也用它升级，词库和学习数据会保留。

装好后到「系统设置 → 键盘 → 文字输入 → 编辑 → ＋」，在「简体中文」里添加「Ztype」。安装包从 `.sha256.txt` 可以核对 SHA-256。

## 自己编译

需要 Apple Silicon Mac、macOS 13 及以上、Xcode Command Line Tools（`xcode-select --install`）和系统自带的 `python3`。

```sh
git clone https://github.com/luz404/Ztype.git
cd Ztype
```

大型词库、语言模型和 librime 动态库不在 Git 里，按锁文件（`engine/*.lock.json`，固定来源和 SHA-256）下载并校验：

```sh
bash scripts/bootstrap.sh --download
```

整句语言模型（约 400MB）先从本仓库 Release `assets-wanxiang-20f968df` 下载（装了 [GitHub CLI](https://cli.github.com/) 就用它，否则直接 HTTPS），再退回上游地址；无论从哪下，字节必须和锁文件一致。Bootstrap 只恢复构建资源，不安装、不注册、不启用输入法，也不碰你的个人词库。

然后：

```sh
bash engine/verify.sh --prebuild   # 引擎契约测试，顺带预编译词库
bash scripts/build.sh              # 产物：build/Ztype.app
bash scripts/test.sh               # 全套回归（约 20 分钟）
bash scripts/test_keyboard.sh      # 键盘边界
```

专项测试在 `tests/run_*.sh`。测试只用临时目录和造出来的数据，不读真实用户词库。

自己编译的 `build/Ztype.app` 是 ad-hoc 签名，只适合在本机试用，装到 `~/Library/Input Methods/`：

- **第一次装**：`bash scripts/install.command`，然后在「系统设置 → 键盘 → 文字输入 → 编辑 → ＋」里添加「Ztype」。
- **已经装过 Ztype（含下载的安装包装的）**：`install.command` 不会覆盖，改用 `bash scripts/upgrade.command`。它只换应用、不动词库和学习数据，旧版会备份到 `~/Library/Application Support/QuietType/App Backups/`。升级前先把输入法切到 ABC 等别的输入法，再在「活动监视器」里退出 `QuietType` 进程（只要 Ztype 还是当前输入法，系统会马上把它重新拉起来，脚本就会拒绝升级），然后按提示输入 `UPGRADE`。

内部可执行文件、输入源标识和数据目录仍沿用旧名 QuietType，以兼容老版本的学习数据。

问题和建议请提 [Issue](https://github.com/luz404/Ztype/issues)；想贡献代码先看 [CONTRIBUTING.md](CONTRIBUTING.md)。

## 一起来做

Ztype 欢迎所有人参与。下面这些方向尤其需要帮手：

- **报坏例**：打出来的首选不对时，提一个 Issue，写清楚拼音、期望的词和实际的结果；附上 `trace.py` 的输出更好。这是让输入法变准最直接的办法。
- **端侧模型**：神经模型目前在 CPU 上通过 Accelerate 运行。把它搬到 Core ML / Neural Engine，或者改成 int8 直接计算，把常驻内存从 21MB 降到 6MB 左右，都还没有人做。
- **专业词库**：医药、计算机、AI 等领域已经有词库，更多领域等你补充（需要来源和许可都清楚的公开数据）。
- **在更多 App 里试用**：输入法和各种 App 的兼容问题，只能靠很多人在很多场景里用出来。

提交改动前请先看 [CONTRIBUTING.md](CONTRIBUTING.md)。合并与否由维护者决定，这是为了让产品方向保持一致。动到排序、词库或模型的改动，请附上评测前后的数字。

## 许可

Ztype 自己写的代码采用 MIT（`LICENSE`）。词库、模型和依赖库各自遵循原来的许可，随仓库和安装包一起保留，**不能把整个项目当成 MIT**：

| 组件 | 用在哪 | 许可 | 文件 |
|---|---|---|---|
| Ztype 代码（宿主、Lua 过滤器、工具、测试） | 全部 | MIT | `LICENSE` |
| librime、librime-lua、librime-octagram | 输入法引擎和插件 | BSD-3-Clause | `engine/licenses/librime-LICENSE`、`engine/licenses/librime-lua-LICENSE`、`engine/licenses/librime-octagram-LICENSE` |
| librime 随带的库：Boost、glog、LevelDB、marisa-trie、OpenCC、yaml-cpp、darts-clone、UTF8-CPP、Lua | 引擎动态库 | 各自许可（BSL-1.0、BSD、Apache-2.0、MIT 等） | `engine/licenses/boost-LICENSE_1_0.txt`、`engine/licenses/glog-LICENSE`、`engine/licenses/leveldb-LICENSE`、`engine/licenses/marisa-trie-LICENSE`、`engine/licenses/opencc-LICENSE`、`engine/licenses/yaml-cpp-LICENSE`、`engine/licenses/COPYING.darts-clone`、`engine/licenses/utf8cpp-LICENSE-header.txt`、`engine/licenses/Lua-LICENSE` |
| OpenCC 的依赖 | 繁简转换数据的构建 | 各自许可 | `engine/licenses/opencc-deps-google-benchmark-LICENSE`、`engine/licenses/opencc-deps-googletest-1.15.0-LICENSE`、`engine/licenses/opencc-deps-marisa-0.2.6-COPYING.md`、`engine/licenses/opencc-deps-pybind11-2.13.1-LICENSE` |
| 雾凇拼音 rime-ice | 主词库、英文词表、Emoji 对照、末音节补全表 | GPL-3.0 | `engine/licenses/rime-ice-LICENSE`、`engine/licenses/rime-ice-ATTRIBUTION.txt`、`engine/licenses/rime-ice-CREDITS.md` |
| 万象语言模型 RIME-LMDG | 整句语法模型（原样随包） | CC BY 4.0 | `engine/licenses/RIME-LMDG-LICENSE`、`engine/licenses/RIME-LMDG-ATTRIBUTION.txt` |
| msime keystroke-reranker 8M | 本地神经重排模型（原样随包） | Apache-2.0（另附语料署名） | `engine/licenses/msime-keystroke-reranker-LICENSE`、`engine/licenses/msime-keystroke-reranker-NOTICE` |
| rime-pinyin-simp（AOSP 字频） | 拼音方案（改编）、单字字频 | Apache-2.0 | `engine/licenses/rime-pinyin-simp-LICENSE`、`engine/licenses/quiet-character-frequencies-ATTRIBUTION.txt` |
| 中文维基百科条目名 | 专业词库 | CC BY-SA 4.0 | `engine/licenses/CC-BY-SA-4.0.txt`、`engine/licenses/zhwiki-ATTRIBUTION.txt` |
| THUOCL | 专业词库（医药） | MIT | `engine/licenses/THUOCL-LICENSE` |
| Chinese-Names-Corpus | 人名统计表 | Apache-2.0 | `engine/licenses/Chinese-Names-Corpus-LICENSE`、`engine/licenses/Chinese-Names-Corpus-ATTRIBUTION.txt` |
| LCCC | 口语短句表 | MIT | `engine/licenses/LCCC-LICENSE`、`engine/licenses/LCCC-ATTRIBUTION.txt` |
| rime-radical-pinyin | u 模式拆字 | GPL-3.0 | `engine/licenses/rime-radical-pinyin-LICENSE`、`engine/licenses/u-mode-ATTRIBUTION.txt` |
| rime-stroke | u 模式笔画 | LGPL-3.0 | `engine/licenses/rime-stroke-LICENSE`、`engine/licenses/rime-stroke-AUTHORS` |
| pinyin-data、phrase-pinyin-data | 单字读音、多音字按词注音 | MIT | `engine/licenses/pinyin-data-LICENSE`、`engine/licenses/phrase-pinyin-data-LICENSE` |
| chinese-poetry、chinese-xinhua | 语音输入的古诗文、成语纠错 | MIT | `engine/licenses/chinese-poetry-LICENSE`、`engine/licenses/chinese-xinhua-LICENSE` |
| Unicode 数据 | Emoji 版本、读音来源 | Unicode License v3 | `engine/licenses/Unicode-3.0-LICENSE.txt` |
| CC-CEDICT | 候选英文释义 | CC BY-SA 4.0 | `Resources/Translations/ATTRIBUTION.txt` |

每份数据的固定来源、版本和 SHA-256 记在 `engine/*.lock.json`，改编方式写在对应的 ATTRIBUTION 文件里。
