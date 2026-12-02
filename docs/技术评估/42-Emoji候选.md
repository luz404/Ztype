# #42 Emoji 候选：技术评估（2026-11-02，引擎与词库）

用户原话：「增加 Emoji 候选词，例如 weixiao→微笑→[微笑]。」

用户已定（11-02，Issue #42）：**在微信里给 [微笑] 这类微信表情代码，在别的应用里给系统 Emoji 😊**；设置里可以关；表情候选排第 2～3 位，不抢第一位。

本轮只做评估，不改产品代码。行号以本分支（已合并 `origin/release/0.9.4`，`e243db0`）为准。worktree 里没有 `engine/lib`，没有编译、没有跑引擎；数据来源是在 GitHub / 官方站点上取样核对的，没有下载整份数据。

---

## 1. 现状和原因

### 1.1 引擎里没有任何表情相关的东西

- 翻译器链（`engine/share/quiet_pinyin.schema.yaml:38-44`）：本地工具、标点、主拼音、读音纠错、英文、英文纠错，没有表情。
- 过滤器链（`quiet_pinyin.schema.yaml:45-52`）：`quiet_phonetic_merge` → `uniquifier` → `quiet_rank` → `quiet_rules` → `quiet_correction_hint`，没有 `simplifier`，也没有表情过滤器。
- `engine/share/` 下没有 `opencc/` 目录。不过打包的 librime 1.17.0 本身带 OpenCC（`engine/licenses/opencc-LICENSE`），所以原生 `simplifier` 是能用的，只是没配。

### 1.2 宿主已经知道当前是哪个应用

- `activateServer:` 里从 client 取 `bundleIdentifier`，存进 `_applicationID`（`src/QTInputController.m:226`）。现在只用来记每个应用的中英文状态（`:227-232`、`:786`）。
- 宿主给引擎传参数都用 session property，例如 `quiet_candidate_rules`（`:253-260`）、`quiet_custom_codes`（`:262-267`）、`quiet_local_tools`（`:313-317`），而且都只在「没有正在输入的拼音」时更新（`hasInput` 判断，`:241-242`），避免打字时候选重排。表情的开关和「当前是不是微信」也可以照这个做法传。

### 1.3 和表情候选会撞上的现有逻辑

| 位置 | 现在做什么 | 对表情的影响 |
|---|---|---|
| `quiet_rank.lua:44-51`、`:75-80` | 宿主记下「这个拼音上次选了哪个词」（`quiet_recent_choices`），下次把它提到第一位 | 如果用户选了 😊，宿主会把「weixiao → 😊」记下来（`QTInputController.m:413`），下次 😊 可能抢第一位。表情过滤器排在 `quiet_rank` **之后**时，`quiet_rank` 在它的流里找不到 😊，不会提前；但最好宿主也**不记表情**（见 4.5） |
| `QTInputController.m:413-416` | 上屏后记近期选词、相邻词学习 | 表情不该进学习。现在只有本地工具（`isLocalToolText:`，`:319-324`）和 v 模式（`:1260`）会跳过 |
| `QTInputController.m:356-361` | 「输出繁体」打开时，所有上屏文字用 `Hans-Hant` 转换 | `[发呆]` 会变成 `[發呆]`，微信可能不认。表情候选要绕过繁体转换 |
| `QTInputController.m:464-490` | 候选显示：英文释义、本地工具注释、#44 纠错标记 | 表情候选不需要注释；`[微笑]` 本身就是文字，直接显示 |
| `QTPreferencesWindow.m:74-75` | 分号 / 单引号、单按 Command 选第 2 / 第 3 候选 | 表情占了第 2 位以后，习惯用分号选第二个词的用户会选到表情。这是「排第 2 还是第 3」要用户拍板的原因（第 8 节第 2 条） |
| 主翻译器的原生学习 | `quiet_main.lua:10-13` 只记住原生 Phrase / Sentence | 如果表情做成 `ShadowCandidate`（挂在「微笑」上），选 😊 时 librime 会按「微笑」记一次词频；做成独立的 `Candidate` 就完全不进词库。推荐后者（见 3.2） |

---

## 2. 数据来源与许可证

### 2.1 「中文词 → 系统 Emoji」

| 数据 | URL | 许可证 | 格式 / 规模 | 评价 |
|---|---|---|---|---|
| **Unicode CLDR 中文注释** `common/annotations/zh.xml`、`common/annotationsDerived/zh.xml`（release-49，2026-10-21） | https://github.com/unicode-org/cldr/blob/main/common/annotations/zh.xml 、https://github.com/unicode-org/cldr/blob/main/common/annotationsDerived/zh.xml ；许可 https://github.com/unicode-org/cldr/blob/main/LICENSE 、https://www.unicode.org/license.txt | **Unicode License v3**（文件头 `SPDX-License-Identifier: Unicode-3.0`），类似 MIT，可商用，保留版权和许可声明即可 | 每个 emoji 一行关键词，`|` 分隔，例：`😊 害羞 | 微笑 | 满意 | 笑脸相迎 | 羞涩 …`、`🤦 尴尬 | 扶额 | 捂脸 | 无语 …`。约 1975 个 emoji，Derived 另含肤色、性别变体 | 许可最干净。缺点：有「脸」「笑」「人」这类泛词（一个词对应几百个 emoji），缺网络用语（「吃瓜」查不到 🍉），要清洗 |
| **rime-ice（雾凇）** `opencc/emoji.txt` | https://github.com/iDvel/rime-ice/blob/main/opencc/emoji.txt ；许可 https://github.com/iDvel/rime-ice/blob/main/LICENSE | **GPL-3.0**（仓库 LICENSE；README 写 GPL-3.0 only）。README 只说「纯手搓的 Emoji」，没有另外的来源声明 | OpenCC 文本：`微笑\t微笑 😊`、`笑哭\t笑哭 🤣 😂`、`吃瓜\t吃瓜 🍉`。4857 行，简体，已收 Emoji 17.0 | 质量最好、口语词全、简体。**我们已经按 GPL-3.0 原样随包分发 rime-ice 的词典**（`engine/licenses/rime-ice-ATTRIBUTION.txt`、`engine/downloads.lock.json`），再加一份同仓库同许可的数据，没有引入新的许可类别 |
| rime-emoji | https://github.com/rime/rime-emoji ；`AUTHORS` 写明 `opencc/*.*` 以 LGPL 发布 | **LGPL-3.0** | `opencc/emoji_word.txt` 4669 行、`emoji_category.txt`；**繁体**，大量 emoji 带 U+FE0F，要繁转简和清洗 | 繁体数据转简体有错字风险，不选 |
| emojibase `packages/data/zh/` | https://github.com/milesj/emojibase | **MIT**（中文内容本身来自 CLDR，要同时保留 Unicode 声明） | JSON，label + tags | 等于 CLDR 的 JSON 版，没有额外价值 |
| drsmile1001/rime-emoji | https://github.com/drsmile1001/rime-emoji | **没有 LICENSE**（保留所有权利） | — | **不能用** |

结论：没找到「规模像样又是 MIT」的中文关键词表。两条路：

- **路线甲（推荐）**：用 rime-ice 的 `emoji.txt`，和现有 rime-ice 词典同样处理——原文件固定提交号、记 SHA-256、原样随包、附 GPL-3.0 许可和归属，派生出来的 Lua 数据也标 GPL-3.0、不改标 MIT（照 `rime-ice-ATTRIBUTION.txt` 现在的写法）。
- **路线乙**：只用 CLDR（Unicode License v3）倒排，再加一张我们自己整理的口语热词表（吃瓜、裂开、狗头……，原创，MIT）。许可最干净，但要自己清洗泛词、补热词，效果一开始不如雾凇。

两条都可以做；选哪条要看用户（第 8 节第 1 条）。

### 2.2 微信表情代码（[微笑] [呲牙] [捂脸] …）

- **腾讯没有公开的代码表文档**。公众平台消息接口里只有「`/::)`、`[微笑]` 都按文本发」的约定；小程序官方表情组件（https://github.com/wechat-miniprogram/miniprogram-component-plus ，MIT，已归档）里只有图片，没有代码列表。
- 社区整理的列表（只用来核对名字，**不复制文件**）：
  - YiJio/emoji-chinese `_map/wxNew.json`（https://github.com/YiJio/emoji-chinese ，**GPL-3.0**），141 条，带中英文代码和近似 emoji，如 `["[微笑]", "[Smile]", "🙂"]`。
  - xxk8/wechat-emojis（https://github.com/xxk8/wechat-emojis ，代码 **MIT**，图片明确排除、版权归腾讯），109 个名字。
  - qiuyinghua/wechat-emoticons（https://github.com/qiuyinghua/wechat-emoticons ，**GPL-3.0**），`/::)` 旧符号码到英文名。
  - mingtianyihou33/wechat-emoji-parser（https://github.com/mingtianyihou33/wechat-emoji-parser ，**MIT**）。
- 数量：现在聊天面板里的小黄脸约 105～110 个。近年新增：2019 年底～2020 年初 [吃瓜][加油][汗][天啊][Emm][社会社会][旺柴][好的][打脸][哇]，同期 [嘿哈][捂脸][奸笑][机智][皱眉][耶]；2020-11（7.0.20）[翻白眼][666][让我看看][叹气][苦涩][裂开]；2021-01（8.0）只加动画，没有新代码；2025 年以来没查到成批新增。
- **能不能收录**（常见观点，不是法律意见）：
  - 「微笑」「裂开」这种短词名称一般认为没有独创性，不构成著作权法上的作品（国家版权局版权管理司 1996 年、2001 年的答复都倾向于标题、名称不由著作权法保护）。
  - 表情**图片**是美术作品，版权归腾讯，**绝对不收图片**，候选框里也只显示文字 `[微笑]`。
  - 整张表按腾讯的固定顺序照搬，有一点「汇编」的味道；我们**自己按拼音重新排、自己写成数据文件**，更稳妥。
  - 「微信」是腾讯商标：设置里可以描述性地写「在微信里输入微信表情代码」，不用微信图标、不暗示合作。
  - 输入法只是在本机输出文字，不调用微信接口、不改微信客户端，不碰《微信软件许可及服务协议》里禁止外挂的条款。
- **推荐做法**：自己写一份 `quiet_wechat_emoji` 表（原创整理，MIT），每行「代码名 → 拼音键」，如 `[微笑] weixiao`、`[呲牙] ciya`、`[捂脸] wulian`；另加一小批我们自己定的同义词（如「笑哭」→ `[破涕为笑]`）。名字逐个和上面两份列表核对，**最后以真机微信面板为准**（第 6 节）。

### 2.3 Emoji 版本和 macOS 显示

来源：Emojipedia 各版本更新日志（https://blog.emojipedia.org/ios-16-4-emoji-changelog/ 、https://blog.emojipedia.org/ios-17-4-emoji-changelog/ 、https://blog.emojipedia.org/apple-ios-18-4-emoji-changelog/ 、https://blog.emojipedia.org/apple-ios-26-4-emoji-changelog/ ）。

| macOS | 能显示到 Emoji |
|---|---|
| 13.0～13.2 | 14.0 |
| 13.3～13.7、14.0～14.3 | 15.0 |
| 14.4～14.x、15.0～15.3 | 15.1 |
| 15.4～15.x、26.0～26.3 | 16.0 |
| 26.4 及以后 | 17.0 |

Ztype 最低支持 macOS 13.0（`Resources/Info.plist` 的 `LSMinimumSystemVersion`、`scripts/build.sh:48`）。雾凇已经收了 17.0 的 🫪、🫯，在老系统上会显示成方块。

**做法**：生成数据时，用 Unicode 官方 `emoji-test.txt`（https://unicode.org/Public/emoji/latest/emoji-test.txt ，Unicode License v3，每行带 `E15.0` 这样的版本号）给每个 emoji 标上版本；宿主按 `NSProcessInfo.operatingSystemVersion` 查上表，把「最多显示到哪个版本」作为 property 传给引擎，过滤器丢掉更新的。不用运行时探测字体（ZWJ 组合序列探测不准）。

---

## 3. 实现方式：可选方案

### 3.1 方案对比

| 方案 | 做法 | 优点 | 缺点 |
|---|---|---|---|
| A 原生 `simplifier` + OpenCC | 雾凇的做法：`simplifier@emoji`，`opencc_config: emoji.json`，`option_name: emoji`；微信再配一个 `simplifier@wechat_emoji`，宿主按应用切换两个开关 | 不写代码；雾凇的文件直接能用 | ① 匹配到的词**不管排第几**都在它后面插表情，没法保证「第 2～3 位」；② 一个词有几个表情就插几个；③ 单字（猫、笑、心）也会插，把常用的第二个词挤下去；④ 没法按 macOS 版本过滤（除非按系统版本生成多份 OpenCC 词典）；⑤ 插的是 ShadowCandidate，选表情时 librime 会给原词记一次词频；⑥ 要随包带 `opencc/` 目录，文本词典启动时要加载 |
| **B Lua 过滤器（推荐）** | 新建 `engine/share/lua/quiet_emoji.lua`，挂在 `quiet_rules` 之后、`quiet_correction_hint` 之前；数据由脚本生成一个 Lua 表模块（和现有 `quiet_character_frequencies.lua` 一样的做法） | 位置、个数、单字过滤、版本过滤、微信 / 系统切换全在一处控制；生成独立 `Candidate`，不进任何学习；只看前几个候选，不拖慢 | 要写一个过滤器和一个生成脚本 |
| C 宿主插入 | 宿主拿到候选列表后自己插表情 | 不碰引擎 | 宿主的候选窗口是 Rime 菜单的「窗口」（`QTInputController.m:1226-1228` 的注释），按绝对序号选词、翻页、学习都和 Rime 的序号绑定，插一个外来候选要改一大片；**不选** |

### 3.2 推荐方案 B 的细节

**挂的位置**：`quiet_pinyin.schema.yaml` 的 `filters` 里，`lua_filter@*quiet_rules` 之后插入 `lua_filter@*quiet_emoji`。这样「近期选词提前」「固定 / 隐藏规则」都先排完，表情最后插，位置才是最终位置。`quiet_pinyin_paused.schema.yaml`（「暂停学习」时用的方案）是 `__include: quiet_pinyin.schema:/` 整份继承的（第 7 行），不用另改。

**流程**（每次只看前 3 个候选，缓冲很小）：

1. 读 property `quiet_emoji_mode`：`off` / `system` / `wechat`，以及 `quiet_emoji_max_version`（如 `15.1`）。`off` 时原样放行。
2. 从翻译流里取前 3 个候选，找第一个满足条件的「锚点」：覆盖整个输入（`start == 0 and _end == #input`）、文字在表里、文字**至少 2 个字**（见第 8 节第 3 条）。
3. 按模式取表情：
   - `wechat`：先取微信代码（如 `[微笑]`），最多 1 个；该词没有微信代码时，退回系统 Emoji（见第 8 节第 4 条）。
   - `system`：取系统 Emoji，按数据里的顺序取前 1～2 个，丢掉版本超过 `max_version` 的。
4. 生成 `Candidate("quiet_emoji", 0, #input, 表情, "")`，放在第 2 位（锚点是第 1 个时）；锚点在第 2、3 位时放在锚点后面，但最多到第 3 位。第一个候选永远不动。
5. 其余候选原样往后吐。

**一个词对应多个表情时怎么排**：

- 数据里每个词的表情顺序就是优先顺序（雾凇是手工排的，第一个最贴切；CLDR 路线按「这个词是不是该 emoji 的标准名（tts）」→「关键词在该 emoji 里排第几」→ emoji 本身的常用度排）。
- 默认只插 1 个，最多 2 个（第 2、3 位）。肤色、性别变体（🤦‍♂️ 🤦‍♀️）只留无性别 / 默认黄色那个。
- 表情不进学习，所以不会因为选过而自己往前跑；以后如果用户想要「常用表情记住」，单独再做。

**数据文件**：

- `scripts/generate_emoji_resources.py`：读固定提交的源文件 + `emoji-test.txt`，清掉 U+FE0F 不一致、单字、泛词，生成 `engine/share/lua/quiet_emoji_data.lua`（`{["微笑"]={"😊", v=…}, …}`）和 `quiet_wechat_emoji_data.lua`。源文件和 SHA-256 记进 `engine/downloads.lock.json`。
- 规模：系统表情约 4 千个词条，微信约 110 条，Lua 表几百 KB，引擎启动时一次加载。

**宿主改动**：

- `QTPreferences`：新加 `emojiCandidates`（默认开，见第 8 节第 5 条），设置窗口加一个勾选框「候选里显示表情（微信里给微信表情代码）」。
- `applySessionPreferences`（`QTInputController.m:236-279`）：没在打字时，按 `_applicationID` 和开关设置 `quiet_emoji_mode`；按系统版本设置 `quiet_emoji_max_version`（启动时算一次）。
- `activateServer:`（`:216-234`）切到别的应用时 `_applicationID` 已经更新，紧接着就调 `applySessionPreferences`，所以「从微信切到备忘录」时模式会跟着变。
- 认微信：`com.tencent.xinWeChat`（App Store 版、官网版、4.x 都是这个，见第 5 节），再加 `com.tencent.xWeChat`（2025-02 的 Weixin.app 测试版用过）。企业微信 `com.tencent.WeWorkMac` 是否也给代码，要实测（第 8 节第 6 条）。
- 跳过学习：选中的候选是表情时，`_skipCommitLearning = YES`（和本地工具同一处，`:337-350`）。判断办法：Lua 给表情候选的 comment 写一个宿主专用的不可见标记（照 #44 的 `\x1EQTP1` 做法，例如 `\x1EQTE1`），宿主在 `displayCandidate:`（`:464`）剥掉标记、记下「这个序号是表情」。
- 繁体：表情候选不走 `displayText:` 的繁体转换（`:356-361`）。

---

## 4. 影响文件

| 文件 | 改什么 |
|---|---|
| `engine/share/lua/quiet_emoji.lua`（新） | 表情过滤器 |
| `engine/share/lua/quiet_emoji_data.lua`、`quiet_wechat_emoji_data.lua`（新，生成） | 数据 |
| `scripts/generate_emoji_resources.py`（新） | 生成脚本 |
| `engine/share/quiet_pinyin.schema.yaml:45-52` | 挂过滤器（暂停学习方案整份继承，不用改） |
| `engine/downloads.lock.json`、`engine/licenses/`（加 Unicode 许可；路线甲再更新 `rime-ice-ATTRIBUTION.txt`） | 来源和许可 |
| `src/QTPreferences.h/.m`、`src/QTPreferencesWindow.m:61-90` | 开关 |
| `src/QTInputController.m:236-279`、`:337-350`、`:356-361`、`:464-490` | 传模式、跳过学习、不转繁体、剥标记 |
| `tests/`：新 `emoji_lua_test.lua`（照 `tests/local_tools_lua_test.lua` 用桩跑）、`tests/controller_modes_test.m` 加用例 | 测试 |
| `engine/quality_cases.json` | 加「weixiao 第一个仍是微笑」这类回归 |

---

## 5. 判断当前应用是微信

- 微信 Mac 版 bundle id：`com.tencent.xinWeChat`（团队 ID 5A4RE8SF68），3.x 和 4.x（4.0.6、4.1.x）都没变。依据：appcatalog（https://appcatalog.cloud/apps/wechat ）、多个 4.x 多开项目（https://github.com/LiJunYi2/WeChat-Split 、https://github.com/yuluod/wechat-mac-multi-instance ）、崩溃日志。
- App Store 版和官网版：所有资料都写 `com.tencent.xinWeChat`，**没查到不同的证据，但也没有直接对比**；本机没装微信，没法实测（第 6 节第 1 条）。
- 例外：2025-02 的「Weixin.app」4.0.2.18 测试版用 `com.tencent.xWeChat`，一起认上没坏处。
- 取 id 的方式就是现在的 `[sender bundleIdentifier]`（`QTInputController.m:226`），不需要新权限。

---

## 6. 风险

| 风险 | 说明 | 对策 |
|---|---|---|
| 微信 4.x 是否还把 `[微笑]` 变成表情 | 资料说电脑端发送后会显示成表情（输入框里还是文字），但都比较老 | **主控在装了微信的机器上实测**；不变的话这个功能在微信里就没意义，改成也给系统 Emoji |
| 表情占第 2 位，挤掉常用的第二个词 | 用分号 / Command 选第 2 个的用户会误选 | 只给 ≥2 字的词；位置给用户选（第 8 节第 2 条） |
| 泛词太多（CLDR 路线） | 「脸」「人」对应几百个 | 生成时去掉对应超过 N 个 emoji 的词、去掉单字 |
| 新 emoji 在老系统显示方块 | 13.0～13.2 只到 14.0 | 按系统版本过滤（2.3） |
| 微信表情名字有变化 | 腾讯会改名或新增 | 表放在单独的数据文件里，随版本更新；以真机面板为准 |
| 繁体输出把 `[发呆]` 转成 `[發呆]` | 微信可能不认 | 表情候选绕过繁体转换 |
| GPL 数据（路线甲） | 派生数据要按 GPL-3.0 标注 | 照现有 rime-ice 词典的做法：原样随包、附许可、派生数据不改标 MIT |
| 选表情进了学习 | 下次表情抢第一 | 过滤器在 `quiet_rank` 之后 + 宿主跳过学习，两道保险 |

---

## 7. 怎么测

**自动测试**

- `tests/emoji_lua_test.lua`（桩环境，不开引擎）：
  - 候选 `[微笑, 威小, …]`、模式 `system` → 第 2 个是 😊，第 1 个不变。
  - 模式 `wechat` → 第 2 个是 `[微笑]`。
  - 模式 `off` → 原样。
  - 锚点在第 4 位以后 → 不插。
  - 单字「笑」→ 不插。
  - `max_version=14.0` 时，15.0 以后的 emoji 不出现。
  - 部分候选（只覆盖前半段输入）不当锚点。
- `tests/controller_modes_test.m`：`_applicationID = com.tencent.xinWeChat` 时 property 是 `wechat`，换成 `com.apple.Notes` 是 `system`，开关关掉是 `off`；选表情后不调用 `recordSelectedText:`。
- `engine/quality.sh`：现有用例第一个候选全部不变。

**真机验收**（主控在本机装测试包）

- [ ] 微信里打 `weixiao`：第 1 个是「微笑」，第 2 个是「[微笑]」；选它发出去，对方看到微笑表情。
- [ ] 备忘录里打 `weixiao`：第 2 个是 😊。
- [ ] 从微信切到备忘录再打 `weixiao`，表情跟着变。
- [ ] 设置里关掉表情，两边都没有表情候选。
- [ ] 选过 😊 以后再打 `weixiao`，第 1 个仍是「微笑」。
- [ ] 打 `xiao`（单字）没有表情。
- [ ] 打开「输出繁体」，微信里 `[发呆]` 上屏还是 `[发呆]`。
- [ ] 主控在装了微信的机器上执行 `PlistBuddy -c "Print :CFBundleIdentifier" /Applications/WeChat.app/Contents/Info.plist` 确认 id；有条件的话对比 App Store 版和官网版。

---

## 8. 要用户拍板的点

1. **表情数据用哪家？** 推荐：**用雾凇（rime-ice）的表情表**。它是简体、口语词全（吃瓜、裂开都有），我们本来就在用雾凇的词库，许可证一样。另一个选择是用 Unicode 官方的表（许可最宽松），但要我们自己补很多网络用语，一开始效果差一些。
2. **表情放第 2 位还是第 3 位？** 推荐：**第 2 位**，和你给的例子一样（打 weixiao，紧跟着「微笑」就是「[微笑]」）。代价是：如果你习惯用分号或 Command 选第二个词，碰到有表情的词会选到表情。如果你介意，就放第 3 位。
3. **单字给不给表情？**（比如打 xiao 出「笑」，后面跟 😄）推荐：**不给**。单字的第二个候选通常也是常用字，被表情挤下去很影响打字。只给两个字以上的词。
4. **微信里，一个词没有对应的微信表情时（比如「苹果」），要不要给系统 Emoji 🍎？** 推荐：**给**。微信里也能正常显示系统 Emoji，有微信代码就给代码，没有就给 Emoji。
5. **默认开还是关？** 推荐：**默认开**，设置里可以关。
6. **企业微信里给不给微信表情代码？** 推荐：**先按普通应用给系统 Emoji**，等实测确认企业微信认 `[微笑]` 以后再改。
7. **一个词最多给几个表情？** 推荐：**1 个**（比如「笑哭」只给 🤣，不同时给 😂），候选框更干净。想多看几个，可以改成最多 2 个。

---

## 9. 开发结果（2026-11-05，引擎与词库）

按用户 11-02 定的做：第 2 位、两字以上、一个词 1 个、雾凇数据、默认开、微信没代码给系统 Emoji、企业微信按普通应用。和评估第 3.2 节不同的一处：

- **只拿第 1 个候选当锚点**（评估写的是前 3 个）。实测 `weixin` 首选「微信」没有表情、第 2 个「卫星」有 🛰️，按前 3 个找会出「微信 🛰️ 卫星」，看起来像微信的表情。改成只看第 1 个以后表情一定紧跟它的词。

实现：`engine/share/lua/quiet_emoji.lua`（挂在 `quiet_rules` 之后，schema 只加了一行）；数据 `quiet_emoji_data.lua` 由 `scripts/generate_emoji_resources.py` 生成（雾凇 `opencc/emoji.txt` 固定提交 da1fbe6 + Unicode emoji-test.txt 17.0，SHA 和镜像见 `engine/emoji.lock.json`）；微信代码表 `scripts/emoji_tables/wechat_emoji.tsv`（109 个，和 xxk8/wechat-emojis 的名字逐个核对一致，其中 102 个词能出候选）。宿主：`QTPreferenceEmojiCandidates`、`quiet_emoji_mode` / `quiet_emoji_max_version` 两个会话属性、comment 标记 `\x1EQTE1\x1F`（不学习、不转繁体、不显示）。

测试：`engine/emoji.sh`（verify.sh 调用）、`tests/emoji_lua_test.py`（test.sh 调用）、`tests/controller_modes_test.m` 新增 #42 一段。`engine/quality.sh` 现在默认按出厂设置（表情开）跑，`QUIET_QUALITY_EMOJI=off` 可关。

---

## 10. 微信表情显示成图案（2026-11-05，候选框界面）

用户 11-05 验收 0.11.0 测试包：微信里第 2 位显示文字「[微笑]」不直观，要求候选里显示成表情图案，上屏仍是 `[微笑]`。微信表情图片是腾讯的版权素材，不能随包，所以用**对应的系统 Emoji 当预览**：

- 数据：`scripts/emoji_tables/wechat_emoji.tsv` 加第 3 列「预览 Emoji」，109 个代码逐个人工挑，理由写在说明列；**92 个有预览，17 个留空**（[衰] [抠鼻] [右哼哼] [嘿哈] [机智] [社会社会] [旺柴] [打脸] [666] [裂开] [抱拳] [勾引] [發] [福] [跳跳] [发抖] [转圈]：系统里没有合适对应）。能出候选的 102 个词里 86 个有预览。生成脚本检查预览是 Unicode Emoji、不超过 Emoji 14.0（macOS 13 能显示），写成完整形式，输出 `quiet_emoji_data.lua` 的 `wechat_preview` 表。
- 引擎：`quiet_emoji.lua` 在微信模式给代码候选的 comment 写 `\x1EQTE1\x1F😊`（标记后面紧跟预览），候选 text 仍是 `[微笑]`；系统 Emoji 和没预览的代码只有标记，和以前一样。
- 宿主：`QTInputController displayCandidate:` 见到预览就用 `QTWeChatEmojiLabel`（`QTCandidatePanel.h`）拼「😊  微信」：😊 是候选正文（同字号），「微信」是注释段 `@"wechat"`（面板按英文释义的字号、颜色画，高亮白 85%）；整段挂 `QTCandidateSpokenAttribute`「微笑，微信表情」，面板的旁白和鼠标提示读它。上屏、不学习、不转繁体照旧走候选 text 和标记。网格里也显示标记（不像英文释义那样在网格里省掉，因为它说明上屏的是什么）。
