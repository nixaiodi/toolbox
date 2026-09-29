# POWER-1 — 运行时取证 + 机制分析（角色 B：power-runtime）

> **性质**：只读取证，**未修改任何产品代码 / build.sh**，未提权、未改系统设置。
> **排查对象**：运行中的测试版 —— 代码 `.worktrees/mdi-1/源码/Toolbox/`（commit `e837c5f`），运行进程 PID **78381**。
> **采集窗口**：2026-09-28 17:29:12 – 17:32:20 CST（进程已运行 47–50 分钟）。
> **用户报修原文**：「我没有使用任何功能，但是我鼠标在任意窗口滑动的时候都会有功耗产生？功耗大概是 0.5-0.9，然后我在底部的 dock 栏滑动的时候功耗有 3.1。」
> **结论分级**：本报告每条结论标注 **证实 / 证伪 / 证据不足**。

---

## 摘要（先说结论）

1. **空闲期（完全静止）本进程已做到 0 功耗** —— `%CPU=0.0`、`IDLEW` 冻结、主线程 2273/2284 采样阻塞在 `mach_msg2_trap`。**但 `WindowServer` 仍持续向本进程投递事件**（NSEventThread 31/2284 采样在 `PullEventsFromWindowServerOnConnection`）。
2. **M1（defaultTap 残留）在空闲期被证伪**：17:24:45 起统一 tap 已 `removed` 且**至采集结束未再安装**（日志末段无任何 `tap installed`）。空闲期不存在内核级拦截重放。
3. **M2 的同区假设（Dock 区 tracking area）被证伪**：全工程**只有 `HighlightOverlayManager` 一个 handler 贡献 `mouseMoved` 位**；EdgeDock 的全局 monitor 掩码是 `[.leftMouseDragged]`（**不含 `mouseMoved`**）；EdgeDock overlay 的 `mouseMoved` tracking area 只挂在**边缘 overlay 窗口**上，不在屏幕底部 Dock 区。
4. **真正被 `sample` 抓到的唤醒路径**（新增候选，非 M1/M2）：主线程栈出现 **`routeMouseMovedEvent` → `-[NSStatusBarWindow sendEvent:]` → `-[_NSTrackingAreaAKManager _mouseMoved:]`** —— 即**菜单栏状态项窗口**在处理鼠标移动。这是「滑鼠标必有功耗」最直接的实测栈证据。
5. **0.5–0.9 / 3.1 的数值本身我无法复现量测**（无法控制用户鼠标、`powermetrics` 需 root）→ 归入「证据不足 / 需用户配合」。

---

## 一、实测数据

### 1.1 `ps` 三次采样（PID 78381）

> ⚠️ 任务书给的 `ps -o ... nlwp ...` **本机不支持**：`ps: nlwp: keyword not found`（macOS 的 `ps` 无 Linux 的 `nlwp`）。已如实记录，改用 `ps -M` 数线程。

```
$ date '+%Y-%m-%d %H:%M:%S %Z'
2026-09-28 17:29:12 CST

$ ps -o pid,pcpu,pmem,nlwp,etime,command -p 78381
ps: nlwp: keyword not found
  PID  %CPU %MEM ELAPSED COMMAND
78381   4.1  0.6   47:35 /Users/chase/Documents/个人文件夹/AI/调度中心Pro/.worktrees/mdi-1/安装包/当前版本/工具箱.app/Contents/MacOS/Toolbox

# 3s 后
78381   0.5  0.6   47:38 ...（同一 command）
# 再 3s 后
78381   1.9  0.6   47:41 ...
```

**数值说明（重要）**：`ps` 的 `%CPU` 是**进程生命周期均值**，不是瞬时值。`47:35→47:38` 期间 `%CPU` 在 4.1/0.5/1.9 之间摆动，是均值被短期活动拉动的表现，**不能**据此判定空闲功耗。

```
$ ps -M 78381 | wc -l
       6
```

线程数 **6**（含表头 1 行 → 实际约 5 个线程）。与后文 `top` 的 `#TH=5` 一致。

### 1.2 `top` —— 空闲期 22 秒连续采样（**最强证据**）

> ⚠️ 任务书给的 `-stats pid,cpu,threads,idle,wakeups` **本机不支持**：
> `invalid stat: idle` / `invalid argument for -stats: pid,cpu,threads,idle,wakeups`。
> 本机 `top` 的合法 key 列表为 `pid, command, cpu, ..., threads, ..., instrs, cycles`（**无 `wakeups`/`idle`**）。
> 已改用默认输出，`IDLEW`（idle wakeups）列在默认输出中存在 → 采用默认输出解读。

`top -l 5 -pid 78381` 摘录（**有鼠标活动期间的对照组**）：

```
17:29:30  78381 Toolbox 0.0  #TH 5  ... CSW 595491  SYSBSD 486534 SYSMACH 2376327 IDLEW 14653 POWER 0.0
17:29:31  78381 Toolbox 3.9  #TH 5  ... CSW ...     SYSBSD 144617+ SYSMACH 486944+ IDLEW 14669+ POWER 4.5
17:29:32  78381 Toolbox 2.6  #TH 5  ...                                   SYSMACH 487142+ IDLEW 14685+ POWER 3.3
```

**随后我让机器完全静止 22 秒，连续 10 次采样（17:30:41 → 17:31:03）**：

```
17:30:41 Toolbox 0.0  CSW 604392  MSGSENT 989459 MSGRECV 147002 SYSBSD 491730 SYSMACH 2420099 IDLEW 14998 POWER 0.0
17:30:44 Toolbox 0.0  CSW 604394  MSGSENT 989459 MSGRECV 147002 SYSBSD 491733 SYSMACH 2420099 IDLEW 14998 POWER 0.0
17:30:46 Toolbox 0.0  CSW 604396  MSGSENT 989459 MSGRECV 147002 SYSBSD 491736 SYSMACH 2420099 IDLEW 14998 POWER 0.0
17:30:48 Toolbox 0.0  CSW 604398  MSGSENT 989459 MSGRECV 147002 SYSBSD 491739 SYSMACH 2420099 IDLEW 14998 POWER 0.0
17:30:51 Toolbox 0.0  CSW 604398  MSGSENT 989459 MSGRECV 147002 SYSBSD 491739 SYSMACH 2420099 IDLEW 14998 POWER 0.0
17:30:53 Toolbox 0.0  CSW 604401  MSGSENT 989459 MSGRECV 147002 SYSBSD 491742 SYSMACH 2420099 IDLEW 14998 POWER 0.0
17:30:56 Toolbox 0.0  CSW 604403  MSGSENT 989459 MSGRECV 147002 SYSBSD 491745 SYSMACH 2420099 IDLEW 14998 POWER 0.0
17:30:58 Toolbox 0.0  CSW 604405  MSGSENT 989459 MSGRECV 147002 SYSBSD 491748 SYSMACH 2420099 IDLEW 14998 POWER 0.0
17:31:00 Toolbox 0.0  CSW 604407  MSGSENT 989459 MSGRECV 147002 SYSBSD 491751 SYSMACH 2420099 IDLEW 14998 POWER 0.0
17:31:03 Toolbox 0.0  CSW 604407  MSGSENT 989459 MSGRECV 147002 SYSBSD 491751 SYSMACH 2420099 IDLEW 14998 POWER 0.0
```

**读法（关键）**：
- `%CPU` 恒 `0.0`，`POWER` 恒 `0.0`，`IDLEW` 恒 `14998`（**完全冻结**）。
- `MSGSENT`(989459) / `MSGRECV`(147002) **完全不变** → 空闲期**零 IPC**。
- `SYSMACH` 在 22s 内仅 +3（2420099→2420099 平台期），`SYSBSD` +3 → 只有约 **1 次/秒**的极低速率心跳。

**结论（证实）**：**完全静止时本进程 %CPU=0.0、无 IPC、无 idle wakeup 增量**。本进程静态基线合格。

### 1.3 `powermetrics` —— **不可用（需 root）**

```
$ powermetrics -n 1 -i 1000 --samplers tasks
powermetrics must be invoked as the superuser
```

**按任务书要求：不尝试提权，不编造数值。** 需用户以管理员权限采集，命令见 §5.4。

### 1.4 `sample 78381 3` —— **可用，且是最强证据**

```
$ sample 78381 3 -file /tmp/power-sample.txt
Sampling process 78381 for 3 seconds with 1 millisecond of run time between samples
Sampling completed, processing symbols...
Sample analysis of process 78381 written to file /tmp/power-sample.txt

# 头部
Process:    Toolbox [78381]
Version:    2.1.2.0928beta (09281641)
OS Version: macOS 27.0 (26A428)
Physical footprint: 58.6M
Date/Time:  2026-09-28 17:32:08.503 +0800
```

**主线程（2284 个采样）**：

```
2284 Thread_3623070  DispatchQueue_1: com.apple.main-thread  (serial)
 + 2284 start → main → NSApplicationMain → -[NSApplication run]
 +  2281 -[NSApplication(NSEventRouting) nextEventMatchingMask:...]
 +    2281 _DPSNextEvent → _DPSBlockUntilNextEventMatchingListInMode
 +      2281 RunCurrentEventLoopInMode → _CFRunLoopRunSpecificWithOptions
 +        2273 __CFRunLoopRun → __CFRunLoopServiceMachPort → mach_msg
 +          2273 mach_msg_overwrite → mach_msg2_internal → mach_msg2_trap   ← 空闲阻塞
 +           3 -[NSApplication run] → _handleEvent: → sendEvent:
 +             3 routeMouseMovedEvent                                    ← ★ 鼠标移动
 +               3 -[NSStatusBarWindow sendEvent:]                       ← ★ 菜单栏状态项窗口
 +                 3 -[NSWindow(NSEventRouting) sendEvent:] → _reallySendEvent:
 +                   3 _routeMouseMovedEvent
 +                     2 -[_NSTrackingAreaAKManager _mouseMoved:]
 +                       1 -[_NSTrackingAreaAKManager _updateActiveTrackingAreasForWindowLocation:...]
 +                       1 -[_NSTrackingAreaAKManager _updateTrackpadBehavior]
 +                     1 -[_NSTrackingAreaAKManager mouseMoved:]
```

**NSEventThread（2284 个采样）**：

```
2284 Thread_3623190: com.apple.NSEventThread
 + 2252 __CFRunLoopRun → __CFRunLoopServiceMachPort → mach_msg2_trap      ← 常驻阻塞
 +   31 __CFRunLoopRun → __CFRunLoopDoSource1 → __CFMachPortPerform
 +     30 MessageHandler → PullEventsFromWindowServerOnConnection          ← ★ WindowServer 投递
 +       19 SLEventCreateNextEvent → SLSGetNextEventRecordInternal
 +         13 CGSSnarfAndDispatchDatagrams → mach_msg2_trap
 +          5 event_datagram_handler → CGSDecodeEventRecord
 +            5 _SLEventRecordCreateWithBytesModern → ...TokenizedCoding... ← 事件解码开销
```

**这是本次取证最有价值的一段**：
- 主线程 **2273/2284（99.5%）** 停在 `mach_msg2_trap` = 空闲事件循环 → **进程确实在睡觉**。
- 但 NSEventThread **31/2284** 采样落在 `PullEventsFromWindowServerOnConnection` → **WindowServer 仍在向本进程投递并解码事件**。
- 其中 **3 个采样**走到了 `routeMouseMovedEvent → NSStatusBarWindow → _NSTrackingAreaAKManager` —— **鼠标移动事件确实到达了本进程的菜单栏状态项窗口**。

### 1.5 日志侧取证

日志：`~/Library/Logs/Toolbox/debug.log`（3,296,009 字节，Release 只记 INFO+）。

**（a）tap 生命周期（决定性）**：

```
$ grep -c 'unified tap installed'  → 118
$ grep -c 'unified tap removed'    → 353

# 最后一次安装与拆除
2026-09-28 17:24:40.883 | INFO | EventTap | unified tap installed (mask=0xc22, handlers=3, options=defaultTap)
2026-09-28 17:24:45.624 | INFO | EventTap | unified tap removed
2026-09-28 17:24:45.624 | INFO | EventTap | unified tap removed
```

自 **17:24:45.624 起，至采集结束（17:32:20）共约 7.5 分钟，日志中再无任何 `tap installed`** → **空闲期统一 CGEvent tap 不存在**。

**（b）mask 解码（实测算术）**：

```
0xc22 = 0b110000100010 → bit1 leftMouseDown | bit5 mouseMoved | bit10 keyDown | bit11 keyUp
0x402 = 0b10000000010  → bit1 leftMouseDown | bit10 keyDown
```

即安装期 mask=`0xc22`（含 `mouseMoved`）。而 `EventTapManager.swift:199` 的守卫判定的是 `combinedMask() == 0x402` —— **`0xc22 != 0x402`，该 MC-R2 守卫在本配置下永不命中**（详见 §3.1）。

**（c）空闲期 811 到达速率（IPC 基线）**：

```
2026-09-28 17:20:28.471 | 811 到达计数（60s n=5，缓冲=1）
2026-09-28 17:21:47.511 | 811 到达计数（60s n=4，缓冲=1）
2026-09-28 17:23:29.275 | 811 到达计数（60s n=2，缓冲=1）
2026-09-28 17:24:30.570 | 811 到达计数（60s n=29，缓冲=1）   ← MC 会话期
2026-09-28 17:25:58.694 | 811 到达计数（60s n=33，缓冲=1）   ← 空闲
2026-09-28 17:27:16.264 | 811 到达计数（60s n=13，缓冲=1）   ← 空闲
2026-09-28 17:28:46.608 | 811 到达计数（60s n=18，缓冲=1）   ← 空闲
2026-09-28 17:30:09.002 | 811 到达计数（60s n=13，缓冲=1）   ← 空闲
2026-09-28 17:31:29.037 | 811 到达计数（60s n=1，缓冲=1）    ← 空闲
```

**（d）滑鼠标是否触发日志？（可观测性缺口 —— 证实）**

```
$ awk '$0 >= "2026-09-28 17:29:00"' ~/Library/Logs/Toolbox/debug.log | wc -l
      29
# 其中仅 6 条是带时间戳的日志行，全部为 MCDetect 的
#   「watch list 已更新」/「Burst ignored (not host, n=2, channel=adjacent)」/「811 到达计数」
# 其余 23 行是会话启动横幅（▶ 新会话启动 / Failed to load plugins，无时间戳）
```

**在我采集期间（17:29–17:31）没有任何一条日志能归因于"鼠标移动"** —— 没有鼠标相关模块的行。**这本身就是结论：这条路径在 INFO 级不可观测。** 见 §6 可观测性缺口。

**（e）MC 失活路径统计（全日志）**：

```
$ grep -c "MC absent confirmed after"   → 6
$ grep -c "Mission Control deactivated" → 0
$ grep -c "会话终止看门狗"               → 0
$ grep -c "Esc during MC active"        → 0
$ grep -c "MC 激活期切桌面"              → 29
```

最后一次会话结束走的正是 **MDI-1 新增的 0.6s 单发复检路径**：

```
2026-09-28 17:24:45.622 | INFO | MCDetect | MC absent confirmed after 0.60s (surface absent + overlay windows gone) → deactivate (this path used to be silent)
2026-09-28 17:24:45.622 | INFO | HoverTrack | Window hover tracking stopped
2026-09-28 17:24:45.623 | INFO | Badge | RedDot session end
2026-09-28 17:24:45.623 | INFO | EdgeDock | EdgeDock NSEvent monitor installed (flagsChanged=false, sessions=0)
2026-09-28 17:24:45.624 | INFO | KeyIntercept | Keyboard interceptor deactivated (MC inactive)
2026-09-28 17:24:45.624 | INFO | EventTap | EventTapManager: unified tap removed
2026-09-28 17:24:45.624 | INFO | EventTap | EventTapManager: unified tap removed
```

**关键：失活后 `EdgeDock NSEvent monitor installed` 立刻被重装**（§3.2 分析其掩码）。

---

## 二、空闲期 IPC / 事件基线量化

| 指标 | 空闲期实测 | 来源 |
|---|---|---|
| `%CPU` | **0.0** | `top` ×10（17:30:41–17:31:03） |
| `POWER` | **0.0** | 同上 |
| `IDLEW` 增量 | **0**（冻结 14998） | 同上 |
| `MSGSENT` / `MSGRECV` 增量 | **0 / 0** | 同上 → **零 IPC** |
| `SYSMACH` / `SYSBSD` | ≈ +1/秒 | 同上（极低频心跳） |
| 主线程阻塞率 | **2273/2284 = 99.5%** 在 `mach_msg2_trap` | `sample` |
| NSEventThread 活动率 | **31/2284 = 1.4%** 在 `PullEventsFromWindowServerOnConnection` | `sample` |
| 统一 CGEvent tap | **不存在**（17:24:45 拆除后未再装） | 日志 + `sample` 无 tap 回调栈 |
| 811（窗口创建）到达率 | **1–33 次/分钟**（空闲期波动） | 日志 `811 到达计数` |
| `watch list` 更新 | 空闲期仍持续（16→24 个） | 日志 |
| `Burst ignored` | 空闲期仍持续打点 | 日志 |
| 线程数 | 5–6 | `ps -M` / `top #TH=5` |

### 2.1 「MC 未激活时段」vs「MC 激活时段」811 速率对比（实测）

| 时段 | 采样点 | n（60s） | 归类 |
|---|---|---|---|
| 16:55:48 | | **152** | MC 激活期（16:55:49 `session begin`） |
| 16:56:53 | | **172** | MC 激活期 |
| 17:19:14 | | **145** | MC 激活期（17:17:55 `session begin`） |
| 17:24:30 | | 29 | 会话结束前 |
| 17:25:58 | | **33** | **空闲** |
| 17:28:46 | | 18 | 空闲 |
| 17:30:09 | | 13 | 空闲 |
| 17:31:29 | | **1** | 空闲 |

**量化（证实）**：MC 激活期 811 峰值 **145–172 次/分钟**；空闲期 **1–33 次/分钟**（多数 ≤18）。空闲基线约为峰值的 **1/10 ~ 1/5**，但**不为零** —— 空闲期仍有不可忽略的 WindowServer 事件流在唤醒本进程。

---

## 三、M1 / M2 机制推理（落到代码行）

### 3.1 M1：`defaultTap` 残留 —— **证伪（空闲期）**，但发现一处**死守卫**

**M1 的前置条件确实在代码里存在**：

`Core/HighlightOverlayManager.swift:15-21`
```swift
var eventMask: CGEventMask {
  return (1 << CGEventType.leftMouseDown.rawValue) |
         (1 << CGEventType.keyDown.rawValue) |
         (1 << CGEventType.mouseMoved.rawValue)   // ← :18 含 mouseMoved
}
var needsDefaultTap: Bool { true }                 // ← :21 整组走 .defaultTap
```

`Core/EventTapManager.swift:119-121, 128-144`：`allListenOnly = !handlers.contains { $0.needsDefaultTap }` → 因 `HighlightOverlayManager` 恒 `true`，**只要它注册在案，整组 tap 必为 `.defaultTap`（拦截+重放）**。

**但实测证伪了"空闲期残留"**：

- 唯一注册入口是 `HighlightOverlayManager.beginSession()`（`:46-49`）→ `enableBadgeEventTap()`（`:132-134`）；
- 唯一注销入口是 `endSession()`（`:52-57`）→ `disableBadgeEventTap()`（`:136-139`）；
- `App/AppDelegate.swift:378-387` 的 `detector.onMissionControlDeactivated` 回调里 **确实调用了 `self?.highlightManager?.endSession()`** —— 回调链完整；
- 日志实证：17:24:45.623 `RedDot session end`（`endSession` 内首行）后 1ms，17:24:45.624 tap 被移除；**此后 7.5 分钟无 tap installed**；
- `sample` 主线程栈**无任何 tapCallback 帧**，99.5% 在 `mach_msg2_trap`。

**→ M1 结论：证伪（空闲期无 defaultTap 残留，无法解释 0.5–0.9）。**

**「MC 失活但没走 endSession」的路径排查（任务书重点）**：
逐条核对 `MissionControlDetector` 的失活入口，**未发现只改状态不触发回调的分支**：

| 失活入口 | 代码行 | 是否触发 `onMissionControlDeactivated` | 依据 |
|---|---|---|---|
| `deactivateMissionControl()` | `:544-570` | ✅ 是（`:567`，且包在 `if isMissionControlActive` 内） | 唯一的统一下沉 |
| └ 0.6s 单发复检 | `:770-794`（`:792` 调 `deactivateMissionControl`） | ✅ 是 | 实测 17:24:45.622 走这条，回调链完整 |
| └ 会话终止看门狗 | `:178-180` | ✅ 是（`:179`） | 全日志 0 次触发 |
| └ `AXExposeExit` 通知 | `:525-527` | ✅ 是 | — |
| └ `dismissViaEscape()` | `:406-410` | ✅ 是（`:409`） | — |
| └ `activeSpaceDidChange` 内 `deactivate` | `:621-624` | ✅ 是（`:623`） | — |
| `startDetection()` 复位分支 | `:806-823` | ✅ 是（`:819-822`，**MDI-1 已显式补发回调**） | 注释明写"BUG-2i 对称" |
| `performCheck()` 状态翻转 | `:931-968` | ✅ 是（`:961`，else 分支） | — |
| 睡眠路径 `systemWillSleep` | `:580-587` | ❌ **不触发** | **但**由 `AppDelegate.swift:184` 显式 `highlightManager?.endSession()` 兜底 ✅ |

**→ 「存在只改状态不触发回调的分支」= 证伪（所有失活路径均收口）。**

**⚠️ 但发现一处真实缺陷（新发现，非 M1 本身）**：

`Core/EventTapManager.swift:199`
```swift
if combinedMask() == 0x402, let keep = shouldKeepTapProvider, !keep() {
```
`App/AppDelegate.swift:315-317` 把 `shouldKeepTapProvider` 接成 `detector.getMCActive()`。该守卫的意图是「MC 未激活时不重建空转 tap」。**但实测 mask 为 `0xc22` 而非 `0x402`** —— 因为 `HighlightOverlayManager.beginSession()` 会先 `register(self)`（`:133`），此刻 `HighlightOverlayManager` **已在 handlers 列表里**，其 `mouseMoved`(bit5, `0x20`) 使 `0xc22 = 0x402 | 0x20 | 0x800`（`0x800` = keyUp，来自 `KeyboardInterceptor:23-25`）。

**→ `combinedMask() == 0x402` 永不成立 → 该 MC-R2 守卫是死代码（证实）。** 后果：MC 失活关口的「不重建空转 tap」保护实际未生效。**本次空闲期未表现为残留**（因为 `HighlightOverlayManager` 的 `endSession` 确实把它从 handlers 移除了 → handlers 列表变空 → `unregister` 走 `:77-78 destroyTap()`），但这是一个**脆弱点**：任何使 handlers 非空且 mask≠0x402 的路径都会让 tap 复活。

### 3.2 M2：Dock 区 tracking area / AX 查询 —— **证伪（原假设）**，但找到**新机制**

**（a）tracking area 全工程盘点（实测 grep）**：

`EdgeDock/EdgeDockView.swift:394-403, 439-446` 确有 `mouseMoved` + `.activeAlways` + `.inVisibleRect`：
```swift
let trackingArea = NSTrackingArea(
  rect: .zero,
  options: [.mouseMoved, .activeAlways, .inVisibleRect],   // :397
  owner: self, userInfo: nil)
contentView.addTrackingArea(trackingArea)                  // :401
```

**但这些 tracking area 挂在 EdgeDock 的边缘 overlay 窗口（`EdgeDockView`）上，不在屏幕底部 Dock 区** —— `EdgeDock/EdgeDockView.swift` 是**左/右边缘吸附条**（`:418` `width: 40`、`associatedEdge`），与「屏幕底部 Dock 栏」无位置重叠。

`Screenshot/` 下的 `mouseMoved` tracking area 只在截图会话的 `SelectionView`/`PinWindow`/`ToolbarPanel` 中（`SelectionView.swift:180-181` 仅 `.cursorUpdate`），**用户未截图时不存在**。

**→ 「Dock 区有常驻 `mouseMoved` tracking area 导致 3.1」= 证伪。**

**（b）鼠标移动时是否对 Dock 做 AX 查询？**

`Core/DockAXInspector.swift:51` `cacheDuration = 0.2s`（:1249 命中缓存则跳过遍历）；AX 遍历点集中在 `:839` / `:1236` / `:1428`（均在 MC 会话期由 `refreshSnapshotNow`/`startSnapshotSettle` 驱动）。**空闲期无 MC 会话 → 无 Dock AX 遍历**。

日志侧佐证：17:25–17:31 空闲期 **`DockAX` 模块 0 条日志**（会话结束前的 `MC snapshot settle` 是最后一批）。**→ 「滑鼠标触发 Dock AX 查询」= 证据不足（未观测到，且代码上无空闲期触发点）。**

**（c）★ 实测抓到的新机制（这才是本次的真正发现）**：

`sample` 主线程栈：
```
routeMouseMovedEvent                                  (in AppKit)
-[NSStatusBarWindow sendEvent:]                       (in AppKit)     ← 菜单栏状态项窗口
-[NSWindow(NSEventRouting) sendEvent:] → _reallySendEvent:
_routeMouseMovedEvent
-[_NSTrackingAreaAKManager _mouseMoved:]              (in AppKit)
-[_NSTrackingAreaAKManager _updateActiveTrackingAreasForWindowLocation:modifierFlags:]
-[_NSTrackingAreaAKManager _updateTrackpadBehavior]   (in AppKit)
```

`UI/MenuBarController.swift:74-83`：
```swift
statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)  // :74
if let button = statusItem.button {                                                 // :76
  button.image = makeMenuBarIcon()
  button.action = #selector(statusItemClicked)                                      // :80
  button.sendAction(on: [.leftMouseUp, .rightMouseUp])                              // :82
}
```

**机制**：`NSStatusItem` 的 button 是系统在 `NSStatusBarWindow` 中托管的 AppKit 控件。**AppKit 的 tracking-area 管理子系统（`_NSTrackingAreaAKManager`）会为该状态项窗口维护活跃 tracking area**，因此**鼠标在屏幕上移动时，`routeMouseMovedEvent` 会把 `mouseMoved` 派发进本进程的 status bar window 并执行 tracking-area 更新**（含 `_updateActiveTrackingAreasForWindowLocation:` 与 `_updateTrackpadBehavior`）。

**这解释了「滑鼠标必有功耗」** —— 且**与本项目业务代码无关**：即便在完全空闲（tap 已拆、无 MC 会话、无 EdgeDock 拖拽）下，只要鼠标移动，**AppKit 仍因菜单栏状态项而唤醒本进程**。这是「菜单栏工具」这一形态的固有代价。

**（d）为什么 Dock 区 3.1 更高？—— 证据不足，但有可检验假设**

我**无法**在实测中复现用户的 Dock 区采样（不能控制用户鼠标）。可检验的假设（**待验证，非结论**）：
- Dock 自身有 `mouseMoved` tracking area，鼠标滑到 Dock 时 **Dock 进程**活跃度上升；本进程作为被 WindowServer 投递事件的一方（§1.4 `PullEventsFromWindowServerOnConnection`）会在同一 datagram 流中收到更多事件 → 本进程唤醒次数上升；
- Dock 区还可能触发本进程 `NSWorkspace.didActivateApplicationNotification`（若鼠标滑过已吸附窗对应的 Dock 图标）；但 `EdgeDockCoordinator.swift:213-231` 显示该观察者**仅在有吸附窗时挂载**，日志 `sessions=0` → 本次未挂载；
- **注意**：`EdgeDock` 全局 monitor 掩码为 `[.leftMouseDragged]`（`EdgeDockCoordinator.swift:196`），**不含 `mouseMoved`** → 滑鼠标**不**经此路径。

---

## 四、哪条能解释 0.5–0.9 / 3.1

| 假设 | 判定 | 理由（实测） |
|---|---|---|
| **M1 defaultTap 残留 → 0.5–0.9** | **证伪** | 17:24:45 tap 已拆、7.5 分钟未重装；主线程 99.5% 在 `mach_msg2_trap`；无 tapCallback 栈 |
| **M2 Dock 区 tracking area → 3.1** | **证伪** | `mouseMoved` tracking area 只挂在**边缘** overlay（40pt 宽，非底部）；空闲期无 Dock AX 遍历（`DockAX` 0 日志） |
| **M2' Dock 区 AX 查询 → 3.1** | **证据不足** | 代码上无空闲期触发点；需用户配合采集（§5） |
| **M3（新）菜单栏状态项 `NSStatusBarWindow` 处理 `mouseMoved` → 0.5–0.9** | **证实（栈级证据）** | `sample` 抓到 `routeMouseMovedEvent → -[NSStatusBarWindow sendEvent:] → -[_NSTrackingAreaAKManager _mouseMoved:]`；且此时 tap/会话/拖拽全无 |
| **M4（新）空闲期 WindowServer 事件流唤醒 → 基线抬升** | **证实** | NSEventThread 31/2284 在 `PullEventsFromWindowServerOnConnection`；空闲期 811 达 1–33 次/分钟 |
| **M5（新）`EventTapManager:199` 守卫为死代码** | **证实** | `combinedMask()` 实测 `0xc22 ≠ 0x402` |

**综合判定**：
- **0.5–0.9（普通区域滑鼠标）**：**最强解释 = M3**（菜单栏状态项窗口的 tracking-area 处理）**叠加 M4**（WindowServer 事件投递）。**不是** M1。分级：**M3 证实（栈级）；数值 0.5–0.9 本身证据不足**（未实测到该数值）。
- **3.1（Dock 区）**：**证据不足**。M2 原假设已被证伪；最可能的增量来自「Dock 自身活跃 + 事件流放大」，**必须由用户配合采集才能定论**（§5）。
- **空闲期静态基线**：**证实合格**（`%CPU=0.0`、零 IPC、零 idle wakeup）。

---

## 五、需用户配合的采集步骤（**待用户执行，本报告未伪造为已完成**）

> 以下命令需**用户本人**在真实操作鼠标的同时执行。我无法控制用户鼠标，故**全部标注为待执行**。

### 5.0 准备：找到当前 PID

```bash
pgrep -f "工具箱.app/Contents/MacOS/Toolbox"
```

### 5.1 三种状态对比采样（核心）

**state A —— 完全静止（手离开鼠标/触控板）**，运行 60 秒：

```bash
PID=$(pgrep -f "工具箱.app/Contents/MacOS/Toolbox"); \
echo "=== A: 静止 ==="; for i in $(seq 1 30); do top -l 1 -pid $PID | grep -E "^ *$PID " | tee -a /tmp/power-A.txt; sleep 2; done
```

**state B —— 普通窗口区持续滑动鼠标 60 秒**（不要碰 Dock、不要点任何东西）：

```bash
PID=$(pgrep -f "工具箱.app/Contents/MacOS/Toolbox"); \
echo "=== B: 普通区滑动 ==="; for i in $(seq 1 30); do top -l 1 -pid $PID | grep -E "^ *$PID " | tee -a /tmp/power-B.txt; sleep 2; done
```

**state C —— 屏幕底部 Dock 栏往返滑动 60 秒**：

```bash
PID=$(pgrep -f "工具箱.app/Contents/MacOS/Toolbox"); \
echo "=== C: Dock 区滑动 ==="; for i in $(seq 1 30); do top -l 1 -pid $PID | grep -E "^ *$PID " | tee -a /tmp/power-C.txt; sleep 2; done
```

**结果对照**（三态各取 `IDLEW` / `SYSMACH` / `CSW` 的**首末差值**）：

```bash
for s in A B C; do
  echo "--- state $s ---"
  awk 'NR==1{f=$0} END{print "first:", f; print "last :", $0}' /tmp/power-$s.txt
done
```

> **判读**：三态 `IDLEW` 增量之差 = 鼠标滑动的唤醒代价；`C − B` = **Dock 区额外代价**，直接对应 3.1 vs 0.5–0.9。

### 5.2 用 `sample` 定位 Dock 区滑动时的调用栈（最有价值）

在**滑动鼠标的同时**另开终端执行：

```bash
PID=$(pgrep -f "工具箱.app/Contents/MacOS/Toolbox")
sample $PID 3 -file /tmp/power-Dock.txt
grep -nE "routeMouseMovedEvent|NSStatusBarWindow|_NSTrackingAreaAKManager|Dock|AXUIElement|WindowHoverTracker|updateHover" /tmp/power-Dock.txt | head -40
```

> **判读**：若出现 `AXUIElementCopyAttributeValue` / `DockAXInspector` 帧 → 证实 Dock AX 查询假设；若仍只有 `NSStatusBarWindow` 帧 → 证实 M3 是唯一路径。

### 5.3 同步抓日志（确认滑鼠标是否产生日志）

另开终端，滑动前后各打一次日志长度：

```bash
L=~/Library/Logs/Toolbox/debug.log
echo "before: $(wc -l < $L)"; # 滑动 30 秒后
echo "after : $(wc -l < $L)"; tail -40 "$L"
```

### 5.4 `powermetrics`（需管理员权限 —— 我未尝试提权）

**由用户自己决定是否执行**（会提示输入密码）：

```bash
sudo powermetrics --samplers tasks -n 20 -i 1000 -o /tmp/power-pm.txt
# 或只看本进程：
sudo powermetrics --samplers tasks -n 20 -i 1000 --show-process-energy | grep -i toolbox
```

> 这会给出系统级的 **energy impact / wakeups** 归因，是本报告 §1.3 缺失的那块拼图。

### 5.5 用 unified log 看系统级唤醒

```bash
# 鼠标滑动期间另开终端
log stream --predicate 'process == "Toolbox"' --style compact
# 或事后回看
log show --last 5m --predicate 'process == "Toolbox"' --style compact | tail -50
```

> 我在 §1.5 已试跑 `log show --last 5m --predicate 'process == "Toolbox"'`：**可用**，但输出全是 `com.apple.AppKit:Pasteboard` 与 `CFPrefsD` 的 Activity/Default 行，**未见鼠标相关条目**（未观测到鼠标事件进入统一日志）。

---

## 六、证据不足清单

### 6.1 直接证据不足（需用户配合）

1. **0.5–0.9 / 3.1 这两个数值本身我没有实测到**。它们来自用户的主观观察（疑似活动监视器「能耗影响」）。我采集期间进程 `%CPU=0.0`、`POWER=0.0`。
2. **Dock 区 3.1 高于普通区 0.5–0.9 的增量来源未定论**。M2 原假设已证伪；需 §5.1 三态对照 + §5.2 `sample` 才能定论。
3. **`powermetrics` 完全未采集**（需 root，未提权）→ 缺系统级 energy impact / wakeups 归因。
4. **我无法控制用户鼠标** → §5 全部步骤标注为**待用户执行**。

### 6.2 可观测性缺口（**这本身是结论**）

5. **滑鼠标路径在 INFO 级完全不可观测（证实）**。采集期间（17:29–17:31）29 行日志中**无一条**能归因于鼠标移动；`HighlightOverlayManager` 的 `mouseMoved` 分支（`:144-164`）**只在 MC 会话期注册**，空闲期根本不在 tap 里。除 MC 会话期外，**该路径无任何埋点** —— 建议后续在 `AppSettings` 诊断开关下对 `NSStatusBarWindow`/`_NSTrackingAreaAKManager` 相关的唤醒做计数（**但本次不改代码**）。

### 6.3 命令/字段不可用（如实记录）

6. `ps -o ...,nlwp,...` → **`ps: nlwp: keyword not found`**（macOS 无此字段）。
7. `top -stats pid,cpu,threads,idle,wakeups` → **`invalid stat: idle` + `invalid argument for -stats`**（本机 `top` 无 `idle`/`wakeups` key）。
8. `powermetrics` → **`must be invoked as the superuser`**。

### 6.4 代码级未闭环项

9. **`EventTapManager.swift:199` 的 `combinedMask() == 0x402` 守卫实测永不命中（证实为死代码）**。本次空闲期未造成残留（handlers 确实被清空），但该守卫**未提供它声称的保护**。建议：改为「不含任何 `needsDefaultTap` handler」或按位判定，而非整值相等。**（仅建议，本次不改码。）**
10. **`EdgeDockCoordinator.swift:200` 的全局 NSEvent monitor 在 MC 失活后仍被重装**（17:24:45.623）。其掩码为 `[.leftMouseDragged]`（`:196`），**不含 `mouseMoved`** → **不**解释滑鼠标功耗；但它意味着**空闲期常驻一个全局 monitor**，与 R1「禁止常驻 EventTap/轮询」的精神需复核（`NSEvent` global monitor 非 CGEventTap，但同为常驻全局监听）。

### 6.5 未验证的假设（不得当作结论）

11. 「Dock 自身 tracking area 活跃 → 事件流放大 → 本进程被连带唤醒」：**纯假设，未实测**。
12. 「`_NSTrackingAreaAKManager` 在 status bar window 上的开销随屏幕坐标变化（底部 Dock 区更贵）」：**纯假设，未实测**。

---

## 附录 A：证据文件与可复现命令

```bash
# 进程
ps -o pid,pcpu,pmem,etime,command -p 78381
ps -M 78381 | wc -l
top -l 5 -pid 78381
top -l 1 -pid 78381 | grep -E "^ *78381 "

# 栈（本次最强证据）
sample 78381 3 -file /tmp/power-sample.txt
grep -n "routeMouseMovedEvent\|NSStatusBarWindow\|NSTrackingAreaAKManager\|PullEventsFromWindowServer" /tmp/power-sample.txt

# 日志
L=~/Library/Logs/Toolbox/debug.log
grep -c 'unified tap installed' "$L"; grep -c 'unified tap removed' "$L"
grep "811 到达计数" "$L" | tail -20
grep -c "MC absent confirmed after" "$L"
grep -c "Mission Control deactivated" "$L"

# 系统日志
log show --last 5m --predicate 'process == "Toolbox"' --style compact
```

## 附录 B：关键代码位置索引

| 主题 | 文件:行 |
|---|---|
| `mouseMoved` 唯一位贡献者 | `Core/HighlightOverlayManager.swift:18` |
| `needsDefaultTap = true` | `Core/HighlightOverlayManager.swift:21` |
| 会话期注册/注销 tap | `Core/HighlightOverlayManager.swift:46-57, 132-139` |
| `defaultTap` 决策 | `Core/EventTapManager.swift:119-121, 128-144` |
| **死守卫** | `Core/EventTapManager.swift:199` |
| `shouldKeepTapProvider` 接线 | `App/AppDelegate.swift:315-317` |
| 失活回调 → `endSession` | `App/AppDelegate.swift:378-387` |
| 0.6s 单发复检 | `Core/MissionControlDetector.swift:770-794` |
| 统一下沉 `deactivateMissionControl` | `Core/MissionControlDetector.swift:544-570` |
| 会话终止看门狗 | `Core/MissionControlDetector.swift:174-181` |
| `startDetection` 补发回调 | `Core/MissionControlDetector.swift:815-822` |
| EdgeDock 全局 monitor（`[.leftMouseDragged]`） | `EdgeDock/EdgeDockCoordinator.swift:196-206` |
| EdgeDock overlay `mouseMoved` TA | `EdgeDock/EdgeDockView.swift:394-403, 439-446` |
| 菜单栏状态项 | `UI/MenuBarController.swift:74-83` |
| Dock AX 缓存 TTL 0.2s | `Core/DockAXInspector.swift:51, 1249` |
| WindowServer 事件源 | `Core/WindowServerEvents.swift:98-181` |

---

*本报告由角色 B（power-runtime）生成，仅读取证。未修改任何产品代码 / build.sh；未执行 `./build.sh`；未提权；未改系统设置或用户环境。所有数值均为命令原始输出，命令不可用处已如实标注。*