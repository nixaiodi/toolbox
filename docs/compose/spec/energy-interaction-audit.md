---
feature: energy-interaction-audit
status: delivered
updated: 2026-09-21
branch: main
commits: 0d5aa27..0d5aa27
---

# 交互功耗深度评估（2.1.0 基线）

## Report

**What was built** — 在 v2.1.0 基线（tag `v2.1.0` / commit `0d5aa27`，功能代码与前一提交一致，仅主版本号升为 2.1.0）上完成**只读**交互功耗审计：三路并行子代理穷尽键盘 / 触控板鼠标 / 定时器与系统事件唤醒源，结合真机 UserDefaults、`debug.log` 掩码、静止 cputime 与 sample 堆栈交叉验证。结论：空闲真零唤醒成立；键盘功耗来自统一 EventTap 的 keyDown 并集（MCOpenKeyWatcher + 剪切板 F-5/CopyKeyWatcher）；双指功耗来自用户开启的滚轮翻转（scrollWheel 必进 defaultTap，纯触控板零功能收益）；单指在代码层无 mouseMoved 常驻监听，首要嫌疑为常驻 gesture(type29) tap 与 SkyLight 窗口涓流/测量噪声。产出保功能优化矩阵 8 项（含可行性与 R1 合规），**未改任何产品功能代码**。

**Verification** — `git status` 干净；tag `v2.1.0`→`0d5aa27`；Info.plist=2.1.0；静止 8s cputime `0:27.36→0:27.36`（%CPU=0）；日志 idle mask=`0x400402`；评审抽查 5 条关键声称源码复核全部成立，**Verdict: PASS**（无 critical）。

**Journey log** — 工作区曾有未提交「能耗开关」实验，李工裁定废弃，以 7a3f179+版本号为基线；CGEventTap 无法按具体键过滤，「只听快捷键」只能靠 Carbon + 少挂 keyDown handler；旧 decision 文档对 KeyboardInterceptor 的归因是当时代码，当前已改为 MC 期门控；纯触控板开滚轮翻转属实现税非平台必然；静止 cputime=0 说明波动必来自交互事件或测量层，不是空闲空转。

## [S1] Problem

## [S1] Problem

用户在 **v2.1.0 基线**（功能相对完美、禁止为评估改产品代码）上体感：

| 操作 | 体感 Energy Impact |
|---|---|
| 空闲 | ≈0（认可） |
| 触控板单指滑动 | 有明显功耗波动（预期应为 0） |
| 触控板双指滑动 | 有功耗（翻转滚轮开启；预期应为 0 或仅鼠标滚轮） |
| 键盘输入 | 有功耗 1–2（预期仅特定快捷键才唤醒） |

需要：**先确定功耗来源，再评估保功能前提下是否仍有优化空间**；本阶段只评估、不改功能。

## [S2] Design

### 基线与边界

- 回滚点：git tag `v2.1.0` / commit `0d5aa27`（Info.plist `CFBundleShortVersionString=2.1.0`；功能代码与 `7a3f179` 一致）。
- 已废弃：工作区曾出现的「EdgeDock/剪切板能耗开关」未提交实验，不以之为现状。
- 产品代码 **零功能改动**；允许：评估文档、真机只读采样命令、对话结论。
- 宪法 R1：能耗只降不升；优化建议不得引入新常驻 Timer/EventTap/轮询。

### 功能保证（任何优化建议不得破坏）

- EdgeDock 吸附/悬停/取回
- MC：三指上滑/F3 检测、悬停红点、⌘Q/⌘W
- 剪切板：⌥V + 复制入库完整性（含菜单/右键；F-5/F-12）
- 清理模式 F2、截图热键、滚轮翻转（若用户开启）

### 评估方法

1. **全库唤醒源扫描**（三路并行子代理）：EventTap 掩码与 handler、NSEvent monitor、Timer/polling、SkyLight/AX、Carbon 热键、trackingArea。
2. **真机对照**（只读）：UserDefaults、debug.log 掩码、静止 cputime、sample 堆栈。
3. **结论形态**：每个体感现象 → 根因 → 保功能优化空间（高/中/低/不可）→ 是否违反 R1。

### 真机实测（2026-09-21，已装实例 PID 24645）

| 项 | 观测 |
|---|---|
| UserDefaults | `enableScrollWheelFlip=1`，`enableClipboardHistory=1`，`enableEdgeDock=1`，`isPaused=0` |
| 空闲统一 tap | `mask=0x400402`（scrollWheel\|keyDown\|leftMouseDown），`defaultTap`，handlers=4 |
| MC 会话期 | 临时变为 `0x400422`/`0x400c22`（+mouseMoved / +keyUp）；失活回落 `0x400402` |
| 手势 tap | `Gesture event tap installed (listen-only, always-on…)` 常驻 |
| 剪切板 | 「推送主路径 + ⌘C 快路径，零轮询」；热键 ⌥V；无「降级 0.5s」 |
| **静止 8s cputime** | `0:27.36 → 0:27.36`，**%CPU=0.0**（真零唤醒） |
| sample（静止） | 主线程 AppKit `nextEventMatchingMask` 等待；无业务堆栈热点 |

**解读**：空闲设计达标；用户看到的波动必然来自「输入事件到达后被叫醒」或「活动监视器/系统层噪声」，不是空闲空转。

### 掩码位对照（CGEventType）

| 位 | 事件 | 0x400402 是否含 |
|---|---|---|
| 0x2 | leftMouseDown | 是 |
| 0x20 | mouseMoved | **否** |
| 0x400 | keyDown | 是 |
| 0x800 | keyUp | 否（MC/清理期才可能） |
| 0x400000 | scrollWheel | 是（用户翻转开启） |

## [S3] Out of Scope

- 不实现任何优化代码、不改交互常量、不改开关默认值。
- 不重新设计剪切板完整性策略（F-5/F-12 保持）。
- 不把 Activity Monitor 分数直接当作 CPU 真值；以 cputime/sample 为准。
- 不处理与能耗无关的 BUG 清单。

---

# 评估结论（扫描 + 真机交叉）

## A. 三个体感现象的根因判定

### A1. 键盘输入有功耗 —— **机制成立，属「每键必进」税**

| 唤醒源 | 位置 | 空闲常驻 | 打字触发 | 单次成本 | 优化空间 |
|---|---|---|---|---|---|
| EventTapManager 统一分发 | `EventTapManager.swift:114-116,193-225` | 是 | **每 keyDown** | Mach 唤醒 + 锁 + 遍历 | 架构层不可去；空间在减 handler |
| **MCOpenKeyWatcher** | `MissionControlDetector.swift:583-619`；`AppDelegate.swift:442-444` | **是，无条件注册且从不注销** | 每 keyDown + leftMouseDown | O(1) 比较 | **高**（最大钉子户） |
| ClipboardHotkey F-5 兜底 | `ClipboardHotkeyManager.swift:194-215` | 默认开（剪切板） | 每 keyDown | O(1) | **中**（为 IME/企业微信可靠性） |
| CopyKeyWatcher ⌘C/⌘X | `ClipboardMonitor.swift:317-333`；`ClipboardCoordinator.swift:24-29` | 默认开 | 每 keyDown | O(1) | **高**（可依赖 F-12 推送） |
| Carbon ⌥V / 截图热键 | 系统热键表 | 是 | **否**（非匹配键不进本进程） | 0 | 已是最优 |
| KeyboardInterceptor / Highlight / CleaningMode | 各文件 | **否**（MC 期/锁定期） | 条件期 | 已门控 | 低 |

**要点**：

1. macOS 的 CGEventTap **只能按事件类型订阅**，不能在系统层写「只通知 ⌥V/F3」。只要掩码含 keyDown，**每次按键都会唤醒本进程**。
2. 「只听特定快捷键」的公开能力 = **Carbon RegisterEventHotKey**（主路已是）；F-5 EventTap 是为补 Carbon 被抢场景，去则伤 ⌥V 可靠性。
3. **即使关掉剪切板**，keyDown 仍留在掩码内：MCOpenKeyWatcher 无条件注册；且启动时 `ClipboardCoordinator.register(with:)` 在 `!isActive` 时仍会挂上 CopyKeyWatcher（F-5 因未 install 不挂）。关剪切板**去不掉打字唤醒**。
4. 单次回调便宜（微秒级 O(1)），贵的是**唤醒次数**与 **defaultTap**（WindowServer 等回调，进程难 App Nap）。
5. 历史决策文档 `2026-09-15-剪切板热键CGEventTap兜底.md` 写「keyDown 已在掩码内因 KeyboardInterceptor」，描述的是**当时代码**（09-16 评估曾记载启动即注册）；**当前 2.1.0 基线** Interceptor 仅 MC 期门控，空闲 keyDown 由 **MCOpenKeyWatcher +（剪切板开时）F-5/CopyKeyWatcher** 撑住。

**用户预期对照**：「应该只监听特定快捷键」——在保住 F-5 + 复制完整性 + 键盘开 MC 的前提下，**做不到 100%**；但可把常驻 keyDown 从「3 源」压到「0～1 源」，打字功耗应明显下降。

### A2. 双指滑动有功耗 —— **翻转滚轮开启时的实现税（可优化）**

| 事实 | 证据 |
|---|---|
| 用户 `enableScrollWheelFlip=1` | UserDefaults 真机读数 |
| 掩码含 scrollWheel，tap 为 defaultTap | 日志 `mask=0x400402` |
| 触控板双指 = scrollWheel 且 `isContinuous=1` | `ScrollWheelFlipper.swift:103-117` 放行不改方向 |
| mask 层无法区分鼠标滚轮 vs 触控板 | 平台约束：同为 CGEventType.scrollWheel |

**结论**：

1. **当前实现下**：双指每一次滚动都会进工具箱进程再放行——与体感一致。
2. **功能本质上**：翻转功能只服务**外接鼠标滚轮**；用户仅用触控板时**零功能收益**，却付全程唤醒税。
3. **优化空间：高（且不改功能语义）**  
   - 仅在检测到外接滚轮鼠标时才 `register` scrollWheel；纯触控板时 `unregister`。  
   - 或设置页提示：无外接鼠标时建议关闭「翻转滚轮」。  
   - **做不到**：同一 tap 内「不进进程就滤掉触控板」。

### A3. 单指滑动有功耗 —— **代码无 mouseMoved 常驻监听；首要嫌疑是手势 tap / 系统涓流**

| 路径 | 单指是否触发 | 说明 |
|---|---|---|
| 统一 tap mouseMoved | **否** | 空闲掩码不含 0x20（真机已证） |
| EdgeDock 全局 NSEvent | **否** | mask 仅 Down/Dragged/Up/flagsChanged |
| ScrollWheelFlipper | **否** | 单指不产 scrollWheel |
| **ThreeFingerSwipeDetector type29** | **不确定，首要嫌疑** | 常驻 listen-only；有触点事件即 `NSEvent+allTouches()`；1–2 指在 `count>=3` 早退，**但唤醒可能已发生** |
| EdgeDock lineStrip trackingArea | **条件态** | 仅「有吸附窗 + 光标扫过边缘条」 |
| MC / 截图会话 mouseMoved | **否**（非空闲） | 会话期合理 |
| SkyLight → CGWindowList | **弱相关旁路** | 任意 App 窗口事件 → 全量窗口列表（未走 100ms 缓存） |
| 活动监视器/系统 HID | **可能** | Energy 分数含系统层；静止时本进程 cputime=0 |

**真机关键证据**：用户**静止**时 cputime 8 秒纹丝不动 → 单指若导致工具箱真耗电，必有事件进进程；若 cputime 不涨而 Energy 抖，则是测量/系统层。

**优化空间（若真机 sample 证实手势 tap 高频回调）：中～高**——手势 tap 空闲期 disable、仅短窗 arm，或回调更早退出；**须单独立卡**，因涉及 MC 打开延迟（R5 交互冻结需评估）。

## B. 保功能优化矩阵（仅建议，本基线不实施）

| # | 优化项 | 能省什么 | 功能代价/风险 | 可行性 | 违反 R1？ | 优先级 |
|---|---|---|---|---|---|---|
| 1 | 纯触控板时不 register 滚轮翻转 / 或 UI 引导关闭 | **双指滑动零唤醒** | 无外接鼠时无功能损失；有鼠标时需 HID 检测正确 | 高 | 否 | **高（体感直接）** |
| 2 | MCOpenKeyWatcher 改为可关/降级/仅手势路径 | **空闲 keyDown 可退出掩码** | F3/⌃↑/Esc 键盘确认可能变慢约 0.3–0.6s（估算，实施卡需实测）；三指+SkyLight 仍可开 MC | 中高 | 否 | **高** |
| 3 | `ClipboardCoordinator.register` 在 `!isActive` 时不挂 CopyKeyWatcher | 关剪切板后少 1 个 keyDown handler | 几乎无（start 时再注册） | 高 | 否 | 高（小改） |
| 4 | F-5 tap 兜底设开关 / 探测失败再挂 | 少 1 个 keyDown handler + 可能 listenOnly | ⌥V 在 IME/Electron 界面可能失效（F-5 历史问题） | 中 | 否 | 中（需李工权衡） |
| 5 | EdgeDock `isPaused`/关闭时真正 deactivate monitor | 暂停后点击/拖拽/修饰键不再进进程 | 无（暂停语义变完整）；属 PM-2/R2 | 高 | 否 | 中 |
| 6 | SkyLight：节流 0.15→0.3s、闲置放宽、（可选）owner 过滤；`exposeSurfacePresent` 走缓存 | 活跃桌面涓流 CPU；降假 MC 风险 | 过滤过严可能漏检 MC | 中高 | 否 | 中 |
| 7 | 手势 tap 空闲 disable / 短窗 arm | 单指/双指若被 type29 唤醒则显著下降 | 可能影响三指上滑首次延迟 | 中（需真机证实） | 否（不新增源） | 中（待实验） |
| 8 | CopyKeyWatcher 仅依赖 F-12、默认不挂 keyDown | 打字少 1 handler | 键盘复制入库延迟（推送桥健康时影响小） | 中 | 否 | 中 |

## C. 若只能做 2–3 个改动（推荐顺序，仍待李工批准后另立任务卡）

1. **滚轮翻转：纯触控板不注册 / 设置引导** —— 直接消掉用户双指体感，风险最低。  
2. **MCOpenKeyWatcher 门控或降级** —— 才能让「打字」真正接近 Carbon-only 的理想。  
3. **小缺口：剪切板关闭时勿注册 CopyKeyWatcher + EdgeDock 暂停真摘除** —— 语义正确、R1 友好。  

**不要动**：F-5 完全移除（除非接受 ⌥V 可靠性回退）、三指开 MC、复制完整性、清理模式锁定期消费键盘。

## D. 鼠标 vs 触控板（直接回答）

| 问题 | 答案 |
|---|---|
| 翻转滚轮该管什么？ | 只应服务**外接鼠标滚轮**；代码已用 `isContinuous` 区分，触控板不改方向 |
| 双指为何仍耗电？ | 开关开启 → scrollWheel 进统一 defaultTap → **进进程后才放行**；平台无法 mask 层分流 |
| 触控板是否不该走同一路径？ | 理想不该；公开 API 下唯一干净做法是「无鼠标设备则不订阅 scrollWheel」 |
| 单指移动为何也有波动？ | **产品代码空闲无 mouseMoved 监听**；嫌疑：① 手势 type29 tap ② SkyLight ③ 测量噪声；静止 cputime=0 已证空闲不空转 |
| 三指/拖窗才耗电？ | 大方向对；三指/拖拽/MC 为条件态高成本；另有一条与输入弱相关的 SkyLight 涓流 |

## E. 不可做 / 不要做的

- 不要为省电拆掉 F-5、F-12 复制完整性、三指开 MC、清理模式锁键盘。
- 不要新增常驻 Timer / EventTap / 轮询（宪法 R1）。
- 不要假设 EventTap 能「只监听特定键」——那是 Carbon 的能力。
- 不要把双指与鼠标滚轮拆成两条 tap「分开耗电」——收益小、复杂度高、违背 tap 合并原则。
- **本 2.1.0 基线评估阶段不改产品代码**；任何实施须另立任务卡 + worktree + `./build.sh` 全绿。

## F. 空闲常驻唤醒源清单（健康态、默认设置）

| 源 | 空闲常驻 | 与键鼠关系 |
|---|---|---|
| 统一 EventTap（keyDown\|leftMouseDown\|scrollWheel） | 是 | 键/左键/双指与滚轮 |
| ThreeFingerSwipeDetector gesture tap | 是 | 触点事件 |
| EdgeDock 全局 NSEvent（非 mouseMoved） | 是（开关不停，PM-2） | 点击/拖拽/修饰键 |
| Carbon 热键（剪切板/截图） | 是 | 仅热键 |
| SkyLight 窗口事件 + AXObserver + 空间通知 | 是 | 弱（窗口/空间） |
| NSWorkspace 睡眠/应用激活等通知 | 是 | 弱 |
| PasteboardEventBridge swizzle | 是（钩子） | 复制才醒 |
| Accessibility 5s / Clipboard 0.5s / EdgeDock 30ms / Hover 0.25s | **否**（条件态） | 见交互清单 |

**条件态**：MC 期 → hover 0.25s + 1s + mouseMoved 30ms + KeyboardInterceptor；拖拽期 → 30ms 轮询；权限不齐 → 5s；swizzle 失败 → 0.5s。

## G. 任务验收对照

- [x] T1: 确认 2.1.0 基线干净可回滚 — git status 干净；tag `v2.1.0`→`0d5aa27`；Info.plist=2.1.0
- [x] T2: 并行全库扫唤醒源 — 键盘/触控板鼠标/定时器系统事件三份清单（file:line 齐全）
- [x] T3: 真机对照 — 静止 cputime 零增长；UserDefaults；日志 mask=0x400402；sample 空闲无业务热点
- [x] T4: 撰写评估结论 — 本文档 A–F
- [x] T5: 子代理评审 — PASS（5/5 声称复核成立；C-1～C-3 已在 finalize 时修订）

## Tasks

- [x] T1: 确认 2.1.0 基线干净可回滚 — acceptance: `git status` 干净；tag `v2.1.0` 指向 `0d5aa27`；Info.plist=2.1.0 (covers: S2)
- [x] T2: 并行全库扫唤醒源 — acceptance: 键盘/鼠标触控板/定时器与系统事件三份清单，均含 file:line 与空闲/交互是否常驻 (covers: S2)
- [x] T3: 真机对照实验 — acceptance: 静止 cputime 与日志掩码可追溯 (covers: S2; depends: T1)
- [x] T4: 撰写评估结论 — acceptance: 三个体感现象均有根因判定 + 优化矩阵 + 不可做清单 (covers: S1; S2; depends: T2, T3)
- [x] T5: 子代理评审结论 — acceptance: 证据可追溯、建议均标功能代价 (covers: S2; depends: T4)
