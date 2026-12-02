# #34 #35 macOS 27 安装引导与装完预热：技术评估（2026-11-02，安装与发布）

> **11-02 更新（以此为准）**：主控实测不注销也能在「+」里看到新装的 Ztype（刷新键盘设置扩展自己的缓存即可），用户定「第一次装、重装、升级都不允许要求注销」。下文「需要注销 / 记号文件 / 列表里找不到 Ztype 按钮」的方案（结论第 2、3 条，3.1 第 2 条、3.3、第 4 节注销文案、8.1 和 8.4）**作废**。实际实现：装好 → 用户身份登记 → 清各沙盒应用（App Store 版微信/QQ 等）自己的旧输入法缓存，正开着的应用提示退出后重开（**不要密码**，见第 9 节「11-02 用户定：不要密码」；之前的「管理员密码框以 root 登记」已删除）→ 退出系统设置、结束键盘设置扩展、删 4 个确切缓存文件、结束 CursorUIViewService/TextInputSwitcher → 打开键盘设置 → 三步说明 + 每 3 秒轻量检查；系统列不出时只提示「重新打开安装器再试」。

范围：#34 的安装器部分（不能自动启用、要用户手动添加、有时要注销重新登录、旧副本登记），#35 的安装器部分（装完在后台预热一次 Ztype）。#35 里「先建 IMKServer、引擎后台准备」属于输入交互和引擎角色，这里只说它和预热的关系。
本轮只写评估，不改产品代码。行号以 `d40320b`（0.9.3）为准。

## 结论先说

1. **安装器不能再让用户以为「装好就能用」**。macOS 27 上 `TISEnableInputSource` 对第三方输入法返回成功但不生效，安装器能做的只有：装好、登记、把用户带到系统设置里正确的位置，然后自己盯着，用户加好了马上发现。
2. **安装器装完后要分三种情况说话**：已经可用 / 去设置里添加 / 还差一步：注销并重新登录。现在只有前两种，第二种的文案也没有步骤（`installer/main.m:207`）。
3. **「要不要注销」安装器判断不准，要给用户留一条退路**。MSIME 用「输入源注册表里查不到本 bundle」判断，但我们两台机器的实测都是**注册表查得到、父输入源 enabled=0、「+」里仍然找不到**（#34 的诊断和 10-19 评论：缓存 `.kbdx` 里已有 Ztype 两条，对话框照样搜不到）。所以只靠 MSIME 的条件，我们的两次实测都会被判成「去添加」，用户还是会找不到。推荐：能确定的（安装前这次登录根本不认识 Ztype、或登记后查不到）直接说要注销；其余情况给添加步骤，同时给一个按钮「列表里找不到 Ztype」，点了就换成注销引导，并且在这次登录里记住。
4. **定时重查要换成轻量读取**。现在的「重新检查」每次都会完整验签名（565MB 应用，`kSecCSCheckNestedCode`）再最多等 2 秒（`QTInstallerSystem.m:805-834`、`570-588`），每 3 秒跑一次会把窗口卡住。定时重查只读一次输入源快照，查到可用了再走完整检查。
5. **预热可以做，推荐「照常启动一次 Ztype、留着不关」**，就是安装器现在「开始使用」里已有的那段启动（`ensureInstalledApplicationRunning:`，`QTInstallerSystem.m:960-1158`），只是在「还没添加」时也执行一次，不报错、不切换。不推荐 `--self-test`（数据写到临时目录，真正的 Rime 部署还得再来一遍），也不推荐新加 `--warm-up`（要改 `src/main.m`，而且和系统随后拉起的真输入法抢同一个用户数据目录）。预热只解决「装完第一次」，重启后每次第一次切换慢要靠 #35 的第 1 条（先接管按键、引擎后台准备）。
6. **198 份测试副本只是开发机的问题**，注销它们后「+」列表照样没有 Ztype（#34 10-19 评论），不是根因。安装器只需要改两点：退役旧副本不要在主线程一个个同步跑 `lsregister`，要有总时限；诊断里只记数量和前几条路径。

要用户拍板的点见最后一节。

## 1. 现状和原因

### 1.1 macOS 27 的系统行为（主控两台 27.0.1 实测 + MSIME #2492 #2500 #3765）

| 事实 | 对安装器意味着什么 |
|---|---|
| `TISEnableInputSource` / `TISDisableInputSource` 对第三方输入法返回 noErr 但不生效；对苹果「美式英文」正常 | 安装器的「启用」请求在 27 上永远是空操作。不能凭 noErr 说已启用 |
| 第三方启用记录在 `com.apple.inputsources` → `AppleEnabledThirdPartyInputSources`，外部进程写不进（cfprefsd 拒绝） | 不能靠写偏好绕过；只能读 |
| Ztype 拼音模式因 `Resources/Info.plist:36` `tsInputModeDefaultStateKey=true`，没添加时 TIS 也报 IsEnabled=1；父输入源报 0 | 判断「已添加」不能看拼音模式，要看父输入源（现有判断恰好要求父和模式都启用，见 1.2） |
| 本次登录开始时系统不认识的输入法，「+」对话框要注销重新登录后才列出；清 `com.apple.IntlDataCache.le*`、重启 TextInputSwitcher、lsregister 都没用 | 有一部分用户必须注销，安装器自己解决不了 |
| M3 之前装过老版本（bundle ID 不算新），一样要注销才找得到 | 「要注销」的条件比「全新 bundle ID」更宽，安装器判断不全（见 1.4） |
| MSIME 记录：刚登记后有一段分钟级空窗，`TISCreateInputSourceList` 暂时查不到源 | 「查不到」不一定代表要注销，也可能只是还没出来 |

### 1.2 安装器现在怎么做（文件:行号）

注册与启用：`registerAndEnableApplication:`（`installer/QTInstallerSystem.m:693-803`）

| 步骤 | 代码 | 在 macOS 27 上的结果 |
|---|---|---|
| 结束旧进程、退役旧副本登记 | `715-722`，`QTRetireStaleCopies`（`456-478`）+ `QTUnregisterFromLaunchServices`（`428-435`，同步 `NSTask` 跑 `lsregister -u` 并 `waitUntilExit`） | 正常；但运行在 `dispatch_sync` 到主线程的块里（`main.m:341-346`），副本多时窗口卡住，见 1.5 |
| `LSRegisterURL` + `TISRegisterInputSource` | `724-731` | 正常返回 noErr |
| 等注册表出现本 bundle 的两行 | `733-742`，最多 2 秒 | 我们两台机器都查得到 |
| 启用父输入源 | `745-757`，`TISEnableInputSource` | noErr，不生效（#34 诊断 `enableParent=0`） |
| 等父输入源启用 2 秒 | `760-767` | 等满 2 秒，仍是 0 |
| 启用拼音模式 | `768-792` | 因为拼音已报 enabled=1，`QTCanRequestEnable` 为假，不发请求（诊断 `enableMode=notRequested`） |
| 记录状态 | `796` → `recordRegistrationSnapshot`（`543-549`） | 判断规则 `QTRegistrationSnapshotIsReady`（`233-243`）要求父和模式都启用 → Pending。**这一步是对的**，没有被拼音的假 enabled=1 骗到 |

Pending 时用户看到什么：
- 安装器完成后 `main.m:371` → `presentActivationState:`（`main.m:196-209`），Pending 一律显示「请在键盘设置里添加 Ztype，再点“重新检查”。」（`main.m:207`）+ 三个按钮（复制诊断、打开键盘设置、重新检查）。**没有添加步骤，也没有注销这条路**。
- 更细的原因 `QTRegistrationPendingReason`（`QTInstallerSystem.m:265-278`）只写进 `registrationSummary`，界面上不显示，只进「复制安装诊断」。其中「列不全 → 注销重新登录」（`270-271`）在我们的实测里根本走不到，因为两行都在。
- Pending 时不会启动 Ztype：`main.m:375-376` 只在 Ready 时自动「开始使用」；`selectInstalledInputMethod:` 也要求 Ready（`QTInstallerSystem.m:1177-1178`）。

重新检查：
- 「重新检查」按钮 `check:`（`main.m:380-393`）和窗口回到前台时自动检查（`main.m:394-397`）都调 `refreshInstalledInputMethod:`（`QTInstallerSystem.m:805-834`）。它先 `installedApplicationStillValid:`（`570-588`）→ `QTValidateSignedPayload`（`36-77`，`kSecCSStrictValidate | kSecCSCheckNestedCode | kSecCSCheckAllArchitectures`，整包 565MB 验一遍），再循环最多 2 秒等 Ready。全程在主线程同步执行。
- 没有定时重查。用户在系统设置里加好以后，安装器窗口通常在旁边而不是前台，`applicationDidBecomeActive` 不触发，要用户自己回来点。

打开设置：`openKeyboardSettings`（`QTInstallerSystem.m:1240-1245`），打开 `x-apple.systempreferences:com.apple.Keyboard-Settings.extension`，落在「键盘」页，不会直接打开「输入法」的编辑对话框（系统没有公开的方法）。

### 1.3 为什么安装器读不到 `AppleEnabledThirdPartyInputSources` 也问题不大

现在的 Ready 判断只看 TIS。27 上父输入源的 IsEnabled 和用户是否添加一致（主控实测：没添加 0，添加后 1；本机 Studio 只读探针现在两项都是 1），所以判断本身不需要改。读偏好的价值是诊断：用户报「加了还说没加」时能看出是 TIS 没刷新还是确实没记上。MSIME #2500 的做法是两份列表（`com.apple.HIToolbox` 的 `AppleEnabledInputSources` 和 `com.apple.inputsources` 的 `AppleEnabledThirdPartyInputSources`）有一份含本 bundle 就算启用；我们只放进诊断，不参与 Ready 判断，避免老系统上键名不同导致误判。

### 1.4 「要不要注销」能判断到什么程度

| 信号 | 说明 | 可靠程度 |
|---|---|---|
| 安装前本次登录的 TIS 列表里没有 Ztype 的任何一行（`pauseExistingInputMethod:` 枚举时，`QTInstallerSystem.m:646-654`，现在只记了 enabled 值，没记行数） | 这次登录开始时系统多半不认识这个 bundle → 按主控实测，「+」要下次登录才列出 | 高。误报情形：本次登录里删过 Ztype 又重装（删了以后 TIS 不再列出），这时其实可能不用注销；代价是用户多注销一次 |
| 登记后 2 秒仍查不到两行（`733-742` 结束时 `parents`/`modes` 为空） | MSIME 的判断条件 | 中。可能只是登记后的空窗；但空窗一般在新 bundle 上出现，和上一条基本重合 |
| 本次登录里已经判过一次「要注销」（下面方案里的记号） | 用户没注销又打开了安装器，这时 TIS 可能已经列出，不能改口叫他去添加（MSIME 笔记「已知上限」第 1 条） | 高 |
| 注册表有两行、父 enabled=0 | 两台实测机器都是这样，但仍要注销才找得到 | **安装器分不出**「能直接添加」和「得先注销」 |

最后一行是关键：我们的两次实测都落在「分不出」这一格。所以文案必须在「去添加」状态里也把注销这条路摆出来，而不是只在能判断时才说。

另一个待验证的猜想（#34 10-19 评论）：「+」对话框可能把报 enabled=1 的拼音模式当成「已添加」而不列出；这也能解释 M3（老 bundle ID）为什么也要注销。验证要在真机上把 `tsInputModeDefaultStateKey` 改成 false 重签后试，涉及 `Resources/Info.plist`，不在安装器范围，列为主控的实验项（第 6 节）。

### 1.5 旧副本登记（198 份 Codex 测试副本）

- `QTRetireStaleCopies`（`456-478`）只处理三类：App Backups 里的备份（`QTOldBackups`，`438-454`）、`~/Library/Input Methods` 下的 QuietType.app/Ztype.app、`LSCopyApplicationURLsForBundleIdentifier` 返回的路径（`718`）。注释写明只注销、不删文件（`462-463`），这一点要保留。
- `Documents/Codex/...` 下的副本只要还登记在 LaunchServices，理论上就会出现在 `LSCopyApplicationURLsForBundleIdentifier` 的结果里；当时是否全部返回、是否包括已经删掉文件的条目，现在验不了（主控已注销，Studio 上只读探针现在只返回 1 份：`~/Library/Input Methods/Ztype.app`）。
- 真正的问题是**规模**：每份副本同步起一个 `lsregister -u` 进程并等它结束（`428-435`），全在主线程、在安装事务中间（`main.m:341-346` 的 `dispatch_sync`）。198 份时窗口会卡住很久，进度条不动。诊断里 `retiredCopies` 把全部路径写进 JSON，也会很长。
- 主控实测：注销 198 份后「+」列表照样没有 Ztype，注销重新登录才有。所以这件事和 #34 的主症状无关，普通用户也不会有几十份副本。

### 1.6 #35 预热：Ztype 单独启动时会做什么

`src/main.m`：
- 带参数时：只认 `--self-test <绝对路径>`（`90-97`），用这个**临时目录**当用户数据目录跑引擎自检后退出；其他参数直接退出码 2（`99-102`）。LaunchServices 传的 `-psn_` 放行。
- 不带参数（安装器 `NSWorkspace` 启动就是这样，`QTInstallerSystem.m:1003-1009` 明确不带参数）：`Resources/Info.plist:15` `LSUIElement=true`、`NSApplicationActivationPolicyAccessory`（`main.m:105`），没有 Dock 图标和窗口；先同步跑 `QTRimeEngine startWithSharedDirectory:`（`src/QTRimeEngine.m:85-156`：`start_maintenance` + `join_maintenance_thread` 编译方案词库到 `~/Library/Application Support/QuietType/rime/build`，加载约 400MB 整句模型，建一个预热会话），然后建 `IMKServer`（`main.m:115-116`），进入事件循环常驻，等系统来连。
- 首次启动慢的几段（#29 评估的统一日志）：Gatekeeper/XProtect 扫描约 3.4 秒（未公证包；首次启动这个可执行文件才有）；Rime 部署约 5 秒（写进用户数据目录，下次不再重做）；冷磁盘读整句模型（磁盘缓存，重启后丢失）。

所以「照常启动一次」恰好把这三段都做完，而且结果都留下来：Gatekeeper 的放行记录、`rime/build` 里的部署结果、内存里的磁盘缓存（注销不清，重启才清）。

## 2. 可选方案

### 2.1 Pending 时怎么判断、怎么引导

| 方案 | 做法 | 优点 | 缺点 |
|---|---|---|---|
| A. 照搬 MSIME | 只在「注册表查不到本 bundle」时说要注销，其余说去添加 | 简单，和 MSIME 一致 | 我们两台实测机器都会被判成「去添加」，用户还是找不到 |
| B. 一律要注销 | 27 上没到 Ready 就叫用户注销重新登录再添加 | 不会漏 | 有些用户其实能直接加；注销要关掉所有程序，代价大 |
| **C. 能判断的说注销 + 其余给步骤并留退路（推荐）** | 1.4 表里前三个信号任一成立 → 「还差一步：注销并重新登录」；否则 → 「去添加」+ 三步说明 + 按钮「列表里找不到 Ztype」，点了换成注销引导；判过注销就在本次登录内记住 | 能判断的不让用户白找；分不出的也只多一次点击就到正确答案 | 比 A 多一个状态和一个记号文件 |

### 2.2 用户加好后怎么发现

| 方案 | 做法 | 问题 |
|---|---|---|
| 维持现状 | 用户点「重新检查」或窗口回到前台 | 系统设置在前台时发现不了 |
| 每 3 秒调现有 `refreshInstalledInputMethod:` | — | 每次整包验签 + 最多等 2 秒，主线程会卡（1.2） |
| **每 3 秒轻量读取（推荐）** | 只读一次 TIS 快照（`QTReadRegistrationSnapshot`）和设备号/inode（`QTApplicationHasIdentity`），不验签名、不等待；读到 Ready 再调完整的 `refreshInstalledInputMethod:`，然后照 #21 自动「开始使用」 | 读 TIS 快照本身很快；只在「去添加」状态、窗口开着时跑，Ready 或换状态就停 |

「注销」状态不用定时重查：本次登录里不会自己变好。

### 2.3 #35 预热

| 方案 | 做法 | Gatekeeper 校验 | Rime 部署（真实用户目录） | 磁盘缓存 | 进程留不留 | 要改输入法本体吗 |
|---|---|---|---|---|---|---|
| **W1 照常启动并留着（推荐）** | 装好提交后，若不是 Ready，用现有 `ensureInstalledApplicationRunning:` 启动一次，不切换、不弹错 | 做完（同一条 LaunchServices 路径） | 做完 | 做完 | 留着当 IMK server 待命，注销时随会话结束 | 不用 |
| W1' 启动后再结束 | 同上，确认启动完成后 `terminate` | 做完 | 做完 | 做完 | 不留 | 不用；但用户第一次切换还要再等引擎启动 2～4 秒（#35 实测 `--self-test` 2.2～3.9 秒） |
| W2 `--self-test <临时目录>` | `NSTask` 直接执行，跑完自检退出 | 不确定：不经 LaunchServices，直接 exec 时是否走同样的首次评估要真机看 | **没做**，写进临时目录；真用户目录第一次还要部署 | 做完 | 不留 | 不用 |
| W3 新增 `--warm-up` | 用真实用户目录启动引擎、不建 IMKServer、做完退出 | 取决于启动方式 | 做完 | 做完 | 不留 | 要改 `src/main.m`（引擎/输入交互角色） |

W3 的额外风险：预热期间用户正好加好并切到 Ztype，系统会拉起真正的 IMK 进程，两个进程同时打开 `~/Library/Application Support/QuietType/rime` 下的用户词库（LevelDB 有文件锁），后打开的那个可能打不开词库；如果预热进程是经 LaunchServices 带参数启动的，系统还可能认为 Ztype「已经在运行」而不再拉起 IMK 进程，切过去打不出中文，直到预热退出。W1 没有这个问题：预热进程本身就是那个 IMK 进程。

## 3. 推荐方案

### 3.1 状态和流程

装完（`main.m:355-377` 的完成块）之后：

1. **Ready**（父和拼音都启用，老系统或以前加过的用户）：维持现状，自动「开始使用」（`main.m:375-376`），启动本身就完成了预热。
2. **需要注销**（下面任一成立）：
   - 安装前枚举到的 Ztype 行数为 0（`pauseExistingInputMethod:` 里补记 `parentCount`/`modeCount`，`QTPauseSnapshot` 已经算了这两个数，`QTInstallerSystem.m:146-156`）；
   - 登记后 2 秒仍查不到两行；
   - 本次登录的记号文件已存在（见 3.3）。
   → 显示「还差一步：注销并重新登录」，不显示「重新检查」，不定时重查。
3. **去添加**（其余 Pending）：显示三步说明 + 「打开键盘设置」+ 「列表里找不到 Ztype」；每 3 秒轻量重查；装完时自动打开一次键盘设置（#34 改法第 1 条）。点「列表里找不到 Ztype」→ 写记号 → 切到「需要注销」。
4. 2、3 两种状态在装完时都做一次 **W1 预热**（后台启动，不等待结果，不弹错）。预热失败只记进诊断 `warmUp` 字段。

再次打开安装器（已安装同版本，`main.m:174-181`）：`refreshInstalledInputMethod:` 后同样按 1～3 分流；第 2 条的「安装前行数」这时没有，只看记号和当前是否查得到。

### 3.2 安装器还要顺带改的

- `registerAndEnableApplication:` 里的 `TISEnableInputSource` 保留（老系统上有用），但诊断里要能看出「请求发了、系统回 noErr、没生效」（现有 `requestStatuses` 已经有，只是界面不能再据此说已启用）。
- `QTRegistrationPendingReason`（`265-278`）改成和三种状态一致的说法，只进诊断。
- 诊断加 `thirdPartyEnabledList`：只读 `CFPreferencesCopyAppValue(@"AppleEnabledThirdPartyInputSources", @"com.apple.inputsources")` 里 Bundle ID 等于本 bundle 的条目（同时读 `com.apple.HIToolbox` 的 `AppleEnabledInputSources`），不参与 Ready 判断，绝不写。
- 退役旧副本：`lsregister -u` 移到后台队列并发跑，总时限（例如 10 秒，超时不等、不判失败，记 `retireTimedOut`）；诊断只记 `retiredCount` 和前 10 条路径。只注销、不删文件的原则不变。不在安装器里解析 `lsregister -dump`（输出巨大、格式不稳定）；开发机上的清理由主控用脚本做。

### 3.3 「本次登录」记号

- 文件：`~/Library/Application Support/QuietType/installer-login-required.plist`（安装器自己的数据目录，不碰任何 `com.apple.*`）。
- 内容：本次登录的标识 = 开机时间（`sysctl kern.boottime`）+ 审计会话号（`getaudit_addr` 的 `ai_asid`），外加 Ztype 版本。注销重新登录后审计会话号会变，标识对不上就当没有并删掉。
- 只用来决定「继续说要注销」，不影响安装和回滚。

## 4. 用户看到的安装器文案（大白话）

窗口宽 320pt，标题行是「Ztype 0.9.4」加后缀，下面一行灰字状态。截图测试会检查文字是否被截断（`tests/installer_snapshot.m`）。

**去添加**（标题后缀：还差一步）
> 系统不允许输入法自己打开，请你手动加一下：
> 1. 在打开的「键盘」设置里，找到「文字输入」下的「输入法」，点「编辑…」
> 2. 点左下角「+」，选「简体中文」，再选「Ztype」，点「添加」
> 3. 加好后这里会自动变成「开始使用」
>
> 按钮：「打开键盘设置」（主按钮）、「列表里找不到 Ztype」、左边「复制安装诊断」

**还差一步：注销并重新登录**（标题：Ztype 0.9.4 还差一步）
> Ztype 已经装好了。这是第一次安装，Mac 要重新登录一次才会在输入法列表里显示它。
> 1. 先保存好手上的文件
> 2. 点屏幕左上角苹果菜单，选「退出登录…」，再登录回来
> 3. 打开 系统设置 › 键盘 › 输入法「编辑…」，点「+」，选「简体中文」里的「Ztype」，点「添加」
>
> 按钮：「知道了」（关闭安装器）、左边「复制安装诊断」

**加好以后自动发现**：直接走现有「开始使用」→ 成功显示「Ztype 0.9.4 已装好」+「完成」，不另加文案。

**系统隐私提示**：用户第一次切到第三方输入法时 macOS 可能弹出标准提示（MSIME #2492 提到），文案里先不写，等主控在新账户上看到实际样子再定。

不提供「帮我注销」按钮：给 `loginwindow` 发注销请求可能触发「自动化」权限弹窗，而且用户还没保存的文件有风险，让用户自己从苹果菜单退出登录更稳。

## 5. 影响哪些文件

| 文件 | 改什么 |
|---|---|
| `installer/QTInstallerSystem.h` | 状态枚举加「需要注销」（例如 `QTInstallerActivationStateLoginRequired`）；会话加「轻量重查」「后台预热」「标记找不到」三个方法 |
| `installer/QTInstallerSystem.m` | 安装前记行数；注册后按 3.1 分流；轻量重查；预热（复用 `ensureInstalledApplicationRunning:`，不选输入源、不报错）；记号文件读写；诊断加启用列表和预热结果；退役旧副本改后台并发 + 时限 + 只记数量 |
| `installer/main.m` | 三种状态的界面和文案；3 秒定时器（只在「去添加」时）；装完自动打开键盘设置；「列表里找不到 Ztype」按钮；预览状态加 `login-required`、`add-steps` |
| `installer/tests/activation_state_test.m` | 新场景（第 7 节） |
| `tests/installer_snapshot.m` | 加两个预览状态的截图和截断检查 |
| `tests/installer_test.m` | 退役旧副本：大量副本、时限、计数 |
| `docs/安装器截图/` | 新截图 |
| `同事测试说明.txt`、DMG 里的安装说明 | 写明 macOS 27 要手动添加、找不到就注销重新登录 |

不改：`src/`、`Resources/Info.plist`（`tsInputModeDefaultStateKey` 的实验结果出来再议）、`scripts/release-dmg.sh`。

## 6. 风险

| 风险 | 说明 | 应对 |
|---|---|---|
| 「要注销」误报 | 本次登录里删过又重装的人会被叫去注销 | 少见；代价是多注销一次，不会装坏 |
| 「要注销」漏报 | 分不出的情况（我们两次实测都是）先显示「去添加」 | 「列表里找不到 Ztype」按钮一步切到注销引导；文案第 3 步也提示加好会自动变化 |
| 定时重查卡界面 | 若误用完整检查 | 只用轻量读取；测试里断言定时路径不调签名校验 |
| 预热进程常驻 | 用户迟迟不添加，Ztype 进程在后台占内存（整句模型 mmap，几百 MB） | 注销时随会话结束；「需要注销」状态里本来就会注销。若用户觉得不行，改 W1'（启动完就结束） |
| 预热和随后的「开始使用」撞车 | 预热还没启动完，用户已加好，轻量重查发现 Ready 去「开始使用」 | `ensureInstalledApplicationRunning:` 本身会复用正在运行的同一实例（`978-998`）；预热和开始使用串行在主线程，`busy` 标志互斥 |
| 未添加的输入法常驻对系统有没有副作用 | 例如影响「+」列表、TextInputSwitcher | 没有证据；必须主控真机验（第 7 节「只能真机验」） |
| 预热不经 Gatekeeper 首次评估 | 若 macOS 27 对 LaunchServices 启动的首次评估路径不同 | 和系统切换输入法时走的是同一条 LaunchServices 路径，按理相同；真机看统一日志确认 |
| 记号文件 | 会话号复用（重启后 asid 可能重复）会误认 | 同时比对开机时间 |
| 退役旧副本改后台后，事务里的顺序 | 注销登记和 `LSRegisterURL` 抢顺序 | 等后台注销完成或超时后再 `LSRegisterURL`；超时的那部分不再等，只记诊断 |

## 7. 怎么测

### 7.1 `tests/run_installer.sh` 能覆盖的（假系统，不碰真实系统）

`installer/tests/activation_state_test.m` 用宏把 TIS、LaunchServices、`NSWorkspace`、`NSRunningApplication`、进程表、`NSTask`、时钟都换成假的后 `#include "../QTInstallerSystem.m"`（`activation_state_test.m:363-385`），新逻辑都能在这里测：

1. 父输入源启用请求 noErr 但不生效、拼音 enabled=1（#34 原样）→ 不是 Ready，是「去添加」，界面不说已启用。
2. 安装前枚举 0 行 → 「需要注销」。
3. 登记后 2 秒查不到 → 「需要注销」。
4. 有两行、父 enabled=0、安装前有行 → 「去添加」。
5. 记号文件存在且会话标识相同 → 「需要注销」；标识不同 → 删记号，按实际状态。
6. 轻量重查：父从 0 变 1 → 触发完整检查和开始使用；断言定时路径不调签名校验、不循环等待。
7. 预热：Pending 时发出一次启动请求、不选输入源；启动失败不返回错误、只写诊断；Ready 时不额外预热（交给开始使用）。
8. 诊断里有 `thirdPartyEnabledList`（假偏好读取）、`warmUp`、`retiredCount`。

`tests/installer_test.m`：`QTRetireStaleCopies` 给 200 份假副本，回调计数、只注销不删文件、时限到了不再等。

`tests/installer_snapshot.m`：新增 `login-required`、`add-steps` 预览状态，检查不重叠、不截断，导出截图到 `docs/安装器截图/`。

### 7.2 只能主控在真机验的

建议在 macOS 27 机器上**新建一个测试用户账户**：新账户从没见过 `org.quiettype.inputmethod.QuietType`，等于全新机器，可以反复验「第一次安装」，不用折腾自己的账户。

1. 新账户装测试包：是否显示「需要注销」；注销重新登录后照文案三步能加上；加好后（若安装器还开着）是否自动变「开始使用」。
2. 已加过 Ztype 的账户更新：直接 Ready，自动开始使用。
3. 安装前有行、但「+」里找不到（复现 M3）：显示「去添加」，点「列表里找不到 Ztype」后变注销引导，再开安装器仍是注销引导，注销后恢复正常。
4. 预热：装完 `/usr/bin/log show` 看 syspolicyd 的 `GK performScan` 和 launchservicesd `CHECKIN` 发生在装完时，而不是第一次切换时；`~/Library/Application Support/QuietType/rime/build` 在切换前已生成；第一次切到 Ztype 能马上打中文（对比 #35 的约 10 秒）。
5. 未添加时常驻的 Ztype 进程不影响「+」列表和菜单栏切换。
6. W2 的对照（可选）：`--self-test` 直接执行时 syspolicyd 是否也做首次扫描，决定以后要不要用它。
7. 猜想实验（可选，涉及 `Resources/Info.plist`，不在本任务）：拼音模式 `tsInputModeDefaultStateKey=false` 重签后，「+」里是否不用注销就能找到。
8. 用户亲手看：两种引导文案读起来是否明白。

## 8. 要用户拍板的点

1. **分不出时先叫用户去加，还是一律叫注销？** 推荐「先去加，找不到点一下就换成注销引导」（方案 C）。一律注销最省事但会让一部分人白注销。
2. **预热进程留着还是启动完就关？** 推荐留着（第一次切换马上能用）；在意后台占内存就改成启动完关掉（第一次切换还要等 2～4 秒）。
3. **装完是否自动打开「键盘」设置？** 推荐「去添加」时自动打开，「需要注销」时不打开（打开了也找不到）。
4. 「需要注销」时不提供「帮我注销」按钮，只告诉用户从苹果菜单退出登录。是否同意。

## 9. 11-02 用户定：不要密码（#34 #9）

**用户原话（11-02）**：安装时**不要密码**。去掉 root 登记；改为安装器清掉各沙盒应用（微信、QQ 等）自己的旧输入法缓存；正开着的应用提示「退出并重新打开」。

### 9.1 主控实测（Studio，macOS 27.0.1，自建沙盒测试程序）

- 沙盒应用（App Store 版微信 `com.tencent.xinWeChat`、QQ `com.tencent.qq` 等）各有一份自己的输入法缓存：`$(getconf DARWIN_USER_CACHE_DIR)/<应用 bundle id>/com.apple.IntlDataCache.le` 和 `.le.kbdx`，应用第一次用输入法时生成；之后才装的输入法它看不到。#9「选 Ztype 马上跳回」就是这个原因。
- 删掉这两份文件（普通用户权限即可），应用**重新打开后**就能看到新输入法；应用开着时删，它不会自己刷新，要重开。
- 系统级缓存 `/System/Library/Caches/com.apple.IntlDataCache.le*` 里没有 Ztype 也不影响沙盒应用查到 Ztype。所以 root 登记不是必需的，之前「输一次管理员密码」的做法（osascript 版、以及未合并的 Authorization Services 版）全部作废。
- `.kbdx` 里输入法以明文 UTF-8 路径记录（例如 `/System/Library/Input Methods/SCIM.app`），已认识 Ztype 的缓存里会有 `~/Library/Input Methods/Ztype.app`。

### 9.2 做法

1. **去掉 root 登记**：删除 `--register-system`、osascript 提权、`needsSystemRegistration` / `registerSystemWide:` / `runPrivilegedRegistration:`、系统级缓存检查、「重试登记」按钮和「登记到系统（微信、QQ）…」菜单项、「请输入登录密码」文案和 `systemRegistration` 诊断字段。全程不再出现任何密码框。
2. **清沙盒应用的旧缓存**（`QTInstallerSession clearSandboxedAppCaches`，`installer/QTInstallerSystem.m`）：安装、升级、重装、重新打开安装器（`continueAfterRegistrationReopened:` 每次都调）时：
   - 用 `confstr(_CS_DARWIN_USER_CACHE_DIR)` 取缓存目录，只看**一级子目录**，不递归；顶层那对和 `com.apple.Keyboard-Settings.extension` 那对仍由「+」列表刷新处理，这里跳过。
   - 子目录先 `lstat`，是符号链接的不碰（记「不合规」）；再用 `O_DIRECTORY | O_NOFOLLOW` 打开，并核对打开的就是 lstat 看到的那个目录。
   - 只看确切文件名 `com.apple.IntlDataCache.le`、`com.apple.IntlDataCache.le.kbdx`（`fstatat(..., AT_SYMLINK_NOFOLLOW)`），必须是当前用户所有的普通文件；有一份不合规，整个子目录都不碰。
   - `.kbdx` 里已经有已安装 Ztype 的路径（UTF-8，兼容 UTF-16LE）→ 已认识，跳过。
   - 子目录名就是应用 bundle id。该应用**正在运行**（`NSRunningApplication runningApplicationsWithBundleIdentifier`）就不删，记下应用名（`localizedName`）；否则用同一个目录句柄 `unlinkat` 删这两份。
   - 运行中的应用：监听 `NSWorkspaceDidTerminateApplicationNotification`，这个应用的最后一个实例退出后，重新做一遍全部检查再删，并更新界面上的提示；安装器关掉后不再管，下次打开安装器会再扫一次。
3. **界面**：「已装好」「开始使用」「还差一步（三步说明）」几个界面上，有要重开的应用时多一行：「微信、QQ 正在运行：退出后重新打开即可使用 Ztype。」最多列 3 个，超过写「微信、QQ、备忘录等 5 个应用正在运行：……」。没有就不显示。
4. **诊断**（复制安装诊断里的 `sandboxCaches`）：清了几个（`clearedCount` + 前 10 个 bundle id）、跳过几个（已认识 `skippedKnown`、运行中 `skippedRunning`、不合规 `skippedInvalid`，各有数量和前 10 个 bundle id）、退出后补删的 `clearedAfterQuit`。只记 bundle id 和数量，不记文件内容和路径。

### 9.3 测试

- `installer/tests/activation_state_test.m`（假系统）：确切文件名之外的文件（`.sbdx`、其它文件）、嵌套子目录、顶层和键盘设置扩展那对都不碰；符号链接文件、符号链接子目录、他人所有的文件（替身 `fstatat` 报告别的 uid）不碰；`.kbdx` 已有 Ztype 路径（UTF-8 / UTF-16）的跳过；微信、QQ 运行中不删、按 `localizedName` 列出；微信退出通知后只删它那两份，QQ 还有一个实例在跑时不删，最后一个退出后才删并停止监听；无关应用退出不影响；再扫一次只删新出现的旧缓存；诊断里有 bundle id、没有文件内容和缓存路径；全程 osascript、`AuthorizationCreate` / `AuthorizationCopyRights` / `AuthorizationExecuteWithPrivileges`、`NSAppleScript` 都没被调用（替身计数为 0）。
- `tests/installer_test.m`：提示文案（1 个、2 个、3 个、超过 3 个）；安装器源码里不再有 osascript、Authorization、`register-system`、「密码」「注销」「重试登记」。
- `tests/installer_snapshot.m`：删掉「登记到系统-等密码」「未登记到系统」状态；新增「07b-成功-有应用要重开」「10b-待添加-有应用要重开」；检查不重叠、不截断，标题、正文、所有按钮和菜单全文没有「密码」「注销」「登记」「管理员」。截图在 `docs/安装器截图/`。

### 9.4 只能主控在真机验的

1. 开着 App Store 版微信、QQ 装测试包：全程没有密码框；装完界面提示「微信、QQ 正在运行：退出后重新打开即可使用 Ztype。」
2. 安装器开着时退出微信：`$(getconf DARWIN_USER_CACHE_DIR)/com.tencent.xinWeChat/` 下两份 `com.apple.IntlDataCache.le*` 被删、提示里微信消失；重开微信能选 Ztype、能打字，不再跳回。
3. 安装前先退出微信再装：装完缓存直接被删，提示里没有微信；打开微信可用。
4. 关掉安装器后再退出 QQ：缓存不删；重新打开安装器后被删（提示里不再有 QQ），重开 QQ 可用。
5. 复制安装诊断：`sandboxCaches` 里只有 bundle id 和数量。
6. 已经认识 Ztype 的应用（如重装前已能用的备忘录）缓存不被删。
