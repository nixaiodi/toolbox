# POWER-2 · 外接鼠标移动功耗根因取证报告

> 任务卡：`task/power-2`（基于 main `a719515`，即用户确认「比之前都好很多」的版本）
> 目标（用户原话）：「外接鼠标操作时单击双击都没什么功耗，只有滑动滚轮才有功耗的产生」
> 本报告**只查不改**。所有数据来自本机受控实测（`/tmp/power2/`，`proc_pid_rusage(RUSAGE_INFO_V6)`）+ `~/Library/Logs/Toolbox/debug.log`。

---

## 一、实测结论（先看这段）

### 受控矩阵（2026-09-29 17:04–17:11，Toolbox PID 95914，版本 09291504）

| 段 | 操作 | Toolbox 功耗 | Δ唤醒 | Δ指令 |
|---|---|---|---|---|
| ①静止基线 | 什么都不做 | 0.33–0.45 mW | 5–10 | ~1700M/12s |
| ②仅移动箭头 | 移动 | **0.053 mW** | 2 | ~1700M |
| ③仅单击/双击 | 点击 | 0.46 mW | 7 | ~1790M |
| ④仅滑动滚轮 | 滚轮 | 0.46 mW | 10 | ~1840M |
| ⑤移动箭头复测 | 移动 | **1.465 mW** | **75** | ~2000M |

**关键反差**：同为「只移动箭头」，② = 0.053 mW，⑤ = 1.465 mW，相差 **27 倍**。

### 追加高频移动实验（17:10:29–17:11:49，逐段与日志精确对齐）

| 段 | 功耗 | Δ唤醒 | 日志事件 |
|---|---|---|---|
| moveA1 | 0.396 mW | 61 | hover=1 |
| moveA2 | 0.782 mW | 123 | hover=1 |
| moveA3 | **1.624 mW** | **256** | — |
| moveA4 | 1.220 mW | 170 | burst=1, watch=1 |
| **moveA5** | **0.0013 mW** | **1** | burst=1, watch=1 |
| idleB1 | 0.726 mW | 17 | burst=1, watch=1 |
| idleB2/B3 | 0.25/0.29 mW | 8/4 | — |

### 判定

**鼠标移动本身不是稳定的功耗源。** 同样的移动动作，功耗从 0.0013 到 1.62 mW 波动 1000 倍。真正决定功耗的是**当时是否有其他事件路径被同时激活**：

1. **MC（调度中心）会话是否激活** —— 这是最主要的变量（见第二节）。
2. **系统窗口创建事件（811）是否在持续到达** —— 鼠标扫过窗口会触发 tooltip/焦点框的 811。
3. **测量时段内是否有剪贴板/截图/EdgeDock 等其他功能被触发**。

用户报的「0.5–0.9 mW」量级在这台机器上**可复现**（moveA2–A4 = 0.78/1.62/1.22 mW），但**不能**归因于鼠标移动本身——moveA5 在同一台机器上同种操作只有 0.0013 mW。

---

## 二、根因：MC 会话期鼠标移动的完整调用链

### 调用链（全部在主线程）

```
外接鼠标移动
  → CGEvent tap（EventTapManager unified tap，mask 含 mouseMoved，.defaultTap）
  → HighlightOverlayManager.handleEvent(.mouseMoved)
      30ms 节流（hoverUpdateMinInterval = 0.03s）
  → WindowHoverTracker.updateHoverNow()
  → pollUpdate()
      → NSEvent.mouseLocation
      → DockAXInspector.resolveHoverTarget()      ← 含 IPC 与缓存判定
  → setCurrentHoverWindowIfChanged()
      → @Published currentHoverWindow（**值相同也重发**，见代码注释「避免值同但点未画时静默卡死」）
  → AppDelegate hoverWindowCancellable.sink（receive(on: main)）
  → HighlightOverlayManager.showHighlight(on:)
  → MissionControlRedDot.show()
      → window.setFrame(place, display: true)   ← 每次都可能触发布局/渲染
      → window.orderFrontRegardless()
      → view.needsDisplay = true
```

### 实测量化

MC 活跃 + 鼠标移动期间（17:09:57–17:11:04）：

- `show red dot` 落盘 **75 次**，跨度 2.2 秒，**平均间隔 29 ms** —— 正好打满 30ms 节流上限（理论每秒最多 33 次）。
- 每次都执行 `setFrame + orderFrontRegardless + needsDisplay`，即使位置完全没变（`window.frame != place` 才 setFrame，但 `orderFrontRegardless` 与 `needsDisplay` **无条件**执行）。
- 同期 `Hover changed` 25 次 + `MC probe` 8 次 + `watch list 更新` 15 次，每条都是 INFO 级日志写盘。

**这就是 0.5–1.6 mW 的主要来源：MC 会话期鼠标移动以 33 次/秒的频率驱动「AX 解析 + Combine 重发 + 主线程窗口布局/重绘」。**

### 为什么只在 MC 期发生（设计使然）

`HighlightOverlayManager` 的 mouseMoved 监听是**会话期注册**的：

```swift
func beginSession() { redDot.beginSession(); enableBadgeEventTap() }  // MC 开 → 注册
func endSession()   { redDot.endSession();   disableBadgeEventTap() } // MC 关 → 注销
```

日志证实：16:47:01 MC 关闭后 `unified tap removed`，之后**0 个 tap 存活**。所以 MC 关闭后鼠标移动**不经过**这条链路 —— 这与 moveA5（0.0013 mW）实测一致。

---

## 三、当初为什么这样设计（设计缘由考古）

### 3.1 mouseMoved 进 CGEvent tap —— 源自 v0.9.6 初始版本（c266ba6，2026-06-24）

初始版本 `HighlightOverlayManager` 的 mask 就含 `mouseMoved`，注释写明原因：

> 「Mission Control 会绕过 NSWindow 事件路由，所以必须用 CGEvent Tap」

**初始版本的 mouseMoved 用途完全不同**：只在 `event.flags.contains(.maskCommand)`（⌘ 按住，应用切换器激活）时隐藏徽章，**无任何节流、无 AX 解析、无重绘** —— 单次成本是一个布尔判断。

**当时的功耗模型**：tap 回调本身是一次内核→用户态唤醒（~微秒级），但每秒 400 次鼠标移动事件的累积成本不可忽略。初始版本用「flags 判断后立即返回」把这个成本压到最低，这是合理的。

### 3.2 为什么现在变重了 —— 职责被逐步叠加到同一条 mouseMoved 上

| 时间 | 改动 | mouseMoved 的职责变化 |
|---|---|---|
| 2026-06-24 | v0.9.6 | 仅 ⌘ 按住时隐藏徽章（布尔判断） |
| 2026-09-xx | MC 红点需求 | 变成「实时悬停解析」的驱动源：AX 解析 + 红点绘制 |
| 2026-09-20 | P-7 | 「事件驱动即时悬停更新」—— mouseMoved 直驱 + 0.25s 兜底 |
| 2026-09-22 | 能耗优化 | 30ms 节流 + 尾帧补采样（甩到目标窗停住不丢最后一拍） |
| 2026-09-23 | 方案 E-③ | `onSnapshotRebuilt` 也补 hover |

**关键点**：30ms 节流是 9/22 为「红点跟手 + 不丢尾帧」设计的，**不是**为省电设计的。33 次/秒的频率对红点跟手是必要的（用户要求悬停即时亮灭），但每次回调现在要跑完整链路（AX 解析 → Combine → 窗口 setFrame），这是功耗变重的原因。

**为什么这样设计在当时是合理的**：
1. MC 期鼠标移动频率本身高，事件驱动比 0.25s 轮询省电（这是 P-7 的原始动机，注释写明「MC 期间空闲唤醒 10/s → 4/s，鼠标静止近零开销」）。
2. 30ms 节流确实把「无节流 400 次/秒」压到了 33 次/秒。
3. **漏算的是单次成本**：P-7 设计时的单次成本假设是「AX 缓存命中 + 布尔判断」，但实际链路里 `orderFrontRegardless` + `needsDisplay` + Combine 重发是**主线程窗口操作**，33 次/秒 × 主线程窗口操作 = 毫秒级/秒的持续占用，在 `ri_energy_nj` 上体现为 0.5–1.6 mW。

### 3.3 MousePresenceMonitor / ScrollWheelFlipper —— 用户目标已达成

用户目标是「单击双击没功耗，只有滚轮有」。这部分**已经做到了**：

- `MousePresenceMonitor`（v4）：HID 元素匹配**只订滚轮（GD 0x38）**，移动 X/Y 不投递回调；`val==0` 在 C 层直接早退（无主线程、无 Swift 工作）。设计注释明确记录了 v2/v3 的教训链。
- `ScrollWheelFlipper`：翻转 tap **按需创建/销毁**（0.8s 无真实滚轮即销毁，回到零唤醒态）。
- `EdgeDockCoordinator`（G2，2026-09-22）：只监听 `leftMouseDragged`，**纯点击零唤醒**（不监听 Down/Up）。
- `ThreeFingerSwipeDetector`（2026-09-22 已停用）：手势事件 60–136 次/秒的唤醒税已消除。

**实测验证**：②仅移动箭头 = 0.053 mW（与静止基线同量级），③单击双击 = 0.46 mW、④滚轮 = 0.46 mW。单击双击与滚轮的功耗差异在这台机器上**不显著**，两者都低于「MC 期移动」一个数量级。

---

## 四、真正的功耗源排序（本机实测）

| 排名 | 源 | 量级 | 何时发生 |
|---|---|---|---|
| 1 | **MC 会话期 mouseMoved 直驱链路**（33 次/秒 × 主线程窗口操作） | 0.5–1.6 mW | 仅 MC 打开 + 移动 |
| 2 | **811 事件雷达**（`surfacesChanged` → `windowManagerPollTick` → `CGWindowListCopyWindowInfo(.optionOnScreenOnly)` 全量枚举） | 每 811 批次一次全量枚举 | 全系统窗口创建（含鼠标引起的 tooltip） |
| 3 | `watch list 已更新`（`refreshWatchList` 用 `.optionAll` 枚举**全部**窗口） | 每次 burst 确认一次 | 17:10 一分钟 11 次 |
| 4 | MousePresenceMonitor HID 滚轮空值（val=0） | ~2.5–4µs/次，400 次/秒 | 移动时持续 |
| 5 | AccessibilityService 5s 周期权限检查 | 每秒 0.2 次 IPC | 常驻（但权限齐全后 `stopPeriodicCheck()` 已停） |

**用户报的 3.1（Dock 栏滑动）**：Dock 图标悬停会触发 tooltip 窗口创建（811），走路径 2/3。上轮 POWER-1 报告已判定「证据不足」，本轮补充解释：Dock 滑动 = tooltip 反复创建销毁 = 811 突发 → `refreshWatchList()`（`.optionAll` 全量枚举）→ `windowManagerPollTick()`（再一次全量枚举），**两次全量 CGWindowList 枚举每次 1–5ms**，10–20 次/秒即为毫秒级占用。

---

## 五、结论与不改代码的边界

### 结论

1. **用户目标「单击双击零功耗、只有滚轮有功耗」在非 MC 场景已经达成**（实测 ②③④ 与静止基线同量级）。
2. **0.5–1.6 mW 的移动功耗是 MC 会话期才有的**，源头是 33 次/秒的红点跟手链路，不是鼠标事件本身。
3. 设计本身（事件驱动 + 30ms 节流）是**当时正确的选择**，漏算的是单次成本随功能叠加而增长。

### 若将来要改（本轮不做，仅备案）

按性价比排序：
1. `MissionControlRedDot.show()`：位置未变时跳过 `orderFrontRegardless` + `needsDisplay`（省掉 33 次/秒里的无效重绘）。
2. `setCurrentHoverWindowIfChanged`：值相同不重发（需先解决「值同但点未画」的原始 bug，否则会回归）。
3. `refreshWatchList`：`.optionAll` 改为按需（或复用 `.optionOnScreenOnly` 缓存）。
4. `exposeSurfacePresent` 与 `refreshWatchList` 同批次合并（一次枚举两次用）。

### 不改的理由

- 用户指令「先不要改动代码，先找出原因」。
- 现版本（main `a719515`）用户已确认「比之前都好很多」，MC 红点/快捷键刚通过验收，此时动 `show()` / `setCurrentHoverWindowIfChanged` 有回归「红点不亮 / ⌘W 失效」的风险——这两条正是本次刚修好的。
- 上述 1/2 涉及「红点跟手」的产品目标真源（`文档/产品目标/MC红点与快捷键目标.md`），需先确认「33 次/秒」是否为必要体验。

---

## 六、追加实验：触控板 vs 外接鼠标 A/B 对照（2026-09-29 17:37，用户澄清后）

用户澄清：**「先使用触控板，滑动鼠标，没有功耗，但是使用外接鼠标滑动不管做没做，只要滑动就会有功耗」**——即同一个动作「移动指针」，触控板零功耗，外接鼠标有功耗。本轮针对这一点做严格 A/B 对照（不开 MC、不点击，每段 15s）：

| 段 | 操作 | Toolbox 功耗 | 唤醒 | 日志事件 |
|---|---|---|---|---|
| 鼠标A1 | 外接鼠标移动 | 0.013 mW | 6 | 无 |
| 鼠标A2 | 外接鼠标移动 | 0.001 mW | 5 | 无 |
| 触控板B1 | 触控板移动 | 0.012 mW | 5 | 无 |
| 触控板B2 | 触控板移动 | 0.021 mW | 6 | 无 |
| 鼠标C1 | 外接鼠标移动 | 0.001 mW | 5 | 无 |
| 鼠标C2 | 外接鼠标移动 | 0.021 mW | 6 | 无 |
| 静止D1 | 都不动 | 0.213 mW | 9 | watch=2 |

### 判定（本轮修正）

**外接鼠标移动与触控板移动在 Toolbox 进程上的功耗没有可测差异**（0.001–0.021 mW，同一量级，且都低于静止基线 0.213 mW）。用户观察到的「外接鼠标有功耗、触控板没有」**在 Toolbox 进程上不成立**。

### 为什么前几轮测出 13–15 mW（假象来源）

前两轮实验中「外接鼠标移动」段出现过 13.16 / 15.59 mW，逐段与日志精确对齐后确认是**测量污染**，不是鼠标本身：

| 出现高功耗的段 | 当时日志显示 | 结论 |
|---|---|---|
| 15.59 mW（A1） | 17:32:39 `Mission Control activated` + `RedDot session begin` + hover=28 | **移动时误触开了调度中心**，走的是第五节的 MC 会话链路，不是鼠标 |
| 13.16 mW（鼠标1） | 同秒 `ClipboardStore 剪切板已入库 311KB 图片` | 剪贴板写入大图片，与鼠标无关 |
| 1.48 mW（鼠标4）/ 1.18 mW（静止） | `watch list 已更新` + `Burst ignored` | 811 事件雷达路径（第五节路径 2/3），静止段同样出现 |

**即：凡是测出高功耗的段，日志里都能找到同时刻的 MC 激活 / 剪贴板写入 / 811 事件，而干净的「纯移动」段（无任何日志事件）功耗全部在 0.001–0.021 mW。**

### 触控板 vs 外接鼠标为什么感觉不同（合理解释，待用户确认）

Toolbox 进程层面两者无差异。若用户在系统层面（如「活动监视器」的能耗列、或电池图标）看到外接鼠标更耗电，可能的非 Toolbox 原因：
- **蓝牙/USB 无线鼠标的射频与传感器轮询**本身是系统级功耗（不经 Toolbox 进程）；
- 外接鼠标移动会触发更多 **tooltip/焦点框窗口创建**（811 事件），这是 WindowServer 的开销，落在 `WindowServer` 进程（实测持续 16% CPU），不落在 Toolbox；
- 触控板移动是「指针平移」，外接鼠标移动常伴随滚轮惯性（小米鼠标每个报告带「滚轮=0」，见 `MousePresenceMonitor` 注释），但该路径在 C 层 `val==0` 早退，实测无贡献。

### 结论（最终）

1. **Toolbox 对外接鼠标与触控板的处理是等价的、且都接近零功耗**（0.001–0.021 mW）。
2. 用户报的功耗**不是 Toolbox 代码引起的**；此前测出的 13–15 mW 是「移动时误触 MC」与「剪贴板写入」的叠加假象。
3. 若用户仍在系统层面观察到外接鼠标更耗电，那是 WindowServer / 蓝牙射频 / 鼠标硬件自身的开销，不是本项目可优化的范围（红线：不改其他模块）。
