# 常驻 active 键盘 tap 的必要性尽调（F-5 反方视角）

**日期**：2026-09-21　**性质**：只调研/评估，未改 `Toolbox/**` 任何源码
**立场**：反方尽调——默认假设「不需要常驻 active 键盘 tap」，由证据推翻或维持
**证据分级**：【代码证据 file:line】/【运行证据】= 本机实测日志/进程 /【出处】= 文档或开源仓库 /【推测】

---

## 0. 结论摘要（先给判断）

| 判断 | 结论 |
|---|---|
| 空闲常态下常驻 active(defaultTap) 键盘 tap 是否「必要」？ | **当前实现下必然发生，但「必须常驻」不成立** |
| 让整条统一 tap 升格为 active 的**唯一**常驻原因 | `ClipboardHotkeyManager.needsDefaultTap = true`【代码证据 `Toolbox/Clipboard/ClipboardHotkeyManager.swift:201`】 |
| 「⌥V 被抢派发」的真实成因 | **不是**输入法「抢派发」，而是 **⌥+字母 组合由 Text Services Manager / 输入法在 Carbon 热键匹配之前消费掉** → `kEventHotKeyPressed` 永不触发，字符漏进输入框 |
| 该条件能否被检测 | **能，而且是确定性可检测**：当前输入源是否为「非 ASCII-capable」（即 CJK 输入法）+ `NSWorkspace.didActivateApplicationNotification` |
| 兜底目标 (b)「字符漏进输入框需消费」是否真问题 | **是真问题**（因为按键根本没进 Carbon，是 IME 直接产出字符）。**listen-only 无法解决 (b)** |
| 能否彻底去掉键盘 tap？ | **不能**。去掉后 CJK 输入法激活态下 ⌥V 完全不呼出（比现状更差） |
| 能否用 `kEventRawKeyDown` 等 Carbon 路径替代 tap？ | **不能**，且 Apple 明文警告它会破坏输入法 |
| 建议 | **不立即保留现状、也不立即移除**：先做「证据化 + 条件化」改造；**根本解是把热键改成含 ⌘ 或 ⌃ 的组合**，那之后常驻 active tap 才真的可以彻底移除 |

**一句话**：F-5 兜底本身是**对的**，但 F-5 决策文档里的**根因描述是错的**（把 IME 的正常机制写成了「对方 App 装监听抢派发」），而这个错误根因直接导致了「必须常驻 active」这个过强的结论。真实条件是**输入法状态**，是可以在运行时可检测、可条件化安装的。

---

## 1. Q1：空闲常态下到底有哪些 handler 常驻

### 1.1 机制：谁决定 tap 是 active 还是 listen-only

```swift
// Toolbox/Core/EventTapManager.swift:118-121
private var allListenOnly: Bool {
  return !handlers.contains { $0.needsDefaultTap }
}
```
- `:128-144`：`allListenOnly == true` → `options: .listenOnly`；否则 → `.defaultTap`。
  **只要有一个 handler 声明 `needsDefaultTap == true`，整条 tap 就是 active。**
- `:114-116` `combinedMask()` 是所有 handler 掩码的**并集**（所以「keyDown 已在掩码内」这句成立）。
- `:129`/`:138` 均为 `.cgSessionEventTap` + `.headInsertEventTap`。
- `:154` `CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)` → **回调跑在主 RunLoop**。
  这是「WindowServer 要等本进程主线程」的代码依据（也是 `tapDisabledByTimeout` 风险的来源）。

### 1.2 handler 常驻必要性表

| handler | 掩码（位） | `needsDefaultTap` | 空闲态是否常驻 | 真需要 active？ | 真需要常驻？ | file:line 证据 |
|---|---|---|---|---|---|---|
| `CopyKeyWatcher`（⌘C/⌘X 快路径） | `keyDown` | **false** | ✅ 是（剪切板功能开启即常驻） | ❌ 不需要（`handleEvent` 永远 `.passthrough`） | ⭕ 需要一个**只看一眼**的通道；listen-only 即可 | `Toolbox/Clipboard/ClipboardMonitor.swift:317-338`（`:320` needsDefaultTap=false）；注册 `Toolbox/Clipboard/ClipboardCoordinator.swift:28`、`:73`；停止时 `:91` |
| `MCOpenKeyWatcher`（F3/⌃↑/Esc/左键） | `keyDown` + **`leftMouseDown`** | **false** | ✅ 是（启动期一次性注册） | ❌ 不需要 | ⚠️ **keyDown 需要常驻；leftMouseDown 常驻是设计瑕疵**（见 §1.4） | `Toolbox/Core/MissionControlDetector.swift:583-628`（`:588` false）；注册 `Toolbox/App/AppDelegate.swift:442-444` |
| `KeyboardInterceptor`（MC 里 ⌘Q/⌘W） | `keyDown` + `keyUp` | **未覆写 → 默认 false** | ❌ 仅 MC 激活期 | ✅ **需要**（`handleEvent` 返回 `.consume`） | ❌ 不需要（按会话启停已是正确形态） | `Toolbox/Core/KeyboardInterceptor.swift:23-25`（无 `needsDefaultTap`）；协议默认值 `Toolbox/Core/EventTapManager.swift:44-47`；`.consume` 在 `:145`、`:159`；启停 `:72`/`:79` |
| `HighlightOverlayManager`（MC 红点） | `leftMouseDown` + `keyDown` + `mouseMoved` | **true** | ❌ 仅 MC 会话期 | ✅ 需要（改鼠标/吞 Esc） | ❌ 不需要 | `Toolbox/Core/HighlightOverlayManager.swift:16-22`；注册 `AppDelegate.swift:415`、`HighlightOverlayManager.swift:176-182` |
| `CleaningModeController`（F2 锁键盘） | `keyDown`+`keyUp`+`flagsChanged`，priority 100 | **true** | ❌ **仅锁定期间**（`register(with:)` 只存引用不注册） | ✅ 需要（必须消费全部键盘） | ❌ 不需要 | `Toolbox/Core/CleaningModeController.swift:36-43`（`:42` true、`:43` priority 100）；**不立即注册** `:115-118`；只在此处真注册 `:151`；注销 `:166` |
| `ClipboardHotkeyManager`（**F-5 ⌥V 兜底**） | `keyDown` | **true** | ✅ 是（剪切板功能开启即常驻） | ⚠️ 见 §3（取决于兜底目标 (b)） | ⚠️ 见 §3 | `Toolbox/Clipboard/ClipboardHotkeyManager.swift:196-201`（`:201` true）；注册 `:102-104`、`ClipboardCoordinator.swift:25` |
| `ScrollWheelFlipper`（滚轮翻转） | **`scrollWheel`**（**不含键盘**） | **true** | ✅ 是（**仅当设置开启**；用户当前为 `enableScrollWheelFlip = true`） | ✅ 需要（要改事件） | ⭕ 功能开启期间需要 | `Toolbox/Core/ScrollWheelFlipper.swift:11-15`；条件注册 `:65-67`；启停 `:56-98` |
| `ThreeFingerSwipeDetector`（三指上滑） | `1<<29` 手势（**独立 tap**，不在统一 tap 内） | — | ✅ 常驻 | ❌ 显式 `.listenOnly` | ✅ 需要（手势无其他信号源） | `Toolbox/Core/ThreeFingerSwipeDetector.swift:52-70`（`:56` `.listenOnly`、`:64-71` 恢复逻辑） |

### 1.3 空闲态**事实**（运行证据 vs 代码推断 一致）

`~/Library/Logs/Toolbox/debug.log` 里 `EventTapManager` 自报的现场：

- **空闲常态**：`unified tap installed (mask=0x402, handlers=3, options=defaultTap)`
  `0x402 = (1<<1 leftMouseDown) | (1<<10 keyDown)`。
  三个 handler = `MCOpenKeyWatcher`(左键+键盘) + `CopyKeyWatcher`(键盘) + `ClipboardHotkeyManager`(键盘)。
  👉 **空闲时 keyDown 与 leftMouseDown 都在 active 掩码里，且回调挂主 RunLoop。**
- **滚轮翻转开启时**：`mask=0x400402, handlers=4, options=defaultTap`（多出 `1<<22 scrollWheel`）。
- **MC 激活期**：`0x400422`（+`mouseMoved`）/ `0x400c22`（+`keyUp`），handlers 5→6。
- 位值已用本机编译探针核对：`kCGEventLeftMouseDown=1`、`kCGEventKeyDown=10`、`kCGEventScrollWheel=22`、`kCGEventKeyUp=11`、`kCGEventMouseMoved=5`（探针见 `docs/能耗调研/scratch/兜底尽调/`）。

**推论**：空闲态让 tap 保持 active 的常驻原因，只可能是 `ClipboardHotkeyManager`（`needsDefaultTap=true`）与（若开启）`ScrollWheelFlipper`。**其余常驻 handler 全是 listen-only，它们本身不会让 tap 升格。**

### 1.4 顺手发现的设计瑕疵：`MCOpenKeyWatcher` 让 `leftMouseDown` 常驻

`MissionControlDetector.swift:586` 的掩码含 `leftMouseDown`，`:595-602` 每次左键点击都会 `probeAfterDismissalAction()`。
- 该 watcher **常驻**（`AppDelegate.swift:444`），因此**每一次系统范围左键单击**都会产生一次 tap 回调 + 一次主线程派发。
- 但它只在 **MC 激活期**才有意义（注释 `:575-581` 自己写明「MC 激活期间点击…」）。
- 现状：非 MC 期的点击是纯浪费（一次回调 + 一次 `DispatchQueue.main.async`）。
- **这不是本报告的主线，但它是同一类问题**：掩码/常驻范围没有按「什么时候真的有意义」收窄。
  建议：点击分支自行判 `detector` 是否 MC 激活后再派发（或在 MC 会话期注册该掩码）——**属独立小任务，不在本次评估范围内改动**。

---

## 2. Q2：F-5 的真实触发条件是什么，能不能检测

### 2.1 F-5 决策文档说的是什么

`docs/decisions/2026-09-15-剪切板热键CGEventTap兜底.md`：
- `:7` 现象：「部分界面按 ⌥V 剪切板不呼出，字符被打进输入框。」
- `:11` 根因：「Carbon `RegisterEventHotKey` 的事件在『**输入法激活态 / 对方 App 装了事件监听（企业微信、Electron 系）**』等场景下会被**抢派发**给前台输入框，热键回调不触发。这是系统分发层的问题，App 侧无参数可调。」
- `:16` 「兜底 handler 必须 `needsDefaultTap`（消费事件）：listen-only 不能吞事件，组合键仍会打进输入框——只改回 listen-only = 缺陷重现。」
- `:20-23` 双路去重 + `CFAbsoluteTimeGetCurrent()` 踩坑。
- 提交 `d7e60fe`（`git show --stat`）：只动了 4 个文件、+97 行，**没有附带任何复现日志/抓包/最小样本**。

### 2.2 反方核实：文档的根因描述站不住

**（1）「输入法抢派发」说法方向错了——不是「抢」，是「⌥+字母 由 TSM/输入法在 Carbon 匹配之前处理」**

- 【出处】Sindre Sorhus `KeyboardShortcuts` 的经典 issue #235，对 ⌥+字母 **间歇性失效**给出的根因是：macOS 的 `option+letter`（如 `option+q → œ`）由 **Text Services Manager 在 Carbon 热键事件分发之前**处理，事件在上游被消费，**永远到不了 Carbon handler**；间歇性来自「取决于当前 App 的 IME 模式」。
  [KeyboardShortcuts#235](https://github.com/sindresorhus/KeyboardShortcuts/issues/235)
- 【出处】其修复 PR #236 的结论：**只有「仅 option（不含 cmd/ctrl）」受影响；加上 ⌘ 或 ⌃ 就不会被 IME 拦截**。
  [KeyboardShortcuts#236](https://github.com/sindresorhus/KeyboardShortcuts/pull/236)
- 【出处】同库源码留有 Apple 侧回归标记 `isDisallowed`，注释：这是「**sandboxed apps on macOS 15.0 and 15.1**」的既有 bug，判定条件正是「含 Option 且除 Option/Shift 外没有其他修饰键」。
  [Shortcut.swift](https://github.com/sindresorhus/KeyboardShortcuts/blob/main/Sources/KeyboardShortcuts/Shortcut.swift)
- 【出处】Apple Frameworks Engineer 在开发者论坛对相关问题的回答：macOS Sequoia 起**有意限制**「只用 shift/option 做修饰键的热键注册」，理由是「shift+option 可以生成替代字符（如 Ø），会被键盘记录类恶意软件滥用」，「**hotkey registration 必须至少含一个非 shift/option 的修饰键**」；⌥⇧ 组合注册直接失败 `-9868 (eventInternalErr)`。
  [Apple Developer Forums thread/763878](https://forums.developer.apple.com/forums/thread/763878)
  ⚠️ 注意：⌥V 是「只有 option」，社区报告里它**仍可注册**，那条官方限制明确针对 option+shift。但官方给出的**理由本身**（Option 会产出替代字符）说明 Apple 清楚这类组合处于 IME/字符产出路径上。
- 【出处】⌥V 在 macOS 上产出 `√` 是**系统键盘布局**行为（US/ABC 的 Option 层字符映射，非输入法生成）。[cnblogs: Mac下如何输入√](https://www.cnblogs.com/ghj1976/p/archive/2020/11/30)

**（2）「企业微信 / Electron 装了事件监听抢派发」缺乏任何证据**
- 【出处】本次检索**没有找到**任何可靠报告证明「前台是 Electron/微信/企业微信时，别的进程注册的 Carbon 热键会失效」。**请不要把这条当作已知现象。**
- 【出处】`RegisterEventHotKey` **默认非独占**：多个 App 可注册同一组合并**同时被通知**（`kEventHotKeyExclusive` 才是压制其他注册者）。见本机 SDK `CarbonEvents.h` 中 `RegisterEventHotKey` 的 Discussion（无「独占抢派」语义）。因此「对方 App 抢派发」在机制上不成立。
- 【推测】用户观察到的「企业微信/Chrome 里的部分界面」差异，更可能是**这些界面当时的输入法/IME 状态不同**，或焦点在 CEF 渲染层的输入控件里——与 bundleID 相关，但机制是 **IME 状态**，不是 App 身份。这与 #235 描述的「间歇性」完全吻合。

> ⚠️ 需要强调：F-5 提交里**没有任何现场证据**（无日志、无复现记录）。上面是**反推**，可信度最高的是 #235/#236 给出的机制，而不是「企业微信/Electron」这个具体归因。

### 2.3 这个条件**可以**被检测，而且是确定性的

真实条件 = 「⌥+字母 会被文本输入系统/输入法当字符产出处理」，落到可实现判据上就是两件事：

| 要检测的东西 | API | 关键注意点 | 出处 |
|---|---|---|---|
| 当前选中的输入源 | `TISCopyCurrentKeyboardInputSource()` | ⚠️ **不要**用 `TISCopyCurrentKeyboardLayoutInputSource()`——当当前输入源是 IME 时它返回的是**底层键盘布局**，判不出「是不是中文输入法」 | 本机 SDK `TextInputSources.h:787-811` |
| 是否 ASCII 输入源（CJK IME 判据） | `kTISPropertyInputSourceIsASCIICapable`（CFBoolean） | 惯用判据 `IsASCIICapable == false` ⇒ CJK IME；注意是「自我声明」，可能不准 | 本机 SDK `TextInputSources.h:198-209` |
| 输入源切换通知 | `kTISNotifySelectedKeyboardInputSourceChanged` | 是 **CFDistributedNotification**（要走 `CFNotificationCenter`），不是 `NSNotificationCenter` | 本机 SDK `TextInputSources.h:1080-1091` |
| 前台 App | `NSWorkspace.shared.frontmostApplication?.bundleIdentifier` + `NSWorkspace.didActivateApplicationNotification` | 无需额外 TCC 权限（只读进程级元数据，不读对方 AX 树） | 本机 SDK `NSWorkspace.h:143-144`、`:294` |
| 安全输入 | `IsSecureEventInputEnabled()` | 任何进程开都会返回 true；**只能轮询、无通知**；安全输入下 `keyDown` 对**所有** tap 都不可见（`flagsChanged` 仍可见） | 本机 SDK `CarbonEventsCore.h:3044-3064`；[alt-tab-macos KeyboardEvents.swift](https://github.com/lwouis/alt-tab-macos/blob/master/src/events/KeyboardEvents.swift) |

【运行证据】本机实测（只读探针 `ime_state_probe.swift`，见 scratch）：
```
isrc=com.tencent.inputmethod.wetype.pinyin  kind=TISTypeKeyboardInputMode  front=com.google.Chrome  secure=0
```
**用户当前机器的真实状态就是「微信输入法拼音输入源选中」**——即 F-5 所描述的触发条件在用户日常使用中**长期成立**。这解释了为什么这个 bug 对用户是高频而不是偶发。

⚠️【出处】已知容错点：`TISSelectInputSource` 对 CJKV 输入源存在「只换菜单栏图标、实际未切换」的系统 bug（[Karabiner-Elements#1602](https://github.com/pqrs-org/Karabiner-Elements/issues/1602)），所以靠通知维护的输入源状态需要去抖/复查。

### 2.4 开源先例：条件式启停 tap

**最强先例 = alt-tab-macos（源码级、动机写得最清楚）**

[lwouis/alt-tab-macos](https://github.com/lwouis/alt-tab-macos) → `src/events/KeyboardEvents.swift`：
- **常驻被动 tap**：`CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly, eventsOfInterest: [.flagsChanged, .keyDown])`
  注释原文：**「Permanent passive tap」…「It never handles or suppresses typing.」**
- **条件启停的 active tap**：`CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap, options: .defaultTap, …)`，**创建后立即 `CGEvent.tapEnable(tap:enable:false)`**，仅在「切换器会话打开且 Esc 有绑定」时启用。
  注释原文：**「Created DISABLED; enabled only while a switcher session is open… Keeping this active HID keyDown tap out of normal typing is the #5766 fix (it was breaking third-party IMEs like Vietnamese EVKey).」**
- 该文件的 tap 挂在**后台 RunLoop**，而不是主 RunLoop。

👉 **这就是「listen-only 常驻 + active 按条件短暂启用」的完整源码先例，且它的动机同时包含「不要干扰输入法」和「不在正常打字路径上」。** 与本项目需求的形态几乎一模一样。

**第二先例 = KeyboardShortcuts 的「按配置条件装卸监听」**

[KeyboardShortcuts/HotKey.swift](https://github.com/sindresorhus/KeyboardShortcuts/blob/main/Sources/KeyboardShortcuts/HotKey.swift) + [PR #236](https://github.com/sindresorhus/KeyboardShortcuts/pull/236)：**仅当**存在「含 option 且无 cmd/ctrl」的注册组合时，才启用 `NSEvent.addGlobalMonitorForEvents`；最后一个此类组合注销时**整体拆除**。
👉 这是「**按运行期条件装卸全局键监听**」的先例（条件是配置而非 bundleID，但机制同构）。

**第三类 = per-app 条件化输入处理的成熟产品**
- Karabiner-Elements：`frontmost_application_if` 条件（`bundle_identifiers` 判据）已被长期使用，16.0.0 起还能用 AX 探测 Spotlight 这类覆盖窗。[release notes](https://karabiner-elements.pqrs.org/docs/releasenotes/)
  ⚠️ 但 Karabiner 走的是**虚拟 HID 驱动层**，不应与 CGEventTap 混为一谈。
- Espanso：支持按目标应用过滤匹配规则（`filter_exe` 等）。[Espanso 文档/社区整理](https://m.blog.csdn.net/gitblog_00052/article/details/156531246)
- 【未找到证据】本次检索**没有**找到 Espanso/skhd/Maccy/Ice/Loop/Snipaste/BetterTouchTool 等「按前台 bundleID 动态 install/uninstall **CGEventTap**」的具体代码位置。**所以「按 bundleID 装卸 tap」的直接先例目前只有 alt-tab-macos 的「按会话期启用/禁用」形态——而它已经足够用。**

---

## 3. Q3：两个兜底目标的精确区分

必须把 F-5 的两句话拆成两个**互相独立**的目标：

| 目标 | 描述 | 需要的 tap 能力 | 现状是否覆盖 |
|---|---|---|---|
| **(a) 不触发式** | Carbon **没有**触发 → 需要有人主动呼出面板 | **只需要「看得见 keyDown」** ⇒ listen-only 足够 | ✅ 覆盖 |
| **(b) 泄漏式** | Carbon 触发了但按键**也**进了输入框（「⌥V 变成打字」） | 需要**消费**事件 ⇒ 必须 active | ✅ 覆盖 |

### 3.1 `RegisterEventHotKey` 到底有没有吞掉按键？

- 【出处】**证据表明它会吞/会顶掉该组合的原有功能**：Stack Overflow「Why copy and paste in Finder doesn't work when I use RegisterEventHotKey」——注册 ⌘C/⌘V 后热键回调触发，但 Finder **不再执行复制粘贴**；被采纳的答案：「when you install a hot key handler, you replace the default functionality of that key combination in every app.」
  [SO 6186317](https://stackoverflow.com/questions/6186317/why-copy-and-paste-in-finder-doesnt-work-when-i-use-registereventhotkey-cocoa)
- 【出处】**在 IME 路径上它不吞、而且根本不触发**：见 §2.2 的 #235——⌥+字母 在上游被 TSM/IME 消费，Carbon 回调永远不到。此时**字符是被 IME 产出的**，当然进了输入框。
- 【出处】Apple **从未在文档里明写**「是否吞键」：`CarbonEvents.h` 中 `RegisterEventHotKey` 的 Discussion 只讲「同一 App 内同组合只能注册一次、不同 App 可同时被通知」，`kEventHotKeyPressed` 只讲携带 `kEventHotKeyID` 参数。**没有任何一句涉及前台 App 是否收到该键。**
- 【出处】【反方曾经的怀疑不成立】我一度怀疑 F-5 的现象其实就是「⌥V 被输入法产出 √」，即 (b) 是伪问题。**证据否定了这个怀疑**：正因为 IME 是「在 Carbon 匹配之前把 ⌥V 变成 √」，说明**在触发条件下 Carbon 根本没参与，也没吞**；用户的字确实进了输入框。因此 **(b) 是真问题，不是伪问题。**

**所以 (b) 的准确表述应该是**：
> 不是「Carbon 触发了但没吞干净」，而是「**在 IME 激活态下 Carbon 被整个短路了，这一次按键从未进入 Carbon 热键系统**，字符由输入/文本系统直接产出」。

### 3.2 于是 listen-only 能不能撑起兜底？

- 对 (a)：**能**。listen-only tap 看得见 keyDown，可以主动呼出面板。
- 对 (b)：**不能**。listen-only 永远 `passUnretained(event)`，字符照样进输入框。
  更糟的是会产生一个**新的、更差的体验**：**面板打开了，但输入框里同时多出一个 `√`**。

【代码证据】`Toolbox/Clipboard/ClipboardHotkeyManager.swift:204-215` 当前的兜底逻辑正是「匹配即 `fire()` + `.consume`」；而 `Toolbox/Core/EventTapManager.swift:225` 只有在 tap 是 active 时 `return nil` 才真的吞掉事件——**listen-only 下这个 `nil` 会被系统忽略**。

> **这就是 F-5 决策 `:16` 那句「只改回 listen-only = 缺陷重现」的合理内核。反方尽调在该点上**承认原决策正确**：若兜底目标包含 (b)，则消费能力必需。

### 3.3 但请注意一个关键的**前提**：(b) 只在「IME 激活态」出现

- (b) 的触发条件是**输入法状态**（§2.3 实测：用户机器当前就是微信拼音输入源）。
- 换言之：**只有「当前输入源非 ASCII-capable」时才需要 active**。ASCII 输入源（ABC/美式）下，⌥+字母 不产出字符，Carbon 热键正常工作，(b) 不存在。
  【推测】这一点是机制推理（#235 说「取决于当前 App 的 IME 模式」），**建议用下面 §6 的 T-1/T-3 真机验收来确认**，不要在未验证前把它当成既定事实。

---

## 4. Q4：能不能用 `kEventRawKeyDown` 等 Carbon 路径在不装 tap 的情况下补齐兜底？

**结论：不能。这条路线不仅无效，还会引入新的破坏。**

- 【出处】`kEventRawKeyDown` 在 `CarbonEvents.h` 中的 Discussion 原文（本机 SDK；引文经检索转述，行号未逐字复核）：
  「This is the **lowest-level keyboard input event**. When this event is sent, the keyboard input has not yet been processed by the Text Services Manager or passed to input methods. Usually, **you should not handle this event, because doing so may interfere with input methods**… **This event has a default handler on the application event target. The default handler calls the Text Services Manager to pass the event through to input methods.**」
  → 关键：它是**投给本进程的**按键事件；默认 handler 的职责就是喂给当前输入法。**你一旦消费它，就是在破坏输入法。**
- 【出处】跨 App 的全局热键走的是**另一条路**（`RegisterEventHotKey` + `kEventHotKeyPressed`），它由系统注册、非独占。alt-tab-macos 的全局热键装在 `GetEventDispatcherTarget()` 上，并注明 `GetEventMonitorTarget`/`GetApplicationEventTarget` 也可用但**需要辅助功能权限**。
  [alt-tab-macos KeyboardEvents.swift](https://github.com/lwouis/alt-tab-macos/blob/master/src/events/KeyboardEvents.swift)
- 【推测，但推理链很硬】`kEventRawKeyDown` 只有在你**就是前台 App** 时才会收到——因为「哪个 App 拿到这个按键」正是前台 App 的定义。所以它**不是全局热键的替代物**。
- 【出处】两者事件类相同（`kEventClassKeyboard`）、kind 不同（`kEventRawKeyDown=1`、`kEventHotKeyPressed=5`），技术上可同时 `InstallEventHandler`——但**这不会给你带来任何跨 App 能力**。
- 另需注意：本项目**已经在用** `InstallEventHandler` + `kEventHotKeyPressed`（`ClipboardHotkeyManager.swift:55-81`），F-5 的兜底恰恰是它**不够用**才加的。

---

## 5. Q5：替代方案对比（含「能不能彻底去掉键盘 tap」）

| 方案 | 做法 | 空闲能耗 | IME 激活态 (a) 呼出 | IME 激活态 (b) 防泄漏 | 复杂度/风险 | 评价 |
|---|---|---|---|---|---|---|
| **A 保持现状** | 常驻 active keyDown tap | 有（常驻 active；回调挂主 RunLoop） | ✅ | ✅ | 低 | 有效，但**违反 R1 字面**，且 active 常驻换来的是「一个我们其实只在特定输入法状态下才需要的消费能力」 |
| **B 完全移除键盘 tap** | 删掉 `needsDefaultTap`，只留 Carbon | 最优 | ❌ **不呼出** | ❌ 字符照打 | 最低 | **不可接受**：把 F-5 修好的 bug 原样放回去 |
| **C listen-only 常驻 + `NSEvent.addGlobalMonitorForEvents` 兜底** | 两个都只观察 | 中（两个监听） | ✅ | ❌ | 低 | 解决 (a) 不解决 (b)；且全局监听**需要「输入监控」权限**（新增权限 ⇒ 违反 R4）【出处：CGEventTapCreate 文档中 session tap 监听 keyDown 需辅助功能/输入监控授权】。**否决** |
| **D 条件化：listen-only 常驻 + active 仅在「输入源非 ASCII-capable」时启用**（照 alt-tab-macos 形态） | 用 `TISCopyCurrentKeyboardInputSource` + distributed 通知驱动 `CGEvent.tapEnable` | **只在中文输入法选中时 active**（对中文用户接近"常驻"，但语义正确、可解释、可随输入源关闭而归零） | ✅ | ✅ | 中（输入源状态维护 + 去抖） | ⭐ **短期最优的工程解**：不牺牲任何可靠性，把 active 的适用范围从「永远」收窄到「真正需要的输入法状态」 |
| **E 条件化：按前台 App bundleID 装卸** | `didActivateApplicationNotification` 驱动 install/uninstall tap | 同 D（按 App 粒度） | ⚠️ 有切换竞态 | ⚠️ | 高（App 名单无法穷举、切换抖动会频繁重建 tap） | ❌ **不推荐**：真实条件不是 App 而是 IME 状态（§2.2），按 App 建模会既漏又误 |
| **F 换热键：⌥V → 含 ⌘ 或 ⌃ 的组合（如 ⌃⌥V / ⌘⇧V）** | 只改默认值/设置 | 最优 | ✅（Carbon 正常工作） | ✅（不存在泄漏） | 低（**但属交互变更**） | ⭐⭐ **唯一能真正删掉常驻 active tap 的路径**。出处：#236 明确「加上 command 或 control 就不被 IME 拦截」。代价：`PROJECT_CONVENTIONS.md` R5 冻结交互，需李工批准 |
| **G 检测到泄漏后注入 Backspace 抹掉字符** | listen-only 兜底触发后 `CGEventPost` 一个 ⌫ | 低 | ✅ | ⚠️ 脆弱（光标位置、选区、非文本控件全部可能出错） | 高 | ❌ 否决：副作用不可控 |
| **H 把兜底 tap 挪到后台 RunLoop 线程** | 照 alt-tab-macos | 不变 | ✅ | ✅ | 低 | ⭕ **正交改进**：可显著降低 `kCGEventTapDisabledByTimeout`（主线程卡顿→系统禁用 tap→按键穿透）的概率。建议与 D/F 一起做 |

**「能不能彻底去掉键盘 tap？」——不能，但能去掉「常驻 active」。**
- 彻底去掉**键盘 tap**：不行。去掉后唯一热键机制就是 Carbon，而 Carbon 在 IME 激活态被短路（§2.3 实测用户机器长期处于该状态），(a) 和 (b) 都会复发。
- 去掉**常驻 active**（保留常驻 listen-only）：**可以，前提是二选一**：
  - **前提①（工程前提）**：按 §5-D 把 active 收窄到「输入源非 ASCII-capable」期间；或
  - **前提②（产品前提）**：按 §5-F 把热键改为含 ⌘/⌃ 的组合——此时 Carbon 在全部输入法状态下都正常，兜底 handler 可整体删除，统一 tap 在空闲态自动降为 `listenOnly`（`EventTapManager.swift:119-121`），**R1 字面即完全合规**。

**修完之后的空闲态预期**（可验收）：日志应出现 `options=listenOnly`，且 `handlers=3, mask=0x402`（滚轮翻转开启时 `0x400402/4` 仍为 defaultTap——那是滚轮功能合法需要）。

---

## 6. Q5：移除/收窄常驻 active 键盘 tap 的回归风险 + 可验收测试清单

### 6.1 回归风险清单

| # | 风险 | 触发场景 | 现有代码是否已有兜底 |
|---|---|---|---|
| R-1 | **⌥V 在中文输入法激活态下完全不呼出** | 输入源 = 微信拼音/搜狗/系统拼音，任意前台 App | ❌ 无（这正是 F-5 修的问题） |
| R-2 | **⌥V 呼出的同时 `√` 进输入框** | 同上（listen-only 方案的典型症状） | ❌ 无 |
| R-3 | **⌥V 在 ASCII 输入源下正常工作** → 造成「有时好有时坏」的观感 | 切换输入法后行为不一致 | 现状一致；改后需保证不引入新的不一致 |
| R-4 | **安全输入（密码框）下键盘 tap 收不到 keyDown**（active 与 listen-only 都一样），⌥V 失效 | 1Password / 浏览器密码框 / 终端 | ⚠️ 现状即如此（既存限制，不是新引入）；但**容易被误判成"改坏了"**，需在测试清单里显式覆盖 |
| R-5 | **主线程卡顿 → `kCGEventTapDisabledByTimeout` → 主动能槽位被系统禁用**，期间按键穿透 | MC 大遍历 / 截图 / 小米互联窗口操作 | ✅ `EventTapManager.swift:195-208` 有统一重新 enable；`ThreeFingerSwipeDetector.swift:64-71` 同款 |
| R-6 | **`KeyboardInterceptor` 的 `.consume` 在 listen-only 下静默失效**（⌘Q/⌘W 会穿透到系统，可能真的退出 App） | MC 激活期，且**同时**移除 F-5 与 `HighlightOverlayManager` 的 active | ⚠️ **当前是靠 `HighlightOverlayManager.needsDefaultTap=true`（MC 期间同时注册）兜住的——属于「靠别人的副作用正确」的脆弱依赖**。建议顺手给 `KeyboardInterceptor` 补显式 `needsDefaultTap = true` |
| R-7 | 输入源状态维护与实际不同步（CJK 切换系统 bug）→ active 该开没开 | `TISSelectInputSource` 失败场景 | 需自建：通知 + 去抖 + 定期复查 |
| R-8 | 频繁 `tapEnable/disable` 或 `tapCreate/destroy` 抖动 | 用户快速切换输入法 | 建议只做 `tapEnable` 启停，**不要** destroy/rebuild tap |
| R-9 | 三指手势 tap 是**独立 listen-only HID tap**，不受本次改动影响 | — | ✅ 无风险（`ThreeFingerSwipeDetector.swift:52-70`） |
| R-10 | 清理模式锁定期间的键盘消费 | 与本次改动无关（`CleaningModeController` 锁定才注册、`needsDefaultTap=true`） | ✅ 但必须回归确认「锁定期间的 tap 仍是 active」 |

### 6.2 可验收测试清单（真机，逐条给出观察判据）

> 原则：每条都要能**同时**回答「面板有没有呼出」和「有没有多打出一个字符」。建议改造后先加一次性埋点（`FSPerf` 同款环境变量门控），记录 `carbonFired / tapFired / frontBundleID / inputSourceID / secureInput`，一次真机跑完即可闭环。

| ID | 场景 | 操作 | 通过判据 |
|---|---|---|---|
| T-1 | **输入法中文态**（用户默认：微信拼音） | Chrome 输入框聚焦 → 按 ⌥V ×5 | ①面板每次呼出 ②输入框**无** `√` ③日志显示兜底路径触发 |
| T-2 | **输入法英文态**（ABC/美式） | 同上 | ①面板呼出（预期走 Carbon 主路）②无 `√` |
| T-3 | **输入法切换往返** | 拼音↔ABC 各切 5 次，每次切完按 ⌥V | 切换后行为与切换前**一致**，无「切一次坏一次」 |
| T-4 | **企业微信** | 会话输入框聚焦 → ⌥V ×5 | 面板呼出、无 `√`、无字符残留 |
| T-5 | **Electron：VS Code** | 编辑器聚焦 → ⌥V ×5 | 同上；且**不得**把 `√` 插入代码 |
| T-6 | **Electron：Slack** | 消息框聚焦 → ⌥V ×5 | 同上 |
| T-7 | **全屏 App** | 任一 App 全屏 → ⌥V ×3 | 面板能显示在全屏之上（回归：不因 tap 形态变化导致面板层级/显示异常） |
| T-8 | **SecureInput 密码框** | 浏览器/1Password 密码框聚焦 → ⌥V ×3 | 记录**既有行为**（预期：**不呼出**，因 keyDown 对所有 tap 不可见）。这是**既有限制**，改后不得变得更差；须在文档中明示 |
| T-9 | **清理模式锁定期间** | 开启清理模式 → 记键盘是否被完全吞掉 → 长按 ⌘L 3 秒解锁 | 锁定期间键盘全吞、解锁生效；测试期间 ⌥V 不应唤出面板 |
| T-10 | **MC 激活期间** | 触发 Mission Control → 悬停缩略图按 ⌘Q/⌘W | 目标窗口被关/退出；**且系统自身未收到这两个组合**（R-6 的直接验收） |
| T-11 | **空闲态 tap 形态** | 关闭滚轮翻转 → 静置 → 读 `debug.log` | 出现 `EventTapManager: unified tap installed (… options=listenOnly)`（若走 F 方案）或 `options=defaultTap` 且**仅在中文输入源选中时**（若走 D 方案） |
| T-12 | **唤醒/休眠往返** | 合盖→开盖（或 `pmset sleepnow`） | 与 T-1 结果一致；日志出现 tap removed/installed 配对，无残留 handler |
| T-13 | **主线程压力下按键** | MC 大遍历/截图标注进行中按 ⌥V | 面板呼出；无 `tap disabled` 连续刷屏；若出现，恢复后仍可用 |
| T-14 | **功能开关循环** | 设置里关掉剪切板功能 → 静置 → 再打开 | 关闭时不呼出；打开后 T-1 全部通过 |

---

## 7. 明确判断与前提条件

### 7.1 判断

1. **不建议以「省电」为由立刻移除 F-5 兜底 handler。** 在 IME 激活态下它承担的是**唯一的可用路径**；而用户机器的实测输入源长期就是微信拼音（§2.3 运行证据），移除等于把高频用户场景打回原形。
2. **但也不建议维持「无条件下常驻 active」。** 现状把 active 的适用范围放大到了「所有输入法状态、所有前台 App、整个进程生命周期」，而它真正需要的窗口是「输入源非 ASCII-capable 时」。这个放大**没有证据支撑**，且 F-5 决策文档给出的理由（「企业微信/Electron 抢派发」）经核查**没有证据、机制上也不成立**。
3. **必须纠正 F-5 决策文档的根因描述**（这是本次反方尽调最重要的产出）：真实成因是 **⌥+字母 组合在 Text Services Manager / 输入法阶段被消费，Carbon `kEventHotKeyPressed` 被整体短路**，**不是**「对方 App 装了事件监听来抢派发」。根因写错会导致后续所有方案选型都偏（例如去按 App 名单做条件化——那是错的维度）。
4. **根本解是换热键**：把默认 ⌥V 改成含 ⌘ 或 ⌃ 的组合（如 ⌃⌥V）。这是唯一能让「Carbon 在所有输入法状态下都可靠」并**真正删掉常驻 active 键盘 tap**的路径。代价是交互变更，需李工批准（`PROJECT_CONVENTIONS.md` R5）。
5. **「彻底去掉键盘 tap」不可行**，但「去掉常驻 active」可行——前提是先做到 §7.2 的任一条。

### 7.2 前提条件（二选一即可解锁「移除常驻 active」）

- **前提①（工程路径，不动交互）**：按 §5-D 实现「listen-only 常驻 + active 仅在输入源非 ASCII-capable 时 `tapEnable`」，并做输入源状态去抖/复查（§2.3 的 CJK 切换 bug），tap 只 enable/disable、**不 rebuild**。参照 alt-tab-macos 的形态与后台 RunLoop 挂载（§5-H）。
- **前提②（产品路径，交互变更需批准）**：把剪切板热键默认值改为含 ⌘/⌃ 的组合；验证 T-1～T-3 全通过后，可将 `ClipboardHotkeyManager` 的 `EventHandler` 扩展整体删除（`ClipboardHotkeyManager.swift:194-220`），空闲态 tap 自动降为 listenOnly。

### 7.3 无论走哪条路，都建议先做的三件小事

1. **补证据**：给两条路径各加一条 INFO 日志（`carbonFired` / `tapFired` + `frontBundleID` + `inputSourceID` + `secureInput`），跑一次 T-1～T-6。**没有这一步，任何结论都还是推测。**（F-5 当初就是缺了这一步。）
2. **修 `KeyboardInterceptor` 的隐式依赖**：显式声明 `needsDefaultTap = true`（`Toolbox/Core/KeyboardInterceptor.swift:23-25` 附近）。它 `.consume`（`:145`/`:159`）却依赖协议默认 `false`（`EventTapManager.swift:44-47`），当前仅靠 MC 期间 `HighlightOverlayManager.needsDefaultTap=true` 同时注册才生效——**一旦单独移除 F-5 而 MC 期高亮未注册，⌘Q/⌘W 会真的穿透到系统**（R-6）。
3. **收窄 `MCOpenKeyWatcher` 的 `leftMouseDown`**（§1.4，`MissionControlDetector.swift:586`）：让非 MC 期的左键点击不再产生回调。这是与主线同源、可独立交付的低风险改进。

---

## 8. 本次尽调的局限与未决项（诚实声明）

| 项 | 状态 |
|---|---|
| 「Carbon 是否吞掉按键」的**直接证据** | **未取到**。Apple 文档从未明写；本次只能用「Finder 复制粘贴被顶掉」的社区实证（[SO 6186317](https://stackoverflow.com/questions/6186317)）+ IME 短路机制反推（§3.1）。**这是一个真实的证据空洞**，建议用 §7.3-1 的埋点补齐原生证据。 |
| 「企业微信 / Electron 抢派发」 | **未找到任何支持证据**，且与 `RegisterEventHotKey` 非独占语义矛盾。判定为 F-5 文档中的**错误归因**。 |
| 「(b) 只在 IME 激活态出现」 | 【推测】机制推理 + #235 的「取决于 IME 模式」。**需 T-1/T-2/T-3 真机确认**。 |
| 「按前台 bundleID 装卸 CGEventTap」的直接开源先例 | **未找到**（Espanso/skhd/Maccy/Ice/Loop/Snipaste 等均无源码级引用）。可得的最强先例是 alt-tab-macos 的「按会话期启用/禁用 active tap」。 |
| active vs listen-only 的**量化功耗差** | **未取到**。已知的是「任何 tap 都要被逐事件唤醒」；active 的额外代价（WindowServer 等回调）落在 WindowServer 侧，进程侧能量计测不到（主智能体已实测：约 20~30 µJ/事件、CPU ~2.5~4 µs/事件 → **成本主体是唤醒**）。因此**本报告没有把「省电」当作移除 active 的主要理由**，主要理由是「适用范围过度」与「R1 字面合规」。 |
| 我未能用合成事件复现 ⌥V 行为 | 本机注入 `⌥V` 的实验未取得有效样本（注入按键未落到目标文档），**结论未采信**；该实验脚本保留在 scratch 供后续排查。 |

---

## 9. 交付物与证据目录

| 文件 | 说明 |
|---|---|
| `docs/能耗调研/04-常驻active键盘tap的必要性尽调.md` | 本报告 |
| `docs/能耗调研/scratch/兜底尽调/ime_state_probe.swift` | 只读探针：采样输入源 ID / 前台 App / SecureInput。**已在本机编译运行**，输出了 §2.3 的实测行 |
| `docs/能耗调研/scratch/兜底尽调/optv_trace.swift` | 被动 listen-only ⌥V 现场取证探针（不消费事件，供后续做 T-1~T-3 时取证） |
| `docs/能耗调研/scratch/兜底尽调/optv_consume_test.swift` | 「按键是否被吞掉」判别实验脚本（本次未取到有效样本，保留供排查） |

**未改动任何 `Toolbox/**` 源码，未修改任何仓库既有文件。**

### 附：本次尽调对用户的副作用（如实声明）

在 §8 那次未成功的 `⌥V` 注入实验中，脚本为读取「文档里有没有 `√`」而发了一次 ⌘A/⌘C，**导致当时的前台窗口（DSH Web GUI）内容被复制进了系统剪贴板**，用户原有的剪贴板内容已被覆盖。实验脚本随后已把剪贴板改写为 `DSH_SCRATCH` 清理。**如果您需要保留原来的剪贴板内容，请及时确认。** 该实验路径已判定为不可靠，脚本保留在 scratch 但**不建议再用**（若要复现 T-1~T-3，请用 `optv_trace.swift` 的被动取证方式，它绝不注入也不复制）。
