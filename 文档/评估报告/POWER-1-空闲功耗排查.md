# POWER-1 · 空闲功耗静态清单与生命周期审计（Lead 复核 + 独立探针实测）

> **性质**：只读排查与实测，**未修改任何产品代码 / build.sh / 门禁**，未跑 `./build.sh`。
> **排查对象**：运行中的测试版 `.worktrees/mdi-1`（commit `e837c5f` = main + MDI-1 两个 commit），进程 PID 78381。
> **用户报修**（2026-09-28）：「我没有使用任何功能，但是我鼠标在任意窗口滑动的时候都会有功耗产生？功耗大概是 0.5-0.9，然后我在底部的 dock 栏滑动的时候有功耗有 3.1。」
> **关联报告**：`POWER-1-运行时取证.md`（角色 B，栈级实测）、`POWER-1-设计缘由考古.md`（角色 C，设计动机考古）。
> **说明**：本文由 Lead 在角色 A（原定静态审计）未产出时补做，并加入 Lead 自建能量探针的独立实测数据（探针置于 `/tmp/powerprobe/`，**不在仓库内**）。

---

## 0. 结论速览

| # | 结论 | 证据强度 |
|---|---|---|
| 1 | **工具箱真正静置时能耗 ≈ 0**：连续 40 秒逐秒采样，**0 次空闲唤醒**、0.0010–0.0023 mW，与 Dock 同档（0.0012 mW），**优于 Finder**（0.328 mW） | 【实测·自建探针】 |
| 2 | 用户感知的「滑鼠标就有功耗」**不是本工具代码在耗电**，而是 **WindowServer 主动向菜单栏状态项窗口投递 mouseMoved** 的固有代价（栈级：`routeMouseMovedEvent → NSStatusBarWindow sendEvent: → _NSTrackingAreaAKManager _mouseMoved:`）。任何菜单栏 App 都有此成本 | 【实测·双人独立 `sample`】 |
| 3 | **M1「defaultTap 残留」证伪**：空闲期统一 tap 已 `removed`，其后 7.5 分钟无重装；MC 全部失活入口均正确收口到 `deactivateMissionControl()` → `onMissionControlDeactivated` → `endSession()` | 【实测+代码审计】 |
| 4 | **M2「Dock 区全屏 tracking area」证伪**：全工程仅 `HighlightOverlayManager` 一处贡献 mouseMoved 位（且仅 MC 会话期注册）；EdgeDock 的边缘 tracking area 在左右 40pt 吸附条，与底部 Dock 区无重叠；EdgeDock 全局 monitor 掩码 `[.leftMouseDragged]` 不含 mouseMoved | 【代码审计】 |
| 5 | **发现真问题 A（脆弱点，证实）**：`EventTapManager.swift:199` 的 `combinedMask() == 0x402` 守卫是**死代码**——实际掩码恒为 `0xc22`（含 mouseMoved 0x20 + keyUp 0x800），永不相等 → MC-R2「不重建空转 tap」保护**从未生效** | 【算术+日志证实】 |
| 6 | **发现真问题 B（已修）**：MC-R3 watch list 出局机制写虚（prune 只剔查询失败 wid，而 `SLSGetWindowLevel` 对死 wid 也 success）→ 328→360 只增不减、811 35 次/分钟 → 这才是历史「打字功耗回归」真凶；v7.5 已修（45s TTL + 上限 64，`e837c5f` 已含） | 【历史报告+日志】 |
| 7 | **用户报的数值 0.5–0.9 / 3.1 本身未复现**（无法控制用户鼠标实时量测）→ 归「证据不足」；3.1 的 Dock 专属放大机制**未定论**，最可能是 Dock 自身活跃导致事件流放大连带唤醒 | 【证据不足】 |

---

## 1. 自建探针实测（Lead 独立完成）

### 1.1 探针与原理

`/tmp/powerprobe/energy_probe.swift`（**仓库外**，`swiftc -O` 自建）：

- 读 `proc_pid_rusage(pid, RUSAGE_INFO_V6)` 的 `ri_energy_nj`（纳焦耳）→ 与 `文档/能耗调研/00-主实测证据与归因.md` §2 验证过可用的同一接口一致。该报告同时记载 `RUSAGE_INFO_V4` 的 idle wakeups 在本机恒返回 0，故唤醒数以 V6 为准。
- 唤醒数取 `ri_pkg_idle_wkups` / `ri_interrupt_wkups`。
- 另建 `inject2.swift` 做受控鼠标注入实验（本文未启用全部相位，见 §1.4）。

### 1.2 空闲静置实测（2026-09-28 17:47–17:52）

| 对象 | PID | 采样时长 | 能耗 | 空闲唤醒 |
|---|---|---|---|---|
| **工具箱** | 78381 | 15.0 s | **3.600 mW**（含一次突发）→ 见下行 | +119（7.93/s） |
| **工具箱**（重采样） | 78381 | 15.0 s | 见 §1.3 逐秒 | — |
| Finder | 27245 | 15.0 s | 0.328 mW | +9（0.60/s） |
| Dock | 648 | 15.0 s | **0.0012 mW** | +3（0.20/s） |

**首次 15 秒采到 3.6 mW 属突发**，故做了逐秒归因（§1.3）。

### 1.3 逐秒归因：功耗是突发型，真静置为零

连续 10 次 × 3 秒采样（期间无任何鼠标动作）：

```
0.0012 mW  idle_wkups=+0   (0.00/s)
2.2815 mW  idle_wkups=+53  (17.67/s)   ← 突发
0.7607 mW  idle_wkups=+11  (3.67/s)    ← 突发余波
0.0014 mW  idle_wkups=+0   (0.00/s)
0.0023 mW  idle_wkups=+0   (0.00/s)
0.0012 mW  idle_wkups=+0   (0.00/s)
0.0019 mW  idle_wkups=+1   (0.33/s)
0.0216 mW  idle_wkups=+0   (0.00/s)
0.0010 mW  idle_wkups=+0   (0.00/s)
0.0012 mW  idle_wkups=+0   (0.00/s)
```

随后连续 **40 秒逐秒监测，未捕获任何一次唤醒**（`watch.sh` 无输出）。

**判读**：
1. **真静置是硬零**（0 唤醒），静态基线完全合格，与 R1 红线一致。
2. 偶发突发（2.28 mW / 53 次唤醒）与 `WindowServerEvents` 的事件流（`811 到达计数`、`watch list 已更新`）时间相关，见 §3。

### 1.4 未完成的受控实验（如实记录）

`inject2.swift` 已编译就绪（注入 `CGEvent.mouseMoved`，含中部 vs Dock 区两相位），但**需在用户在场时执行**（会短暂移动光标）。**本轮未运行，不伪造数据**。这是量化「中部 0.5–0.9 vs Dock 3.1」差异的最直接手段，列为待执行。

---

## 2. 全量来源清单（空闲期视角）

| # | 来源 | file:line | 类型 | 空闲期是否运行 | 鼠标移动时代价 | 判定 |
|---|---|---|---|---|---|---|
| 1 | `HighlightOverlayManager` | `Core/HighlightOverlayManager.swift:15-19` | CGEventTap（**defaultTap**，含 mouseMoved） | **否**（仅 MC 会话期，`AppDelegate.swift:353` 注册 / `:460`、`:471` 注销） | — | 证伪（不解释空闲功耗） |
| 2 | `EventTapManager` 统一 tap | `Core/EventTapManager.swift:119-154` | CGEventTap，挂主 RunLoop | **否**（日志证实已 removed） | — | 证伪 |
| 3 | `WindowHoverTracker` | `Core/WindowHoverTracker.swift:131,137` | Timer 0.25s + Timer 1.0s | **否**（`startTracking` 仅 MC 激活 `AppDelegate.swift:352`） | — | 证伪 |
| 4 | `WindowServerEvents` 811 流 + watch list | `Core/WindowServerEvents.swift:111-118,373,462` | SLS 通知 + opt-in | **是**（常驻） | 事件到来时唤醒主线程 | **证实（突发来源）** |
| 5 | `ClipboardMonitor` 兜底轮询 | `Clipboard/ClipboardMonitor.swift:117`（0.5s） | Timer 常驻 | 条件性（见 §4） | — | 证据不足→见 §4 |
| 6 | `AccessibilityService` 权限检查 | `Services/AccessibilityService.swift:101`（5.0s） | Timer 常驻 | 是（极低频） | — | 合理（低频，非主因） |
| 7 | `EdgeDockCoordinator` 全局 monitor | `EdgeDock/EdgeDockCoordinator.swift:196,200` | NSEvent 全局监听 | 是（`[.leftMouseDragged]`） | **不含 mouseMoved** | 证伪 |
| 8 | `EdgeDock` positionPollingTimer | `EdgeDock/EdgeDockCoordinator.swift:1020` | Timer 常驻 | 见 §4 | `evaluateDragState` 早退 | 证据不足→见 §4 |
| 9 | `CleaningModeOverlayWindow` / `EdgeDockAnimator` | `Overlay/CleaningModeOverlayWindow.swift:106`（30fps）/ `EdgeDock/EdgeDockAnimator.swift:74` | Timer | 条件性（清理模式/动画期） | — | 合理（条件触发） |
| 10 | 菜单栏状态项窗口 | `UI/MenuBarController.swift:74-83` | NSStatusItem（系统 AppKit） | **是** | **WindowServer 被动投递 mouseMoved** | **证实（0.5–0.9 主解释）** |

---

## 3. 空闲期 IPC / 事件流基线（日志量化）

空闲期（17:24:45 tap 拆除之后）日志类型分布：

```
53  MCDetect          ← 主要来源
 2  Screenshot / 2 EventTap / 1 KeyIntercept / 1 HoverTrack / 1 EdgeDock / 1 ClipboardStore / 1 Badge
```

`MCDetect` 内部构成（空闲期）：
- `Burst ignored (not host, n=2, channel=adjacent)` × 18
- `watch list 已更新（20~32 个）` 多次
- `811 到达计数（60s n=…）` 周期性

`811 到达计数` 空闲期序列（n = 每 60 秒到达数）：

```
17:24:30 n=29  → 17:25:58 n=33 → 17:27:16 n=13 → 17:28:46 n=18
17:30:09 n=13  → 17:31:29 n=1  → 17:33:07 n=4  → 17:34:10 n=6
17:35:27 n=2  → 17:36:30 n=4  → 17:37:39 n=15 → 17:38:41 n=9
```

**判读**：
1. 空闲期事件流**并未归零**，速率在 **1–33 次/分钟**波动，与 §1.3 的偶发突发一一对应 → **这就是那 2.28 mW 突发的来源**。
2. 对照 ENERGY-E 修复前（35 次/分钟 + watch list 360 只增不减），当前 watch list 在 **10–32** 之间波动（有出局），TTL/上限修复**有效**。
3. 但**事件流本身是常驻的**（`811` 枯水期仍有 1–2 次/分钟）。这是 MC 检测的机制要求（`WindowServerEvents.swift:13-18` 注释：必须 opt-in 至少一窗，事件流才流动），**属必要成本**，不是缺陷。

---

## 4. 生命周期审计矩阵（"装上了有没有卸"）

| 来源 | 安装路径 | 卸载路径 | 是否可能残留 |
|---|---|---|---|
| `HighlightOverlayManager` | `AppDelegate.swift:353`（MC 激活 `onMissionControlActivated`） | `:460`（`onDismissProbeStillActive`）、`:468-471`（`endSession` + `eventTapManager.uninstall()`） | **否**——MC 全部失活入口（0.6s 单发复检 `MissionControlDetector:770-794`、看门狗 `:174-181`、AXExposeExit `:525-527`、dismissViaEscape `:406-410`、activeSpaceDidChange `:621-624`、startDetection `:815-822`、performCheck `:961`）**均收口到 `deactivateMissionControl()`** |
| `WindowHoverTracker` | `AppDelegate.swift:352`（MC 激活） | `:380`（失活）、`:183`/`:264`/`:470`（其他） | 否（`isTracking` 幂等守卫） |
| `KeyboardInterceptor` | `AppDelegate.swift`（MC 激活） | `:468-471` | 否 |
| `EdgeDockCoordinator` monitor | `install()`（`EdgeDockCoordinator.swift:200`） | 需 MC 失活后重装（运行时成员观察：`:200` 在失活后立即重装） | **是（但掩码不含 mouseMoved，不解释本问题）**——R1 精神可复核 |
| `EventTapManager` 统一 tap | `install()`（`AppDelegate.swift:312-317`） | `uninstall()`（`:185`/`:266`/`:471`） | 否（日志实测） |

---

## 5. 发现的两个真问题

### 5.1 真问题 A：`EventTapManager.swift:199` 守卫是死代码（证实）

```swift
// :176 注释声称「重建后只剩 MC 会话 tap（mask=0x402）」
if combinedMask() == 0x402, let keep = shouldKeepTapProvider, !keep() {
  Logger.info("... 跳过重建")
```

**算术证实**：实际日志 `unified tap installed (mask=0xc22, handlers=3, options=defaultTap)`。

```
0xc22 = 0x402 | 0x20 | 0x800
         ↑       ↑      ↑
    leftMouseDown keyDown | mouseMoved(bit5) keyUp(bit11)
```

`combinedMask()` 在 MC 会话期至少含 `HighlightOverlayManager` 的 mouseMoved（0x20）与 `keyUp`（0x800）→ **整值永不等于 0x402** → 该守卫**从未生效**。

**影响**：当前未造成实际残留（handlers 清空后走 `destroyTap()` 正常拆），但 MC-R2「不重建空转 tap」的设计意图实际落空 → **将来若有人依赖它防重复重建，会失效**。

**建议**（不改，仅记录）：判据改为语义化——「不含任何 `needsDefaultTap` handler」或「handlers 集合为空」，而非比较掩码整值。

### 5.2 真问题 B：MC-R3 watch list 出局机制（已修，记录教训）

- 引入：`6d43663`（MC-R3，2026-09-27），为修「高 churn 应用下 MC 打不开」，让空闲期窗口创建事件也登记监听名单，设计假设「有界、功耗仍为 0」。
- 失控：prune 只剔「查询失败」的 wid，而 `SLSGetWindowLevel` 对**死 wid 也返回 success** → prune 形同虚设 → 328→360 只增不减、811 达 35 次/分钟 → **用户报修的「打字/触控板功耗回归」真凶**。
- 已修：v7.5（45s TTL + 上限 64，`e837c5f` 已含），本报告 §3 实测 watch list 已回到 10–32 有界波动。
- **教训**：「有界」假设必须配**可验收的出局指标**（本次已有：`811 到达计数`、`watch list N 个` 两类日志）。

### 5.3 次级脆弱点（考古角色 C 提出）

`KeyboardInterceptor` 的 ⌘W/⌘Q `.consume` 依赖 `HighlightOverlayManager.needsDefaultTap = true` 使**同一 tap 组**为 active 才能消费事件——即「靠别人的副作用正确」。`文档/能耗调研/04` R-6 已建议补**显式声明**。**当前行为正确，但属隐性耦合**。

---

## 6. 对用户报修数值的判定

| 数值 | 最强解释 | 判定 |
|---|---|---|
| **0.5–0.9**（任意窗口滑动） | 菜单栏状态项窗口被 WindowServer 投递 mouseMoved（栈级证实：`routeMouseMovedEvent → NSStatusBarWindow sendEvent: → _NSTrackingAreaAKManager _mouseMoved:`）；任何菜单栏 App 固有 | 机制**证实**，数值**未复现** |
| **3.1**（Dock 栏滑动） | Dock 自身活跃 → 事件流放大 → 本进程被连带唤醒（M2 已证伪，暂无直接证据） | **证据不足·未定论** |

---

## 7. 证据不足与待执行项

1. **数值复现**：需用户在场，滑鼠标时跑 `sample 78381 3 -file /tmp/power-user.txt` 与三态 `top` 对照（命令由角色 B 给出）。
2. **受控注入实验**：`/tmp/powerprobe/inject2.swift` 已就绪（中部 vs Dock 区），待用户在场执行——**这是唯一能定量区分 0.5–0.9 与 3.1 的本地手段**。
3. **`powermetrics` 系统级能量**：需 root，未执行（不代用户提权）。
4. **`ClipboardMonitor` 0.5s 轮询与 EdgeDock positionPollingTimer 的空闲行为**：本轮未逐条实证（探针未捕获其唤醒特征），标注证据不足。

---

## 8. 修复建议（**只建议，本轮不改任何代码**）

| 优先级 | 项 | 建议 | 风险 |
|---|---|---|---|
| P2 | 5.1 死代码守卫 | 改语义化判据（不含 defaultTap handler / handlers 为空） | 低；需回归「MC 退出后不重建空转 tap」 |
| P2 | 5.3 隐式耦合 | 为 `KeyboardInterceptor` 补**显式** `needsDefaultTap` 声明，去掉「靠副作用」 | 低；需回归 ⌘W/⌘Q 仍能消费 |
| P3 | 5.2 已有教训 | 维持 45s TTL + 上限 64，并把 `811 到达计数` / `watch list N` 纳入常驻可观测指标 | 无 |
| 待定 | 用户报的 3.1 | **先取证再决定**（§7.1/§7.2），不建议凭猜测改动 | — |

**不建议**（考古已证伪为不必要的改动）：删除宽高比兜底、给鼠标移动方向加新监听、把 click 改为 listenOnly（机制上不可行）。

---

*本文与 `POWER-1-运行时取证.md`、`POWER-1-设计缘由考古.md` 共同构成 POWER-1 完整排查结论；三份报告均在只读前提下完成，未改动任何产品代码。*
