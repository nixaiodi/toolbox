# POWER-1 · 设计缘由考古（角色 C：power-archaeology）

> **性质**：只读考古，**未修改任何产品代码 / build.sh / 门禁**，未跑 `./build.sh`，未改系统状态。
> **排查对象**：运行中的测试版 `.worktrees/mdi-1`（commit `e837c5f` = main + MDI-1）。
> **任务**：不找 bug，回答**「当初为什么这样设计」**。全部结论基于真实 commit 提交信息、代码注释原文与能耗调研正式报告（`文档/能耗调研/00/02/04`），引文均为原文摘录；证据不足处如实标注「证据不足」。
> **用户报修**（2026-09-28）：「没有使用任何功能，滑鼠标就有功耗 0.5–0.9；底部 Dock 栏滑动 → 3.1。」

---

## 0. 结论速览

| # | 耗电源 | 引入时点 | 判定 |
|---|---|---|---|
| 1 | `HighlightOverlayManager` eventMask 含 mouseMoved + `needsDefaultTap=true` | `c266ba6` 2026-06-24（初始版本） | **设计合理且仍必要**（会话期注册，空闲零开销） |
| 2 | `EventTapManager`「一个 handler 要 defaultTap，整组 tap 全走 defaultTap」 | `4c94d4a` 2026-07-13（v1.1.0 统一事件管理） | **合理但代价可优化**（空闲期 active 的历史债务已被 ENERGY-C/G1 基本清偿） |
| 3 | `WindowHoverTracker` 0.25s 兜底 + 1.0s 移动刷新 | `c192909` 2026-09-16（P-7）/ 用户方案 2026-09-18 | **设计合理且仍必要**（仅 MC 期、有睡眠/静止门控） |
| 4 | `WindowServerEvents` 常驻 watch list opt-in + 811 事件流 | `72b7b6f`~`c192909` 时代 2026-09-16，`6d43663`（MC-R3，2026-09-27）引入 idle 期插入 | **历史遗留（曾失控，已修）** |
| 5 | `EdgeDockCoordinator` 全局 NSEvent monitor（G2 收窄到 leftMouseDragged） | G2 = 2026-09-22「点击零功耗」 | **设计合理且仍必要** |
| 6 | `ClipboardMonitor` 0.5s 兜底轮询 / `AccessibilityService` 5s 权限检查 | `c266ba6` 2026-06-24 起；F-12 `826ccd1` 2026-09-20 事件驱动化 | **设计合理**（均为条件化降级路径，非常态） |

**对当前功耗问题的考古学结论**：上述 6 处**没有一处**解释「空闲期滑鼠标 0.5–0.9」。运行时取证报告（`文档/评估报告/POWER-1-运行时取证.md`）已实测：17:24:45 起统一 tap `removed` 且未再安装，空闲期不存在内核拦截；真正的唤醒路径是 **WindowServer 向本进程连接投递 mouseMoved（NSEventThread `PullEventsFromWindowServerOnConnection`）+ 主线程 `NSStatusBarWindow sendEvent → _NSTrackingAreaAKManager _mouseMoved`**——即菜单栏状态项窗口自身的 AppKit 事件处理。这与本报告的考古结论互相印证：**能耗优化期（G1/G2/ENERGY 系列）已把「我们主动装的监听」全部收口，剩下的滑鼠标功耗主体是「菜单栏 App 天然存在」的被动事件投递，不是历史设计决策的遗留。**

---

## 1. `HighlightOverlayManager.swift:15` mouseMoved + `needsDefaultTap=true`

### 1.1 引入时点

**初始版本 `c266ba6`（2026-06-24，工具箱 v0.9.6）** 就有完全相同的三位掩码。初始版文件头注释（原文）：

```
// 交通灯点击：使用 CGEvent Tap（active 模式）拦截鼠标点击事件，
// 因为 Mission Control 会绕过 NSWindow 事件路由。
```

初始版 `enableBadgeEventTap()` 注释（原文）：

```
/// 启用 active CGEvent Tap，拦截鼠标点击以检测徽章区域命中
/// 同时监听鼠标移动和键盘事件：
/// - Cmd+Tab keyDown：立即隐藏徽章
/// - mouseMoved + Cmd 修饰键：应用切换器激活中，隐藏徽章
/// Mission Control 会绕过 NSWindow 事件路由，所以必须用 CGEvent Tap
```

`needsDefaultTap` 的注释在 `22a9c58`（2026-09-16 [mc-macos27]）改写前为（原文）：`var needsDefaultTap: Bool { true }  // 需要消费关闭按钮点击事件`。

### 1.2 核心假设考证：**部分证实、部分证伪**

**证实的一半**：「点击关闭红点必须拦截 `leftMouseDown` → 被迫用 defaultTap → mouseMoved 顺带同 tap」——链条属实。证据：
- 初始注释明写「active 模式，可消费事件」+「Mission Control 会绕过 NSWindow 事件路由」；
- 现行代码（`.worktrees/mdi-1` 版 `handleEvent`）对 `leftMouseDown` 有两处真 `.consume`：命中关闭点 `return .consume`、点到吸附窗 `return .consume`。listen-only 的 `return nil` 会被系统忽略（`文档/能耗调研/04` §3.2：【代码证据】`EventTapManager.swift:225` 只有 active 下 `nil` 才真的吞事件），所以**listenOnly 确实满足不了点击需求**——不是「当初没想到」，是机制上不可能。

**证伪的一半**：「mouseMoved 是为悬停即时更新红点而被**顺带**加进同一 handler」——**不是**。mouseMoved 从 2026-06-24 第一版就在掩码里，且当时的用途与悬停无关：**「mouseMoved + Cmd 修饰键：应用切换器激活中，隐藏徽章」**（⌘Tab 应用切换器期间鼠标划过就收掉红点）。把 mouseMoved 改造成「悬停即时显点」是后来的 **P-7（`c192909`，2026-09-16）**，提交信息原文：「MC 悬停事件驱动直显：mouseMoved 节流30ms 直驱 updateHoverNow（消灭100ms轮询跟随）」。即：先有 mouseMoved（⌘ 切换器用途），P-7 才赋予它悬停职责——顺序与假设相反。

### 1.3 当初的取舍与量化

- 「Mission Control 会绕过 NSWindow 事件路由」——这是当年的实测认知，与社区常识一致（MC 覆盖层不参与常规 responder chain）；**未找到**当初的对照实验记录（⇒ 这一句按仓库证据只能算「经验性断言」，标注证据不足但方向可信）。
- P-7 对 mouseMoved 的代价做过量化：30ms 节流注释原文「30ms ≈ 33Hz 上限；AX 缩略图缓存 200ms，多为缓存命中」；兜底轮询从 0.1s 放宽到 0.25s 的注释原文「MC 期间空闲唤醒 10/s → 4/s，鼠标静止近零开销」。
- 最关键的收口在 P-7 同一提交：tap 注册从「showHighlight 时挂」改成「**整个 MC 会话期**（beginSession/endSession）」——注释原文：「MC 非激活期 tap 仍为零开销（P-1 语义不变）」。

### 1.4 约束是否仍成立

**成立**。MDI-1 之后点击路径没有变化（`.worktrees/mdi-1` 的 `handleCloseClick` 仍是 `.consume`）；且 tap 仅 MC 会话期注册（`AppDelegate.swift:353` beginSession / `:381` endSession，MDI-1 版本原文注释「P-7：会话期注册 tap，mouseMoved 即时显点」）。运行时取证（POWER-1 运行时报告摘要 2）实测空闲期 tap 已 removed——**该嫌疑点不解释空闲功耗**。

### 1.5 改动风险

若把 mouseMoved 移出掩码或降 listenOnly：① ⌘Tab 期间红点不再收起（初始版功能回归）；② P-7「移动到 A 即显 A、移到 B 即显 B」失效，红点跟随延迟回到 250ms 轮询水平——直接撞 `文档/产品目标/MC红点与快捷键目标.md` 六条需求第 3 条（李工 2026-09-26 口述：「MC 打开期间监控鼠标位置……哪个窗口就显示小红点」）；③ `KeyboardInterceptor` 的 ⌘W/⌘Q `.consume` 目前**依赖**同组 defaultTap 才生效（`文档/能耗调研/04` §6.1 R-6：「靠别人的副作用正确」的脆弱依赖），动了会连带 ⌘W 穿透到系统。

---

## 2. `EventTapManager.swift:129`「一个要 defaultTap，整组全走 defaultTap」

### 2.1 引入时点

`4c94d4a`（2026-07-13，v1.1.0）提交信息原文标题即「**全面能耗优化 + 稳定性修复 + 统一事件管理**」。策略代码（现行，与引入时同构）注释原文：

```
/// 检查是否所有 handler 都是 listen-only（可以使用 .listenOnly 优化）
private var allListenOnly: Bool {
  return !handlers.contains { $0.needsDefaultTap }
}
```

### 2.2 当初要解决的问题

把散落的多个 CGEventTap（初始版 `HighlightOverlayManager` 自己建 tap、滚轮翻转自己建 tap）合并成**一条**统一 tap：省 Mach port、省重建抖动、统一 `tapDisabledByTimeout` 恢复。「一个升全组」是合并的自然推论——**不单独为每个 handler 建 tap**，就必然共享升降级。

### 2.3 当初的取舍与量化

**代价当时没有被量化，后来被能耗调研补上了。** `文档/能耗调研/00` §1.4 的原话：

> 「**"增量成本"算错了量纲**——`needsDefaultTap=true` 带来的不是"多一次 O(1) 比较"，而是**把整个 tap 从 listen-only 变成 active**，即从此 WindowServer 对掩码内每个事件都要同步等待本进程回调。」

实测（报告 00 §4/§5）：打字相位 67%、双指滚动 61% 的能量来自这条统一 active tap；单次事件 20~30µJ、CPU 仅 2.5~3µs ⇒ 代价主体是「唤醒」，且 active 还有一个**测不到但真实存在**的代价：「WindowServer 必须同步等本进程回调才能投递事件」（报告 00 §5，本报告最重要的实测结论）。`文档/能耗调研/04` §1.4 还点名了同源瑕疵：`MCOpenKeyWatcher` 让 `leftMouseDown` 在空闲期常驻（「掩码/常驻范围没有按『什么时候真的有意义』收窄」）。

### 2.4 约束是否仍成立

**历史债务已大体清偿**：ENERGY-C（`15a01be`，2026-09-21）提交信息「快捷键全面 Carbon 门铃化：剪切板/MC 去空闲全局 keyDown，复制只靠 F-12 推送」；G1（`cb690be`，2026-09-22）「翻转 tap 按需创建销毁（用户验收通过）」；运行时取证确认空闲期 tap 整个 removed。**仍存在的优化空间**：MC 会话期统一 tap 因 `HighlightOverlayManager.needsDefaultTap=true` 整组走 defaultTap（含 Esc keyDown / mouseMoved），理论上可按 handler 拆分 tap 等级——但收益仅限 MC 激活的几秒，量级小。

### 2.5 改动风险

拆分 tap = 多条 CGEventTap，重建抖动、`tapDisabledByTimeout` 恢复逻辑×N、注册/注销时序竞态都会翻倍；且必须保住 R-6（`KeyboardInterceptor` ⌘W/⌘Q 的 consume 能力）与 `文档/能耗调研/04` §6.2 T-10 验收（「系统自身未收到这两个组合」）。

---

## 3. `WindowHoverTracker.swift:131/137` 0.25s 兜底轮询 + 1.0s 移动刷新

### 3.1 引入时点

- 0.25s 兜底：**`c192909`（2026-09-16，P-7）**，由 0.1s 放宽而来。代码注释原文（现行一致）：

```
// P-7：兜底轮询放宽到 0.25s——主路径是 mouseMoved 事件直驱
// （HighlightOverlayManager 节流 30ms 转发 updateHoverNow），Timer 只兜
// "事件漏网/初始状态"。MC 期间空闲唤醒 10/s → 4/s，鼠标静止近零开销。
```

- 1.0s 移动刷新：注释标明来源——「**用户方案（2026-09-18）**：鼠标移动期间每秒重遍历一次快照……彻底消除缩略图快照与实际布局的时差」，并有双门控「`isMCActive` + 鼠标静止（1.5s 无移动）则跳过」+ `tolerance = 0.3`。同日 `192bf91`（[energy]）提交信息里「MC 检测……动态间隔 1s/3s」属于同批「MC 期按需、空闲归零」思路。

### 3.2 当初要解决的问题

`文档/决策记录/2026-09-17-调度中心红点延迟与丢失.md`（ADR 2026-09-17）：症状「打开 MC 后约 1–2s 才出现红点」「快速移动红点容易丢失」，根因含「激活后没有立刻 hover，还要再等 mouseMoved / 250ms」与「激活时永久冻结缩略图快照，27 上缩略图会微动/重排 → hit-test 框过期」。0.25s 兜底对应症状 1 的「Timer 只兜事件漏网」；1s 移动刷新对应症状 2 的快照时差。

### 3.3 当初的取舍与量化

- 0.25s：P-7 提交信息明确是**节能方向**的放宽（0.1→0.25），量化即注释「空闲唤醒 10/s → 4/s」。
- 30ms 节流：注释「30ms ≈ 33Hz 上限；AX 缩略图缓存 200ms，多为缓存命中」。
- 200ms AX 缓存：`d99c280`（2026-09-17 [mc-dot]）「短缓存替代冻结快照」；ADR 2026-09-17 修复 2「setMCSnapshot 只播种 200ms 短缓存」。
- 尾帧补采样（现行代码注释）：「甩到目标窗停住不丢最后一拍」——`dcf6bb2`（2026-09-22 [DOT-1]）提交信息「节流丢尾帧」是其根因记录。
- 都有对应 ADR/提交记录，**取舍有据**。

### 3.4 约束是否仍成立

成立。三个 Timer 全部只在 `startTracking()`（MC 激活）时创建，refreshTimer 还要 `isMCActive` + 1.5s 内有鼠标移动才干活。空闲期不运行——与当前功耗问题无关。

### 3.5 改动风险

砍掉 0.25s 兜底会复发 ADR 2026-09-17 症状 1（事件漏网/初始状态无点）——撞目标真源目标 3「识别成功却用户看不见红点 = 未达标」。

---

## 4. `WindowServerEvents.swift` 常驻 watch list opt-in + 811 事件流

### 4.1 引入时点

文件头注释原文说明了设计动机（2026-09-18 调研实证）：

```
// - macOS 26/27 的 Mission Control 由 com.apple.WindowManager 进程渲染，打开时
//   创建大量覆盖窗口、关闭时销毁——窗口 create/destroy 事件必然流动。
// - 实证来源：alt-tab-macos（macOS 26.5，2026-07 起全量改用此事件流，事件 ID
//   811/804/815/816/1329/1401；**无需辅助功能权限**）。
// 能耗：零 Timer、零轮询——只有窗口事件到来时才有一次廉价 CGWindowList 检查。
```

**「常驻 idle 期插入 watch list」是 MC-R3（`6d43663`，2026-09-27）引入的**——`文档/决策记录/2026-09-28-watchlist无出局机制致打字触控板功耗回归.md` 原文：「MC-R3 为修复『高 churn 应用下 MC 无法激活』，让 idle 期 811（windowCreated）事件也插入 watch list 并补增量 opt-in……**晚于用户 9/23 的良好版本**」。

### 4.2 当初要解决的问题

两层：① 事件流本身 = 用「窗口 create/destroy 必然流动」替代轮询（对齐目标真源六条需求第 1 条「调度中心 0 轮询，事件驱动」）；② MC-R3 = 修「高 churn 应用下 MC 无法激活」（`c49a5f4` [MC空间隔离v7.1] 提到 R3 的来历：SLS 空间 ID 跨会话比对，取代不可靠的通知标志位）。

### 4.3 当初的取舍与量化

MC-R3 的设计假设是「有界、功耗仍为 0」（决策记录原文），**但出局机制缺失被证明是错的**：

> 「815 移除路径……0.5s 节流窗内创建+升层都完成的窗口，其 815 先于 opt-in 到达 → 永远不被投递 → wid 永远留在列表里；`>128` prune 只剔『`mcLayerWindowLevel` 查询失败』的 wid——`SLSGetWindowLevel` 对死 wid 同样返回 success → prune 形同虚设。结果：watch list 只增不减。真机 9/28 实测 **328→360 个且持续 +2/几秒**；`811 到达计数 60s n=12→35`」

修复（v7.5，`28f3b43`/`f49a3a0`，2026-09-28）：TTL **45s** 的依据原文「MC 覆盖窗只在创建后数秒内升层，过期 wid 永远不可能成为覆盖窗，出局不影响 MC-R3 兜底环」；上限 **64** = 「按上限 64 逐最老」。阈值无外部实测标定，是「远大于实际需要」的安全余量式取值（标注：合理但属工程经验值）。

### 4.4 约束是否仍成立

**修复后的形态成立**：watch list 有 TTL+上限双出局，815 移除路径保留。这是六个嫌疑点里**唯一真正「失控过」且直接命中用户报修**的（打字/触控板功耗回归 = ENERGY-E）。运行中的测试版 `e837c5f` 包含 5443359 合并（v7.5 修复在内），运行时取证（POWER-1 运行时报告）的采集窗口内 811 未再异常。

### 4.5 改动风险

回退 watch list 或收紧 TTL 会复发 MC-R3 要修的「高 churn 应用下 MC 无法激活」；TTL<「创建后数秒升层」余量会伤 DOT-3 兜底环。验收锚点 = `文档/评估报告/MDI-1-验收报告.md` + ENERGY-E 决策记录的验证口径（`811 到达计数` 行空闲期应基本消失）。

---

## 5. `EdgeDockCoordinator.swift:200` 全局 NSEvent monitor（G2 收窄）

### 5.1 引入时点与注释原文

现行代码注释（`.worktrees/mdi-1` 版，原文）：

```
// G2（2026-09-22 点击零功耗）：只听 leftMouseDragged——纯点击（Down+Up 无移动）
// 零唤醒。拖拽吸附仍工作：首个 dragged ≈ mouseDown 初始化；松手用 0.2s
// 静默推断（见 dragReleaseTimer）。Dock 图标点击召回由 NSWorkspace 激活通知覆盖。
var mask: NSEvent.EventTypeMask = [.leftMouseDragged]
```

配套收窄（原文）：「G2（点击零功耗）：didActivateApplication 只在**有吸附窗**时订阅——无吸附窗时 A→B 切应用零唤醒」。

### 5.2 标记含义

**G2 = 2026-09-22「点击零功耗」优化卡**（与 G1「双指/移动零功耗 v4」`cb690be` 同期，见 `文档/评估报告/MDI-1-验收报告.md` 中 ENERGY 系列验收通过的记账脉络）。

### 5.3 当初的取舍

- 放弃 mouseDown 精确起点，改用「首个 dragged ≈ mouseDown 初始化 + 0.2s 静默推断松手」——**用推断换零唤醒**，这是 G2 的核心取舍。
- flagsChanged 也按需进掩码（rebuildEventMonitor 注释原文：「flagsChanged 仅在真正需要时才进掩码（打字零功耗）」）。

### 5.4 约束是否仍成立 / 风险

成立且**是正面教材**：掩码里**没有 mouseMoved**（运行时取证报告 M2 由此证伪「Dock 区 tracking area」假设）。若为「拖拽更精准」加回 mouseDown/mouseMoved：纯点击与每次移动都会唤醒进程，直接推翻 G2 验收（点击零功耗）。0.2s 松手推断若缩短会误判拖拽中止，若加长会延迟吸附落位（0.2s 为现行常量，未见标定记录，标注证据不足）。

---

## 6. `ClipboardMonitor.swift:117` 0.5s 兜底轮询 / `AccessibilityService.swift:101` 5s 权限检查

### 6.1 剪切板 0.5s 兜底

代码注释原文：「swizzle 探测失败 → 启用 0.5s 轮询兜底（公开 API 路径）」，且带 `tolerance = 0.1`、`disableFallbackPolling()` 收口（R1 要求的「invalidate + 启停条件」）。历史：F-12（`826ccd1`，2026-09-20）把主路径事件驱动化（「剪切板捕获事件驱动化：pboard invalidation 推送桥（Chromium 式 swizzle）」），`192bf91`（2026-09-18）先做过「兜底放宽 4s」的尝试，最终形态是「事件驱动为主、0.5s 仅降级」。**当初取舍 = 用一条极低频轮询保「swizzle 失效时剪切板功能不死」，把 99% 的时间让给零轮询主路径。** 判定：设计合理（条件化降级）。风险：轮询间隔改动只影响降级期，无验收红线挂钩；真正红线是 R7（swizzle 三件套，`PROJECT_CONVENTIONS.md` 2026-09-20 修订版）。

### 6.2 权限 5s 轮询

`periodicCheckInterval = 5.0` 自**初始版本 `c266ba6`（2026-06-24）**存在（`git log -S periodicCheckInterval` 全库仅此一commit引入）。用途：权限被系统收回时感知并提示（`performPeriodicCheck` → 掉权限即 `stopPeriodicCheck`，恢复即重启）。带 `isSleeping` 门控。**当初没有量化记录**（标注证据不足）；5s 属「权限状态变化不需要秒级响应」的经验值。判定：设计合理（5s 一次 O(1) 状态检查，量级可忽略）。风险：改成事件驱动需 hook TCC 状态变化（无公开通知），反而要新增私有 API——撞 R7。

---

## 7. 为什么当初这样做：一页总结

**一句话：每个监听都是在修一个真实的、当时用户看得见的 bug 时加上的；而且几乎每一个都在后来的能耗优化期被「收口」过一次。真正的历史教训不是「加了不该加的」，而是「加的时候低估了 active tap 的代价量纲」。**

分三条讲：

**① 点击必须拦截，这是机制决定的，不是选择。** 红点的「点击关闭」要做到，就必须能吞掉那次点击（`return .consume`），而 listen-only 的监听在系统眼里是「只许看、不许动」——吞不掉。吞掉 = active tap = WindowServer 每次投递掩码内事件都要等我们回话。这一步没有更便宜的替代路径（调研报告 02/04 把 Carbon、全局监听、私有 CGS 热键全查过一轮），所以「defaultTap」这个决定本身是对的。**但它当时被放进了「一个 handler 升级、整组升级」的统一 tap 里，且 mouseMoved 从第一天就在同一掩码里**——mouseMoved 本来是给 ⌘Tab 切换器收红点用的（初始版注释写明），后来 P-7 又让它兼职「悬停即时显点」。于是 MC 会话期内，每一次鼠标移动都走在内核拦截路径上。这是耦合假设里「属实」的那一半。

**② 真正的错误是把「增量成本」算错了量纲——这已经被后来的实测纠正。** 当年觉得「掩码里多一个 keyDown、多一个 mouseMoved，就是多几次 if 判断」。能耗调研（报告 00）实测打脸：多的是**每一次事件都要唤醒整个进程**（20~30µJ/次），打字相位 67% 的能量来自这里。于是 9/18~9/22 那一周（192bf91、ENERGY-C、G1、G2、adae200）做了连续收口：快捷键全改 Carbon 门铃、滚轮翻转 tap 按需创建销毁、EdgeDock 只听拖拽、点击零唤醒——李工验收「打字 0.1–0.3 满意」。红点这套也早已改成「只在 MC 会话期注册 tap，退出即拆」。所以**今天空闲期滑鼠标的 0.5–0.9，不是这些历史决定的账**：运行时取证实测 tap 已拆干净，剩下的唤醒是「菜单栏 App 天然会被 WindowServer 投递鼠标移动」的被动成本（主线程栈抓到的是系统 AppKit 在处理状态项窗口的 mouseMoved）——这部分任何菜单栏工具都有，量级也在同一档。

**③ 唯一真正「当初做错」的是 MC-R3 的 watch list——而且错在漏了出局机制，不是错在监听本身。** 9/27 为了修「高 churn 应用下 MC 打不开」，让空闲期的窗口创建事件也登记进监听名单，设计假设是「有界、功耗仍为 0」，但出局机制写虚了（查询失败不算出局），名单从 328 涨到 360 只增不减，811 事件每分钟 35 次——这才直接制造了用户报修的「打字/触控板功耗回归」。9/28 已修（45s TTL + 64 上限，测试版 `e837c5f` 已包含）。

**给李工的落点**：这套设计的骨架（点击必须 active、会话期注册、空闲归零）经得起考证且今天仍然必要；需要持续盯的只有两件事——MC-R3 这类「有界」假设必须有**可验收的出局指标**（这次就有：`811 到达计数`、`watch list N 个`），以及 `KeyboardInterceptor` 依赖红点 handler 顺手兜底 ⌘W 的「靠别人副作用」这根脆弱支柱（调研报告 04 已建议补显式声明）。
