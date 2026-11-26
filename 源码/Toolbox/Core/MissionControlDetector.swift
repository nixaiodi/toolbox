import AppKit

class MissionControlDetector: NSObject, ObservableObject {

  @Published var isMissionControlActive: Bool = false

  private var _mcActiveValue: Bool = false
  private let _mcLock = NSLock()
  private var isSleeping = false

  init(dockInspector: DockAXInspector) {
    self.dockInspector = dockInspector
    super.init()
    installSleepObservers()
    installSpaceChangeObserver()
  }

  deinit {
    NSWorkspace.shared.notificationCenter.removeObserver(self)
    pendingActivationTimer?.invalidate()
    pendingActivationTimer = nil
    uninstallAXObserver()
    removeDockRelaunchObserver()
  }

  // MARK: - AXObserver 事件驱动检测（私有 AXExpose 通知）

  private var axObserver: AXObserver?
  private var dockElement: AXUIElement?
  private var pendingActivationTimer: Timer?
  private var axObserverInstalled = false
  private var pendingAXExposeActivation = false
  private var dockLaunchObserver: NSObjectProtocol?

  /// 安装检测：macOS 26+ 用 WindowManager 轮询；旧系统用 Dock AXExpose 通知
  private func installAXObserver() {
    guard !axObserverInstalled else { return }

    if DockAXInspector.usesWindowManager {
      // macOS 26+：Mission Control 由 WindowManager 渲染，Dock AXExpose 通知不再触发。
      // 事件驱动首选：把 AXObserver 注册到 WindowManager 进程的 AXExpose 通知
      // （AX 接口公开，WM 进程同样可注册；若通知触发即纯事件驱动）。
      // 动态间隔兜底轮询：空间切换/刚有活动后 1s，闲置 1 分钟后放宽 3s（能耗优先）。
      Logger.info("Using WindowManager polling for MC detection (macOS 26+)", module: "MCDetect")
      tryInstallWindowManagerAXObserver()
      axObserverInstalled = true
      return
    }

    guard let dockPID = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first?.processIdentifier else {
      Logger.warning("Dock process not found", module: "MCDetect")
      return
    }

    let dockApp = AXUIElementCreateApplication(dockPID)
    self.dockElement = dockApp

    var observer: AXObserver?
    let status = AXObserverCreate(dockPID, axObserverCallback, &observer)
    guard status == .success, let observer = observer else {
      Logger.warning("AXObserverCreate failed (status=\(status))", module: "MCDetect")
      return
    }

    self.axObserver = observer

    // 监听 Dock 的私有 AXExpose 通知（来自 yabai 的实现）
    let notifications = [
      "AXExposeShowAllWindows",
      "AXExposeShowFrontWindows",
      "AXExposeShowDesktop",
      "AXExposeExit"
    ]
    for name in notifications {
      AXObserverAddNotification(observer, dockApp, name as CFString, Unmanaged.passUnretained(self).toOpaque())
    }

    CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
    axObserverInstalled = true
  }

  /// macOS 26+：轮询检测 MC 开关（无公开事件通知可用）
  /// 根因 2 可观测性：MC 激活期探测时若事件流超过 10 分钟无任何事件，
  /// 打一条 INFO 提示事件流疑似静默（只观测不自愈重注册，避免过度工程）。
  private var lastStreamSilenceLogAt: TimeInterval = 0
  private func checkEventStreamHeartbeat() {
    guard isMissionControlActive else { return }
    let last = WindowServerEvents.shared.lastEventAt
    guard last > 0 else { return }
    let now = ProcessInfo.processInfo.systemUptime
    guard now - last > 600, now - lastStreamSilenceLogAt > 600 else { return }
    lastStreamSilenceLogAt = now
    Logger.info("事件流疑似静默（\(Int(now - last))s 无任何窗口事件）", module: "MCDetect")
  }

  private var previousMCLayersPresent = false
  /// 最近一次 MC 开信号时间（F3/811/切空间）——失活确认的余晖，防信号激活后被 layer 漏检误杀
  private var lastMCSignalAt: CFAbsoluteTime = 0
  /// MC 开/关的信号结构（2026-09-18 轮询完全移除，纯事件驱动）：
  /// SkyLight 窗口 create/destroy 事件（主信号，已实证调通）+ 三指手势 tap +
  /// F3/⌃↑/Esc/点击事件直判。无任何 Timer，空闲期零唤醒。
  /// 动态间隔：最近有活动（空间切换/状态跳变）1 分钟内 1s，闲置后放宽 3s（能耗红线：空闲期无常驻高频唤醒）

  /// 廉价检测：Dock / WindowManager 是否持有 exposé 覆盖窗。
  /// DOT-2b：**不要写死 layer 窄区间**——单/双/三屏 MC 覆盖窗 layer 样本不同
  /// （双屏 16–19，单屏另见 19/14/2）。改用「非 Wallpaper 的 WM 窗」：
  /// 关闭态实测 WM 仅 Wallpaper（layer ≈ Int32.min）；MC 一开必多出覆盖窗。
  /// Dock 旧路径仍认 layer 18。
  private func exposeSurfacePresent() -> Bool {
    guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else {
      return false
    }
    let dockPID = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first?.processIdentifier
    let wmPID = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.WindowManager").first?.processIdentifier
    for w in list {
      guard let pid = w[kCGWindowOwnerPID as String] as? pid_t,
            let layer = w[kCGWindowLayer as String] as? Int else { continue }
      let name = w[kCGWindowOwnerName as String] as? String
      let winName = w[kCGWindowName as String] as? String
      if let wmPID, pid == wmPID {
        // Wallpaper 永远在；其余 WM 覆盖窗 = MC/App Exposé 表面
        if winName != "Wallpaper" { return true }
        if layer >= 2, layer <= 19 { return true }
        continue
      }
      if let dockPID, pid == dockPID, layer == 18 { return true }
      if wmPID == nil, name == "WindowManager",
         winName != "Wallpaper", layer >= -100, layer <= 100 {
        return true
      }
    }
    return false
  }




  private func windowManagerPollTick() {
    checkEventStreamHeartbeat()
    let layersNow = exposeSurfacePresent()
    let wasPresent = previousMCLayersPresent
    previousMCLayersPresent = layersNow
    // BUG-2j：层重新出现即清零失活确认计数（电平语义：只有持续消失才失活）
    if layersNow {
      consecutiveAbsentRounds = 0
      // MDI-1：层回来了 → 作废在途的失活复检（避免退出动画抖动被误确认）
      if absentConfirmPending {
        absentConfirmPending = false
        absentConfirmGeneration &+= 1
      }
    }

    if layersNow && !wasPresent {
      // MC 刚打开：跳过稳定性等待，立即完整检测一次
        pendingAXExposeActivation = true
      firstDetectedTime = Date()
      Logger.debug("Exposé surface appeared — activating", module: "MCDetect")
      performCheck()
    } else if !layersNow, wasPresent || isMissionControlActive {
      // DOT-2b：信号激活后 layer 判据可能整场检不出（单屏样本不同）——
      // 不能单靠 layer 灭活。有缩略图 / 刚收到信号则视为仍开着。
      if isMissionControlActive {
        let signalGrace = CFAbsoluteTimeGetCurrent() - lastMCSignalAt < 2.5
        let hasContent = !dockInspector.cachedThumbnailsSnapshot().isEmpty
        if signalGrace || hasContent {
          // MC-R2 会话终止看门狗（事件驱动，无常驻 Timer）：失活被余晖/陈旧缓存
          // 抑制，但 MC 覆盖窗（watched level 2–19 单窗级查询）已连续 3 次全消失
          // → 强制失活（挂死场景：MC 会话未正常终止、会话期 tap 长期残留）。
          // 覆盖窗仍在场（level 命中/不可判）→ 复位计数，不误杀单屏 layer 漏检会话。
          if !signalGrace {
            if isSpaceRebuildWindow {
              // 切桌面重建期免死：切换动画期层样本抖动，只复位不计数
              watchdogSuppressedAbsent = 0
            } else if mcOverlayWindowsGone() == true {
              watchdogSuppressedAbsent += 1
              if watchdogSuppressedAbsent >= 3 {
                watchdogSuppressedAbsent = 0
                Logger.info("会话终止看门狗：MC 覆盖窗连续 3 次全消失而失活被抑制 → 强制失活（摘挂死 tap）", module: "MCDetect")
                deactivateMissionControl()
                return
              }
            } else {
              watchdogSuppressedAbsent = 0
            }
          }
          consecutiveAbsentRounds = 0
          return
        }
      }
      // MC 关闭：电平触发失活（2026-09-20 修复红点残留）——激活状态下见层消失即失活，
      // 不要求边沿：exposeSurfacePresent 短暂抖动会丢掉边沿，退出信号将永久丢失。
      // === MDI-1 根因二修正：事件计数制 → 时间跨度单发确认 ===
      // 病根：旧实现要求「连续 2 次 tick 见层消失」才失活。tick 由 WindowServer 事件
      // 驱动、间隔不定（MC 退出动画会连发一串 surfacesChanged），两次 tick 可能只隔
      // 几十毫秒，**门限形同虚设**；且该路径直接调 deactivateMissionControl() 而
      // **不打任何日志**——实证（测试角色独立复算，2026-09-28）：72 次 `RedDot
      // session end` 中 **65 次**前 0.5s 内无任何 MC probe、其中 **61 次**会话
      // 中途还有过 probe（= 会话被中途打断，根因二规模比初版估计更大），即由这条
      // 静默路径结束（`Mission Control deactivated` 计数 = 0）。
      // 会话 2–4s 被拆建一次 → 红点闪灭 + ⌘W 查询撞上不同会话（S2/S3 的抖动来源）。
      // 改为：首次见层消失 → 起一次 +0.6s 单发复检（**非常驻 Timer**，R1 不变），
      // 复检时独立重采 exposeSurfacePresent() + mcOverlayWindowsGone()，仍确认消失
      // 才失活。跨 ≥0.6s 的确认窗能吸收退出动画的整段抖动。
      scheduleAbsentConfirmationIfNeeded()
    } else if layersNow && isMissionControlActive {
      // MC 持续打开：跳过 AX 遍历（布局由 hover 短缓存负责刷新）
    } else if !layersNow && !isMissionControlActive {
      // MC 持续关闭：跳过
    } else {
      // 兜底：状态不一致（layer 已在但未激活）——视为 pending 豁免稳定性双轮，
      // 红点尽快出现（2026-09-18 用户反馈）；布局未稳的短暂偏差靠 hover 实时刷新自愈
      pendingAXExposeActivation = true
      if firstDetectedTime == nil { firstDetectedTime = Date() }
      performCheck()
    }
  }

  /// macOS 26+：事件驱动首选——把 AXObserver 注册到 WindowManager 进程的 AXExpose
  /// 通知（AX 接口公开，WM 进程同样可注册；此前只对 Dock 注册过，26+ Dock 通知失效）。
  /// 注册失败/通知不触发时由动态间隔兜底轮询覆盖，零功能风险。
  /// （李工 2026-09-18：私有/底层 API 放开，能耗优先，事件信号能用就用。）
  private func tryInstallWindowManagerAXObserver() {
    guard axObserver == nil else { return }
    guard let wmPID = NSRunningApplication.runningApplications(
      withBundleIdentifier: "com.apple.WindowManager").first?.processIdentifier else {
      Logger.info("MC detect: WindowManager process not found — polling fallback", module: "MCDetect")
      return
    }
    let wmApp = AXUIElementCreateApplication(wmPID)
    var observer: AXObserver?
    let status = AXObserverCreate(wmPID, axObserverCallback, &observer)
    guard status == .success, let observer = observer else {
      Logger.info("MC detect: WM AXObserverCreate failed (status=\(status)) — polling fallback", module: "MCDetect")
      return
    }
    var installedAny = false
    for name in ["AXExposeShowAllWindows", "AXExposeShowFrontWindows", "AXExposeShowDesktop", "AXExposeExit"] {
      if AXObserverAddNotification(observer, wmApp, name as CFString, Unmanaged.passUnretained(self).toOpaque()) == .success {
        installedAny = true
      }
    }
    guard installedAny else {
      Logger.info("MC detect: WM AXExpose notifications rejected — polling fallback", module: "MCDetect")
      return
    }
    self.axObserver = observer
    self.dockElement = wmApp
    CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
    Logger.info("WM AXExpose observer installed — event-driven MC detection armed", module: "MCDetect")
  }

  /// MC-R2 看门狗判据：watched 宿主窗中是否已无任何在屏的宿主 layer 2–19 覆盖窗。
  /// 必须核对宿主进程 + 在屏状态，防止非宿主悬浮窗（level 3–19）或已退屏窗口把
  /// overlayGone 卡在 false，导致 isMCActive 长期卡死。
  /// 信号不可用 / watched 空 / 查询失败 → nil（不判，看门狗不计数）。
  private func mcOverlayWindowsGone() -> Bool? {
    guard MCWindowSignal.shared.isAvailable else { return nil }
    MCWindowSignal.shared.probe()
    let wids = WindowServerEvents.shared.watchedWidsSnapshot()
    guard !wids.isEmpty else { return nil }
    if let hostOverlayAlive = WindowServerEvents.shared.activeHostMCOverlayExists(in: wids) {
      return !hostOverlayAlive
    }
    return nil
  }

  /// MC-R2 看门狗计数：失活被抑制期间「覆盖窗全消失」的连续次数（事件驱动 tick）
  private var watchdogSuppressedAbsent = 0

  /// 切桌面重建窗口（需求 8，v5）：切桌面后 4s 内看门狗免死——切换动画期
  /// 覆盖窗层样本抖动，看门狗误杀会话=旧桌面红点残留的另一入口。
  private var lastSpaceRebuildAt: TimeInterval = 0
  private var isSpaceRebuildWindow: Bool { CFAbsoluteTimeGetCurrent() - lastSpaceRebuildAt < 4.0 }

  // MARK: - v7.1 入口布防（SLS 空间 ID 跨会话比对，取代通知标志位方案）

  /// 上次 MC 会话结束时所在 SLS 空间 ID（nil = 未取到 / SLS 不可用 / 取到 0）。
  /// 下次 MC 激活时与当前空间比：**都有效且不同** = 用户在会话外真实切过桌面 →
  /// 新会话首批播种必然混入上个空间的旧节点（14:09 实证 8 条 = uu远程 + 旧 7 条）
  /// → 入口布防（armEntrySpaceFilter）先于 setMCSnapshot。相同（同桌面重开）或
  /// 任一侧无效应答 → 不布防，保持 v2.1.2 基线零延迟。
  /// 为什么采「退出时所在空间」而非任务书原定的「进入时所在空间」：上个会话内切过
  /// 桌面时（进入在 d1、退出在 d2），进入采样会让下次在同一桌面重开被误判"切过"
  /// → 误布防 → 3.5s 无红点（用户明令不可接受的回归类）。退出采样天然正确。
  /// v7.2：研究代理警告 SLSGetActiveSpace 在 MC 期可能返回系统空间（iso2 错杀
  /// 疑似根因）——本会话无法真机验证（CLI 无辅助功能权限打不开 MC）。故：
  /// 符号解析不到 / 返回 0 → 直接放弃入口布防（降级为 v2.1.2 基线，漏 path 由
  /// W1 常开兜）；每次激活把 prev/cur 两个 ID 打 INFO，真机测试靠这行判定这路
  /// 走不走得通，走不通就改纯内容比对方案。
  private var lastSessionSpace: Int64?

  /// MDI-1 根因一（2026-09-28）：**只在 MC 关闭期**采样的真实桌面空间 ID。
  /// 病根：`MCWindowSignal.activeSpaceID` 读的是 SLS 活动空间，而 MC 打开期间该
  /// 读数等于 **Expose 空间 ID**（本机实测 334，真实桌面为 1）。旧代码在 MC
  /// 激活瞬间采样 currentSpace（:576）= 334，与退出时采的 lastSessionSpace（=1）
  /// 一比 → 1≠334 → 误判「用户在会话外切过桌面」→ 布防。
  /// 实证（2026-09-28 日志）：`Entry filter armed` 18 次，**全部**为 1→334 / 334→1，
  /// 日志中从未出现第三个空间 ID = 当日真实桌面切换 0 次，18 次全是误布防；
  /// 且 349 次 `Space gate: no fresh entries` 全落在这 18 个误布防会话内，
  /// 误布防组空快照率 78% vs 未布防组 52% → 红点不显示的直接原因。
  /// 修法：把两个比对项都改成**关闭期读数**（永不含 Expose 空间），并保留
  /// lastSessionSpace 原字段以最小化改动面。判据本身（都有效且不同才布防）不变，
  /// 真实切桌面（1↔2）仍会布防 → DOT-3 行为不回退。
  private var lastClosedSpace: Int64?

  /// MDI-1 F-B：**MC 打开期见过的空间 ID 黑名单**（= Expose 空间 ID 等不可信读数）。
  /// 这是「拒绝把不可信值落库」的最后一道闸——比时间隔离更稳，因为不依赖时序。
  /// 来源：MC 激活期间每次采样（此时读数必为 Expose 空间，实测 334）都记入；
  /// 落值前查黑名单，命中即拒绝。这样即便退出通知与 1.2s 延迟采样发生任何竞态、
  /// 即便隔离窗被绕过，也不可能把 334 写进 lastClosedSpace/lastSessionSpace。
  private var spaceIDsSeenDuringMC: Set<Int64> = []
  /// MDI-2（2026-09-30）：真实空间清单（type 0/1 用户/全屏空间，来自
  /// SLSCopyManagedDisplaySpaces）——「读数是否真实桌面」的判官。增量并入。
  private var realSpaceInventory: Set<Int64> = []
  /// MDI-2：各屏当前桌面空间并集（C3）——C2 逐窗归属闸的当前集。
  /// 只在事件点刷新（引擎启动/MC 激活/切桌面/空闲切空间），零轮询。
  private var curDesktopSpaces: Set<Int64> = []

  /// 关闭期采样被 MC 信号余晖挡下时的单发补采标记（防重复排程；非常驻 Timer）
  private var closedSpaceRetryPending = false
  /// 补采深度上限：严格有界（R1：不产生无界工作链）。2 次即 5.2s 覆盖余晖。
  private var closedSpaceRetryDepth = 0

  /// 仅在 MC **未激活**时调用：采到的就是真实桌面 ID（MC 期的 Expose ID 被排除）。
  /// 三重守卫（全部非时序判据，「宁可少布防、不可误布防」）：
  /// (a) 状态不为激活；(b) 屏上无 MC 覆盖窗；(c) 值不在 MC 期 ID 黑名单里。
  /// (b) 必须存在——activeSpaceDidChange 在 **MC 打开瞬间**也会发（F9），那一刻
  /// isMissionControlActive 尚未翻转，只靠 (a) 会把 Expose 空间 ID 采进来。
  /// (c) 是不依赖时序的最后一道闸（F-B）：只在 MC 期出现过的 ID 永不可信。
  /// exposeSurfacePresent 是纯屏上枚举（非 AX 遍历、非轮询），只在空间切换事件里调用。
  private func sampleClosedSpaceIfIdle(reason: String) {
    guard !isMissionControlActive, !getMCActive() else { return }
    // 「MC 正在打开」的间接标志也要挡：MC 打开瞬间会同时发 activeSpaceDidChange，
    // 而那一刻 isMissionControlActive 尚未翻转、exposeSurfacePresent 可能因动画
    // 瞬时为 false → 会读到 Expose 空间 ID 而黑名单此时还没收进它（录入发生在
    // 激活确认之后）→ 原 bug 复现。用「最近 MC 信号」+「pending 激活」两道挡板。
    let signalRecent = CFAbsoluteTimeGetCurrent() - lastMCSignalAt < 2.5
    if signalRecent || pendingAXExposeActivation {
      // DOT-3 保护：真实切桌面可能恰好落在这个余晖窗内，不能简单丢弃——
      // 补一次单发复采样（+2.6s，越过余晖），保证 lastClosedSpace 仍能跟上
      // 真实桌面切换（否则 prev 过期 → 切桌面判不出 → DOT-3 退化）。
      // 深度严格有界（最多 2 次 = 5.2s），绝不形成无界工作链（R1）。
      guard !closedSpaceRetryPending, closedSpaceRetryDepth < 2 else { return }
      closedSpaceRetryPending = true
      closedSpaceRetryDepth += 1
      let depth = closedSpaceRetryDepth
      Logger.info("Closed-space sample deferred (MC signal grace, \(reason)) — one-shot retry \(depth)/2 in 2.6s", module: "MCDetect")
      DispatchQueue.main.asyncAfter(deadline: .now() + 2.6) { [weak self] in
        guard let self, !self.isSleeping else { return }
        self.closedSpaceRetryPending = false
        self.sampleClosedSpaceIfIdle(reason: "deferred retry: \(reason)")
        // 余晖已过且采样成功 → 复位深度，供下一次真实切桌面使用
        if !self.isMissionControlActive, !self.getMCActive() {
          self.closedSpaceRetryDepth = 0
        }
      }
      return
    }
    closedSpaceRetryDepth = 0
    guard !exposeSurfacePresent() else { return }
    guard let space = MCWindowSignal.shared.activeSpaceID(cid: CGS_CONNECTION) else { return }
    // MDI-2（2026-09-30）：清单校验优先——读数 ∈ 真实空间清单（type 0/1）时
    // 一定是真实桌面 ID，直接采信。黑名单只应包含清单外 ID（Expose/系统空间），
    // 二者不再冲突；这修掉了「真实桌面 28/26 被 MC 期读数拉黑 → 关闭期采样
    // 永久被拒 → 入口布防永不触发（prev=1 cur=1）→ 多桌面串扰」的根因。
    if !realSpaceInventory.isEmpty, realSpaceInventory.contains(space) {
      if lastClosedSpace != space {
        Logger.info("Closed-space sample updated: \(lastClosedSpace.map(String.init) ?? "nil")→\(space) (inventory-validated, \(reason))", module: "MCDetect")
      }
      lastClosedSpace = space
      return
    }
    guard !spaceIDsSeenDuringMC.contains(space) else {
      Logger.info("Closed-space sample REJECTED — space \(space) is on the MC-period (Expose) ID blacklist (\(reason))", module: "MCDetect")
      return
    }
    if lastClosedSpace != space {
      Logger.info("Closed-space sample updated: \(lastClosedSpace.map(String.init) ?? "nil")→\(space) (\(reason))", module: "MCDetect")
    }
    lastClosedSpace = space
  }

  /// MC 激活期间记录当前 SLS 空间读数进黑名单（此时读数 = Expose 空间 ID）。
  /// **安全阀**：若该 ID 已经是我们从**关闭期**信任采样得到的真实桌面 ID
  /// （lastClosedSpace），则绝不拉黑——否则一旦 MC 期某次读到的是真实桌面 ID，
  /// 就会把该桌面永久拉黑，导致以后切到它时 `lastClosedSpace` 永不更新 →
  /// 真实切桌面判不出 → DOT-3 退化。加了这道阀门后，黑名单实际只会收进
  /// 「从未在关闭期见过」的 ID，即 Expose 空间本身，判据精确。
  private func recordMCSpaceReadingForBlacklist() {
    guard let space = MCWindowSignal.shared.activeSpaceID(cid: CGS_CONNECTION) else { return }
    // MDI-2（2026-09-30 真机推翻 F-B 前提）：macOS 27.0.1 (26A434) 上 MC 打开期
    // SLSGetActiveSpace 返回的是**真实桌面 ID**（实测 28/26，均在真实空间清单内），
    // 不是 Expose 虚拟空间。读数 ∈ 清单 → 绝不拉黑——否则真实桌面被毒化，
    // 关闭期采样永久被拒 → 入口布防永不触发 → 多桌面串扰（2026-09-30 报修根因）。
    // 清单外读数（真 Expose/系统空间）仍按 F-B 拉黑，老 build 行为保留。
    if !realSpaceInventory.isEmpty, realSpaceInventory.contains(space) {
      return
    }
    guard space != lastClosedSpace else {
      Logger.info("MC-period reading \(space) matches trusted closed-state sample — NOT blacklisted", module: "MCDetect")
      return
    }
    if !spaceIDsSeenDuringMC.contains(space) {
      spaceIDsSeenDuringMC.insert(space)
      Logger.info("Recorded MC-period space ID \(space) into blacklist (Expose reading — never trusted as closed-state sample)", module: "MCDetect")
    }
  }

  /// MDI-2（2026-09-30）：刷新真实空间清单 + 各屏当前桌面空间（C3），并推送给
  /// DockAXInspector 作 C2 逐窗归属闸的当前集。**只在事件点调用**（引擎启动 /
  /// MC 激活 / 切桌面 / 空闲切空间），无轮询、无常驻定时器（R1）。
  /// 自校验：每屏 Current Space 必须 ∈ 真实空间清单（type 0/1）——某屏读数被
  /// Expose/系统空间污染（老 build 行为）时弃用该屏读数；全部被污染 → 本次
  /// 刷新失败 → 闸进入陈旧态（只放不剔），绝不拿污染集去剔窗口（宁漏勿错杀）。
  /// 另并入 activeSpaceID 读数（∈ 清单才信）：2026-09-30 真机实证当前 build
  /// 上 MC 期该读数 = 真实当前桌面，可覆盖「managed spaces Current Space 在
  /// MC 内切桌面后滞后」的场景（并集只会多放行，绝不误杀）。
  private func refreshSpaceInventory(reason: String) {
    guard let inv = MCWindowSignal.shared.managedDisplaySpaces(cid: CGS_CONNECTION) else {
      Logger.info("Space inventory refresh FAILED (api) — C2 闸保持陈旧（只放不剔），行为回退 DOT-3 现状 (\(reason))", module: "MCDetect")
      dockInspector.noteSpaceTransition()
      return
    }
    realSpaceInventory.formUnion(inv.realSpaces)
    var validatedCurrent = inv.currentSpaces.filter { realSpaceInventory.contains($0) }
    if let active = MCWindowSignal.shared.activeSpaceID(cid: CGS_CONNECTION),
       realSpaceInventory.contains(active) {
      validatedCurrent.insert(active)
    }
    if validatedCurrent.isEmpty {
      Logger.info("Space inventory: current spaces all unvalidated (read=\(inv.currentSpaces.sorted())) — C2 闸陈旧 (\(reason))", module: "MCDetect")
      dockInspector.noteSpaceTransition()
      return
    }
    curDesktopSpaces = validatedCurrent
    Logger.info("Space inventory: cur=[\(curDesktopSpaces.sorted().map(String.init).joined(separator: ","))] real=[\(realSpaceInventory.sorted().map(String.init).joined(separator: ","))] rawCur=[\(inv.currentSpaces.sorted().map(String.init).joined(separator: ","))] (\(reason))", module: "MCDetect")
    dockInspector.updateCurrentDesktopSpaces(curDesktopSpaces)
  }

  /// 三指上滑 / F3 / ⌃↑ / 811 突发 / 切空间 直连：打开 MC 的主路径——
  /// 触发即 arm 突发扫描窗 + **信号优先**立即检测（不等 layer 判据跟上）。
  /// DOT-2b：单屏覆盖窗少、layer 样本与双屏不同，仅靠 layer 边沿会整场漏检。
  func armBurstFromKey() {
    guard !isSleeping else { return }
    cancelAbsentConfirmationForActivation()   // F-A：开 MC 信号即作废在途失活复检
    lastMCSignalAt = CFAbsoluteTimeGetCurrent()
    armBurstScan()
    // 信号 = MC 在开：置 pending → performCheck 走 assumeExpose，跳过 largeSizes 门闩
    pendingAXExposeActivation = true
    if firstDetectedTime == nil { firstDetectedTime = Date() }
    if DockAXInspector.usesWindowManager {
      windowManagerPollTick()
      // layer 可能尚未升窗：再打一枪，由 pending 驱动 assumeExpose
      performCheck()
    } else {
      schedulePendingActivation()
    }
  }

  /// MC 激活期间按 Esc：系统必然关闭 MC → 直接判定关闭（事件驱动，不等探测）。
  /// 未激活时 Esc 无意义，静默返回。
  func dismissViaEscape() {
    guard !isSleeping, isMissionControlActive else { return }
    Logger.debug("Esc during MC active — instant deactivation (event-driven)", module: "MCDetect")
    deactivateMissionControl()
  }

  /// MC 激活期间点击左键（可能退出 MC）→ 探测 + 禁画自愈。
  /// - Note: 职责拆分（2026-09-23）。**不要 0.35s 过早 restore**——退出动画期
  ///   isMissionControlActive 仍为 true，提前补画会造成「点完还有零点几秒残留」。
  ///   仅 1.0s 兜底（点击并未退出时解禁）；真正退出由 layer 消失 → endSession 收口。
  func probeAfterDismissalAction() {
    guard !isSleeping, isMissionControlActive else { return }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
      guard let self, !self.isSleeping, self.isMissionControlActive else { return }
      self.windowManagerPollTick()
    }
    // 1.0s：MC 仍在 = 本次点击并未退出 → 解除禁画
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
      guard let self, !self.isSleeping, self.isMissionControlActive else { return }
      self.onDismissProbeStillActive?()
    }
  }

  /// WindowServer 事件源（SkyLight 连接通知）回报：MC 覆盖层有变化。
  /// 纯事件驱动：MC 开/关由窗口 create/destroy 事件触发探测，不再依赖轮询发现。
  /// 布局重建后回调（方案 E-③：宿主补 hover）
  var onSnapshotRebuilt: (() -> Void)?

  func surfacesChangedFromWindowServer() {
    windowManagerPollTick()
    // 方案 E-③（2026-09-23 用户「碰顶部就好」机制自动化）：
    // 布局变化 = 全量重建花名册（invalidate + 立即重扫），重建后补 hover。
    // 仅 MC 激活期执行——未开 MC 零扫描（用户红线）。
    if isMissionControlActive {
      dockInspector.invalidateCache()
      dockInspector.refreshSnapshotNow { [weak self] in
        self?.onSnapshotRebuilt?()
      }
    }
  }

  /// 突发扫描窗（2026-09-21 体验修正）：开 MC 信号（F3/⌃↑/三指/切空间）到达后
  /// 2s 内以 0.15s 密集扫描（信号后的即时探测往往太早——MC 动画尚未出层，
  /// 旧实现在这里被节流拖慢了开 MC）；窗口过后若未检测到 MC 则完全停止扫描。
  /// 非激活且无突发 = 0 扫描（打字零功耗）。
  private var burstScanUntil: TimeInterval = 0

  /// arm 突发扫描（2026-09-22）：信号后定时补扫（0.15–1.8s 六次）——
  /// 不依赖事件流的跟进，覆盖 MC 动画出层全程。
  private func armBurstScan() {
    burstScanUntil = CFAbsoluteTimeGetCurrent() + 2.0
    burstProbeGeneration += 1
    let gen = burstProbeGeneration
    for delay in [0.15, 0.3, 0.5, 0.8, 1.2, 1.8] {
      DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
        guard let self, !self.isSleeping, self.burstProbeGeneration == gen else { return }
        if DockAXInspector.usesWindowManager {
          self.windowManagerPollTick()
        }
      }
    }
  }

  private var burstProbeGeneration = 0

  /// 动态节流（2026-09-21 打字功耗归因 + 体验修正）：
  /// - MC 激活期：0.15s（红点跟手、退出即时）
  /// - 突发窗（信号后 2s）：0.15s（MC 秒开）
  /// - 其余空闲：不扫描（打字 0 功耗；IME 候选窗等窗口事件直接忽略）
  var surfacesThrottleInterval: TimeInterval {
    if isMissionControlActive { return 0.15 }
    if CFAbsoluteTimeGetCurrent() < burstScanUntil { return 0.15 }
    return 3600
  }

  /// 监听 MC 宿主进程重启（crash / killall），自动重新安装检测
  private func installDockRelaunchObserver() {
    guard dockLaunchObserver == nil else { return }
    let hostBundleID = DockAXInspector.usesWindowManager ? "com.apple.WindowManager" : "com.apple.dock"
    dockLaunchObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main
    ) { [weak self] notification in
      guard let self = self, !self.isSleeping else { return }
      guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
            app.bundleIdentifier == hostBundleID else { return }
      Logger.info("MC host relaunched (\(hostBundleID) PID=\(app.processIdentifier)), reinstalling detection", module: "MCDetect")
      self.uninstallAXObserver()
      DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
        self.installAXObserver()
      }
    }
  }

  /// 卸载 AXObserver / 停止轮询
  private func uninstallAXObserver() {
    if let observer = axObserver {
      CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
    }
    axObserver = nil
    dockElement = nil
    axObserverInstalled = false
  }

  /// 移除 Dock 重启监听器
  private func removeDockRelaunchObserver() {
    if let observer = dockLaunchObserver {
      NSWorkspace.shared.notificationCenter.removeObserver(observer)
      dockLaunchObserver = nil
    }
  }

  /// AXObserver 回调
  fileprivate func handleAXNotification(_ notification: String) {
    guard !isSleeping else { return }

    switch notification {
    case "AXExposeShowAllWindows", "AXExposeShowFrontWindows", "AXExposeShowDesktop":
      // MC 打开，延迟检查等待动画完成
      schedulePendingActivation()
    case "AXExposeExit":
      // MC 退出
      deactivateMissionControl()
    default:
      break
    }
  }

  private func schedulePendingActivation() {
    pendingActivationTimer?.invalidate()
    cancelAbsentConfirmationForActivation()   // F-A：排程激活即作废在途失活复检
    pendingAXExposeActivation = true
    firstDetectedTime = Date()
    pendingActivationTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: false) { [weak self] _ in
      guard let self = self, !self.isSleeping else { return }
      self.performCheck()
    }
  }

  private func deactivateMissionControl() {
    pendingActivationTimer?.invalidate()
    pendingActivationTimer = nil
    pendingAXExposeActivation = false
    consecutiveAbsentRounds = 0   // BUG-2j：失活即清零确认计数（其他路径触发失活同样复位）
    absentConfirmPending = false  // MDI-1：作废在途复检（已在失活，避免二次触发）
    absentConfirmGeneration &+= 1
    watchdogSuppressedAbsent = 0  // MC-R2：失活即清零看门狗计数
    dockInspector.cancelScheduledRefresh()   // 退出后取消在途延迟重遍历（防脏缓存复活）

    if isMissionControlActive {
      previousState = false
      setMCActive(false)
      consecutiveInactiveCount = 0   // P-8：失活即复位，避免影响下一轮激活判定
      dockInspector.clearMCSnapshot()
      hasDetectedThumbnails = false
      previousThumbFrames = []
      stableFrameCount = 0
      firstDetectedTime = nil

      DispatchQueue.main.async { [weak self] in
        guard let self = self else { return }
        self.isMissionControlActive = false
        self.onMissionControlDeactivated?()
      }
    }
  }

  // MARK: - 睡眠/唤醒

  private func installSleepObservers() {
    let center = NSWorkspace.shared.notificationCenter
    center.addObserver(self, selector: #selector(systemWillSleep), name: NSWorkspace.willSleepNotification, object: nil)
    center.addObserver(self, selector: #selector(systemDidWake), name: NSWorkspace.didWakeNotification, object: nil)
  }

  @objc private func systemWillSleep() {
    isSleeping = true
    pendingActivationTimer?.invalidate()
    pendingActivationTimer = nil
    pendingAXExposeActivation = false
    uninstallAXObserver()
    removeDockRelaunchObserver()
  }

  @objc private func systemDidWake() {
    isSleeping = false
    installAXObserver()
    installDockRelaunchObserver()
  }

  // MARK: - P-8：空间切换即时失活（事件驱动，双保险之一）

  /// 进出 MC 历史上都会触发 activeSpaceDidChangeNotification。2026-09-27 真机实证
  /// （macOS 27.0 beta）：**MC 打开不触发**（激活前后无本通知）；**MC 退出会触发
  /// 一次**（实测 0.1~1.2s 后到达，此时我们的失活检测已完成、isMCActive=false）。
  /// 该通知无法区分「退出 MC」与「真实切桌面」——评审已证（开/关 MC 自身就发通知，
  /// 历史伪影累累），故 v7.1 起入口布防**不再用通知标志位**，改用 SLS 活动空间 ID
  /// 跨会话比对（见 lastSessionSpace）；本通知只保留失活/重建等原有语义。
  private func installSpaceChangeObserver() {
    NSWorkspace.shared.notificationCenter.addObserver(
      self, selector: #selector(activeSpaceDidChange),
      name: NSWorkspace.activeSpaceDidChangeNotification, object: nil
    )
  }

  @objc private func activeSpaceDidChange() {
    guard !isSleeping else { return }
    Logger.info("Space changed (MC active=\(isMissionControlActive))", module: "MCDetect")
    if isMissionControlActive {
      // 需求 6（MC 内切桌面，2026-09-24）：立即清旧快照 + 重建新桌面窗口列表，
      // 保持会话激活不误 endSession——旧桌面残留窗不得误画/误关。
      let layersPresent = exposeSurfacePresent()
      if !layersPresent {
        // 可能是切换动画期层短暂消失；信号余晖内或重建窗口内则不灭（不误 endSession）
        let signalGrace = CFAbsoluteTimeGetCurrent() - lastMCSignalAt < 2.5 || isSpaceRebuildWindow
        let hasContent = !dockInspector.cachedThumbnailsSnapshot().isEmpty
        if !signalGrace && !hasContent {
          deactivateMissionControl()
          return
        }
      }
      refreshForSpaceSwitch()
      return
    }
    // MC-R2 需求 7：空闲期切空间不再强制 MC 探测（exposeSurfacePresent 全扫 +
    // AX 遍历 + 假激活风险——假会话正是挂死 tap 的入口）。延迟 0.4s 先轻查
    //（屏上枚举）确认 MC 覆盖窗在场才 arm；普通切桌面无覆盖窗 → 零探测。
    // MC 激活期的切桌面刷新（需求 6）不受影响（上方已 return）。
    // MDI-1 根因一：这是「真实切桌面」最权威的信号——空闲期收到它即更新关闭期
    // 空间样本，供下次入口布防比对（绝不在 MC 打开期采样）。
    sampleClosedSpaceIfIdle(reason: "idle space change")
    // MDI-2：空闲切桌面同样刷清单（C2 当前集保持新鲜，下次开 MC 即用）
    dockInspector.noteSpaceTransition()
    refreshSpaceInventory(reason: "idle space change")
    if DockAXInspector.usesWindowManager {
      spaceLeadingEdgeLightProbe()
    }
  }

  /// MC-R2：空闲期空间切换前沿 → 延迟 0.4s 轻查确认 MC 覆盖窗已出现才全量探测。
  /// 覆盖窗未在场（普通切桌面）→ 直接返回，零 AX 遍历零假激活。
  func spaceLeadingEdgeLightProbe() {
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
      guard let self, !self.isSleeping, !self.isMissionControlActive else { return }
      guard self.exposeSurfacePresent() else { return }
      Logger.info("Space leading edge + MC 覆盖窗在场 → MC 探测", module: "MCDetect")
      self.armBurstFromKey()
    }
  }

  /// SkyLight 空间切换前沿（1329/1401）——MC 激活期信号优先立即探测（需求 6/
  /// 信号余晖不变）；空闲期走轻查门闩（需求 7：普通切桌面零探测）。
  func spaceLeadingEdgeFromWindowServer() {
    guard !isSleeping else { return }
    if isMissionControlActive || getMCActive() {
      armBurstFromKey()
      return
    }
    if DockAXInspector.usesWindowManager {
      spaceLeadingEdgeLightProbe()
    }
  }

  /// MC 激活期切桌面（需求 8，李工模型）：beginSpaceRebuild 冻结指纹 + 清缓存挂起
  /// + 起盲窗与有界探测（0.5s 间隔 ≤7 次）；闸三规则在 admitSeed 单咽喉执行——
  /// 空结果/与切换前指纹相同（= 旧桌面滞后数据）丢弃，内容不同（= 新桌面真数据）
  /// 立即收下并解除盲窗，3.5s 上限信任一次。恢复常规鼠标监控（需求 2/3 语义）。
  private func refreshForSpaceSwitch() {
    Logger.info("MC 激活期切桌面 → 废弃快照并重建当前桌面窗口列表", module: "MCDetect")
    // MDI-2：切桌面 → C2 当前集判陈旧（旧桌面集绝不能用来剔新桌面窗），
    // 立即刷新清单；刷新失败则闸保持陈旧 = 只放不剔（回退 DOT-3 现状，绝不误杀）。
    dockInspector.noteSpaceTransition()
    refreshSpaceInventory(reason: "mc in-session space switch")
    lastMCSignalAt = CFAbsoluteTimeGetCurrent()   // 重建期不被 layer 漏检误杀
    lastSpaceRebuildAt = CFAbsoluteTimeGetCurrent()   // 看门狗免死窗口开启
    dockInspector.beginSpaceRebuild()
    dockInspector.refreshSnapshotNow { [weak self] in
      self?.onSnapshotRebuilt?()
    }
  }

  /// v7.1 入口布防消费（MC 激活瞬间，**必须在 setMCSnapshot 之前**——首批
  /// 混合内容要过剔除闸）。判据 = SLS 活动空间 ID 跨会话比对：上次会话退出时
  /// 所在空间与当前空间都有效且不同 = 用户在会话外真实切过桌面 → armEntrySpaceFilter。
  /// 相同（同桌面重开）/ 任一侧无效应答（SLS 不可用、取值 0）→ 不布防，直接
  /// setMCSnapshot，行为与 v2.1.2 逐字节一致（零延迟零回归）。
  /// 不采用 activeSpaceDidChange 通知标志位的原因：开/关 MC 自身就发该通知
  /// （评审实证：11:31 打开伪影 + 16 条退出伪影），通知无法区分真假切换。
  private func consumeEntrySpaceFilter() {
    // === MDI-1 根因一：此处**绝不读 SLS** ===
    // 旧实现在这里（MC 已打开）读 activeSpaceID，读到的是 Expose 空间 ID（实测
    // 334）而非桌面 ID（1）→ 与 lastSessionSpace(1) 一比就误判「切过桌面」。
    // 现在两个比对项**都只来自 MC 关闭期采样**，永不含 Expose 空间 ID：
    //   prev = lastSessionSpace（上次会话退出、MC 退干净之后采样）
    //   cur  = lastClosedSpace（进入本次 MC 之前最后一次关闭期采样）
    // 判据不变：两者都有效且不同才布防 → 真实切桌面（1↔2）仍布防，DOT-3 不回退。
    let prevSpace = lastSessionSpace
    let curSpace = lastClosedSpace
    Logger.info("Entry filter check: prev=\(prevSpace.map(String.init) ?? "nil") cur=\(curSpace.map(String.init) ?? "nil") (both sampled while MC closed)", module: "MCDetect")
    guard let oldSpace = prevSpace, let newSpace = curSpace else {
      Logger.info("Entry filter skipped — closed-space sample unavailable (fallback: no entry arming)", module: "MCDetect")
      return
    }
    if oldSpace == newSpace {
      Logger.debug("Entry filter skipped — same space as last session (space \(newSpace))", module: "MCDetect")
      return
    }
    _ = dockInspector.armEntrySpaceFilter(spaceFrom: oldSpace, spaceTo: newSpace)
  }

  // MARK: - MC 状态管理

  func setMCActive(_ active: Bool) {
    _mcLock.lock()
    _mcActiveValue = active
    _mcLock.unlock()
    if !active {
      // === MDI-1 根因一修正：会话结束**不读 SLS**，只取最近一次关闭期可信样本 ===
      // 旧实现在此同步读 SLS，而本调用发生在失活判定瞬间、MC 退出动画尚未走完，
      // 此刻 activeSpaceID 仍可能返回 Expose 空间 ID（334）→ 原 bug。
      // 现在改为「取最近一次关闭期采样值」（与 lastClosedSpace 共用同一来源，
      // 完全不读 SLS → 时序竞态在结构上不可能发生；这是 Lead 提的隔离窗/两次一致
      // 采样之外的更强形式）。
      //
      // 为什么基准必须在这里（会话结束）固化，不能推迟到下次激活时再取：
      // 若推到激活时取 lastClosedSpace，则「用户空闲期切到桌面 2 再开 MC」时
      // lastClosedSpace 早已是 2，prev==cur → 永不布防 → DOT-3 回退（旧空间
      // AX 节点滞留 6.4~42.7s 会真的残留红点）。在会话结束固化 prev=1，之后
      // 空闲切桌面把 cur 更新为 2，下次激活才判得出 1≠2。
      lastSessionSpace = lastClosedSpace
    }
  }

  func getMCActive() -> Bool {
    _mcLock.lock()
    defer { _mcLock.unlock() }
    return _mcActiveValue
  }

  var onMissionControlActivated: (() -> Void)?
  var onMissionControlDeactivated: (() -> Void)?
  /// 点击后 1.0s 探测发现 MC 仍在（点击未真正退出 MC）→ 宿主据此清除预测性抑制
  var onDismissProbeStillActive: (() -> Void)?

  private var previousState: Bool = false
  private let dockInspector: DockAXInspector
  private var consecutiveInactiveCount: Int = 0
  private let deactivationRounds: Int = 3
  /// BUG-2j：连续"层消失"轮数（保留：用于抑制重复排程复检）
  private var consecutiveAbsentRounds: Int = 0
  /// MDI-1 根因二：失活确认的**时间跨度**（原 deactivationConfirmRounds=2 的语义是
  /// 「2 次事件 tick」，而 tick 间隔由 WindowServer 事件决定、可能仅几十毫秒，
  /// 形同虚设）。0.6s 与需求 §4 给出的下限一致，跨得住 MC 退出动画整段抖动。
  private let deactivationConfirmInterval: TimeInterval = 0.6
  /// 单发复检的世代号：新 tick/新激活到来即作废在途复检（无常驻 Timer）
  private var absentConfirmGeneration: UInt64 = 0
  /// 在途复检的标记：true 时不再重复排程（同一次「层消失」只排一次）
  private var absentConfirmPending = false

  /// F-A 修正：激活路径必须作废在途的失活复检。
  /// 缺了它会出现：tick 见层消失 → 排程 gen=5 复检 → 0.6s 内用户重开 MC
  /// → 复检照常触发 → 若此刻 exposeSurfacePresent 瞬时 false（正是根因二的
  /// 抖动本身）→ 秒杀刚开的新会话 → 该会话无红点 = S1 复现。
  /// 三个激活入口（armBurstFromKey / schedulePendingActivation / performCheck
  /// 判定激活）与 startDetection 均须调用。
  private func cancelAbsentConfirmationForActivation() {
    absentConfirmPending = false
    absentConfirmGeneration &+= 1
  }

  /// 起一次 +0.6s 的失活复检（单发 DispatchQueue，非常驻 Timer → R1 能耗不变）。
  /// 同一次层消失只排一次；层重新出现 / 会话被重新激活 → 由 generation 作废。
  private func scheduleAbsentConfirmationIfNeeded() {
    guard !absentConfirmPending else { return }
    absentConfirmPending = true
    absentConfirmGeneration &+= 1
    let gen = absentConfirmGeneration
    DispatchQueue.main.asyncAfter(deadline: .now() + deactivationConfirmInterval) { [weak self] in
      guard let self, !self.isSleeping, self.absentConfirmGeneration == gen else { return }
      self.absentConfirmPending = false
      guard self.isMissionControlActive || self.getMCActive() else { return }
      // 独立复采样：不信任触发那次 tick 的读数
      let stillAbsent = !self.exposeSurfacePresent()
      let overlayGone = self.mcOverlayWindowsGone()
      // F-A 修正：判据收紧为**仅 overlayGone == true 才失活**。
      // 旧写法 `overlayGone != false` 在 nil（不可判：MCWindowSignal 不可用 /
      // watchedWids 为空 / 查询失败——均不罕见）时放行 → 与「层瞬时消失」叠加
      // 会秒杀刚开的新会话 = S1 换路径复现。宁可少失活（残留由 Esc/点击/真实
      // 层消失收口），绝不可误杀新会话。
      guard stillAbsent, overlayGone == true else {
        Logger.info("MC absent re-check: not confirmed (surfaceAbsent=\(stillAbsent), overlayGone=\(overlayGone.map(String.init) ?? "nil")) — deactivation cancelled", module: "MCDetect")
        return
      }
      Logger.info("MC absent confirmed after \(String(format: "%.2f", self.deactivationConfirmInterval))s (surface absent + overlay windows gone) → deactivate (this path used to be silent)", module: "MCDetect")
      self.deactivateMissionControl()
    }
  }
  private var hasDetectedThumbnails: Bool = false

  private var previousThumbFrames: [(title: String, frame: CGRect)] = []
  private var stableFrameCount: Int = 0
  private let requiredStableRounds: Int = 2
  private let frameTolerance: CGFloat = 5.0
  private var firstDetectedTime: Date?
  /// 最小激活延迟：等 MC 动画起势（2026-09-18 用户反馈小红点太慢，0.35→0.2；
  /// 激活后布局由 hover 实时刷新，动画中的轻微偏差无感知）
  private let minimumActivationDelay: TimeInterval = 0.2

  func startDetection() {
    if isMissionControlActive {
      isMissionControlActive = false
      setMCActive(false)
      previousState = false
      hasDetectedThumbnails = false
      previousThumbFrames = []
      stableFrameCount = 0
      firstDetectedTime = nil
      // BUG-2i：复位必须与 deactivateMissionControl 对称——补发失活回调，
      // 否则 MC 会话中睡眠/权限吊销后恢复，tracker.isMCActive 残留 true、
      // 悬停 tap 会话（beginSession 注册）仍挂着，陈旧状态引发错误操作。
      // 直接调回调（不复用 deactivateMissionControl，避免重复清快照等副作用）
      DispatchQueue.main.async { [weak self] in
        guard let self = self else { return }
        self.onMissionControlDeactivated?()
      }
    }
    pendingAXExposeActivation = false
    pendingActivationTimer?.invalidate()
    pendingActivationTimer = nil
    consecutiveAbsentRounds = 0   // BUG-2j：复位确认计数
    // MDI-1：引擎启动时播一次关闭期空间样本（此刻必然无 MC 覆盖窗），
    // 否则首会话 lastClosedSpace 为 nil → 入口布防退化为不布防。
    // 延迟 1.5s 避开启用瞬间（引擎可能在 MC 正开着时被启用/权限恢复后重启）。
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
      guard let self, !self.isSleeping else { return }
      self.refreshSpaceInventory(reason: "engine start")
      self.sampleClosedSpaceIfIdle(reason: "engine start")
    }
    installAXObserver()
    installDockRelaunchObserver()
    // SkyLight 事件源（纯事件驱动）：窗口 create/destroy/进出层 → MC 开/关探测。
    // 延迟 0.5s 启动（移出引擎初始化调用栈，排查启动期崩溃）。
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
      WindowServerEvents.shared.onSurfacesChanged = { [weak self] in
        self?.surfacesChangedFromWindowServer()
      }
      // 空间切换前沿：MC 激活期信号优先立即探测（需求 6 不变）；
      // 空闲期走轻查门闩（MC-R2 需求 7：普通切桌面零探测、零假激活）
      WindowServerEvents.shared.onSpaceTransitionLeadingEdge = { [weak self] in
        self?.spaceLeadingEdgeFromWindowServer()
      }
      // MC 覆盖窗信号（811/815 单窗口级命中，事件雷达实证的完整闭环）：
      // WM 覆盖窗创建/升层 → level 2–19 命中 → 立即完整检测（MC 秒开 + 红点）
      WindowServerEvents.shared.onMCOverlayWindowSignal = { [weak self] in
        self?.armBurstFromKey()
      }
      // 811 突发（审查高危#2 修正）：MC 覆盖窗批量创建 = 立即探测 + 定时补扫，
      // 不等 815 到达（有竞态丢检风险）
      WindowServerEvents.shared.onMCOverlayBurstLikely = { [weak self] in
        self?.armBurstFromKey()
      }
      WindowServerEvents.shared.surfacesIntervalProvider = { [weak self] in
        self?.surfacesThrottleInterval ?? 3600
      }
      // 需求 6：MC 激活状态提供者——激活期的空间切换不被 wasIdle 门闩吞掉
      WindowServerEvents.shared.mcActiveProvider = { [weak self] in
        self?.getMCActive() ?? false
      }
      WindowServerEvents.shared.observe()
      WindowServerEvents.shared.optInAtLeastOneWindow()
    }
  }

  func stopDetection() {
    pendingActivationTimer?.invalidate()
    pendingActivationTimer = nil
    uninstallAXObserver()
    removeDockRelaunchObserver()
  }

  private func performCheck() {
    let isAXExposePending = pendingAXExposeActivation
    if isAXExposePending {
      pendingAXExposeActivation = false
      // F-A：pending 驱动的激活（无信号路径）同样作废在途失活复检
      cancelAbsentConfirmationForActivation()
    }
    // DOT-2c：信号余晖（2.5s）内视为「MC 已打开」。
    // 卡点根因：旧逻辑第一次探测把 pending 清掉，却因 0.2s 激活延迟不翻转；
    // 0.3s 后第二次探测 pending 已没了，回落 layer/largeSizes → 单屏整场失败。
    // 用户模型：检测到开了调度中心 → 立刻进红点逻辑，不再叠门闩。
    let signalHot = CFAbsoluteTimeGetCurrent() - lastMCSignalAt < 2.5
    let expose = exposeSurfacePresent() || isAXExposePending || signalHot
    let result = dockInspector.checkMissionControlActive(assumeExpose: expose)
    let hasThumbnails = result.isActive
    if isAXExposePending || expose || signalHot {
      Logger.info("MC probe expose=\(expose) thumbs=\(result.thumbnails.count) pending=\(isAXExposePending) signalHot=\(signalHot)", module: "MCDetect")
    }

    if hasThumbnails {
      consecutiveInactiveCount = 0
      hasDetectedThumbnails = true
      if firstDetectedTime == nil { firstDetectedTime = Date() }
    } else {
      consecutiveInactiveCount += 1
      previousThumbFrames = []
      stableFrameCount = 0
      firstDetectedTime = nil
    }

    let isStable: Bool
    if hasThumbnails {
      if isAXExposePending || signalHot {
        isStable = true
      } else {
        isStable = checkThumbnailStability(result.thumbnails)
      }
    } else {
      isStable = false
    }
    let delayPassed = signalHot
      || isAXExposePending
      || (firstDetectedTime.map { Date().timeIntervalSince($0) >= minimumActivationDelay } ?? false)

    let currentState: Bool
    if isMissionControlActive {
      currentState = consecutiveInactiveCount < deactivationRounds
    } else if isAXExposePending || signalHot {
      // 信号即激活：不要再等 delay/稳定双轮（用户：检测到开 MC 就开始跑）
      currentState = true
    } else {
      currentState = hasThumbnails && isStable && delayPassed
    }

    if currentState != previousState {
      previousState = currentState
      setMCActive(currentState)
      DispatchQueue.main.async { [weak self] in
        guard let self = self else { return }
        self.isMissionControlActive = currentState
        if currentState {
          Logger.info("Mission Control activated", module: "MCDetect")
          // F-A：激活即作废在途的失活复检（否则 0.6s 前旧会话排下的复检会秒杀本会话）
          self.cancelAbsentConfirmationForActivation()
          // F-B（MDI-2 更正）：清单外读数才拉黑；清单内 = 真实桌面，绝不拉黑
          self.recordMCSpaceReadingForBlacklist()
          // MDI-2：激活即刷新空间清单 + 各屏当前空间，推给 C2 归属闸
          //（必须在 setMCSnapshot 之前——首批混合内容要过 C2 逐窗归属判定）
          self.refreshSpaceInventory(reason: "mc activation")
          // v7.1→三轮评审：入口布防，必须在 setMCSnapshot 之前——首批（可能是
          // 混合的）内容要过剔除闸，否则上个空间的旧节点直接入库残留红点。判据
          // 用 SLS 空间 ID 而非通知标志位（通知无法区分退出 MC/真实切换）。
          // 三轮评审补：**空批也照样 arm**——consumeEntrySpaceFilter 不看批次，
          // 只看 SLS 两 ID。日志实证最近 6 次激活有 5 次首批就是 0（真实内容
          // 0.3–7s 后才到），闸的语义天然 hold 到首个非空/到期（空批播种走
          // admitSeed 的「剔除后为空→丢弃」早退，不清指纹、不解闸、不解除挂起，
          // 有界探测循环继续补种）。别给这里加 guard !thumbnails.isEmpty「优化」。
          self.consumeEntrySpaceFilter()
          self.dockInspector.setMCSnapshot(result.thumbnails)
          // DOT-1-补2（2026-09-22 用户裁定）：开场死板双遍历（0.5/1.5s）扫不全——
          // 改为「补扫到列表不再变化」（约 3s 内，稳定即停）。用户实测：布局一变
          // 补扫一次后红点从此稳定，故把该动作自动化。
          self.dockInspector.startSnapshotSettle()
          self.onMissionControlActivated?()
        } else {
          Logger.info("Mission Control deactivated", module: "MCDetect")
          self.dockInspector.clearMCSnapshot()
          self.onMissionControlDeactivated?()
          self.previousThumbFrames = []
          self.stableFrameCount = 0
          self.firstDetectedTime = nil
          self.hasDetectedThumbnails = false
        }
      }
    }
  }

  private func checkThumbnailStability(_ thumbnails: [DockAXInspector.MCThumbnail]) -> Bool {
    let currentFrames = thumbnails.map { (title: $0.displayTitle, frame: $0.axFrame) }
    guard !currentFrames.isEmpty, !previousThumbFrames.isEmpty,
          currentFrames.count == previousThumbFrames.count else {
      previousThumbFrames = currentFrames
      stableFrameCount = 0
      return false
    }
    let sortedCurrent = currentFrames.sorted { $0.title < $1.title }
    let sortedPrevious = previousThumbFrames.sorted { $0.title < $1.title }
    var allStable = true
    for i in 0..<sortedCurrent.count {
      guard sortedCurrent[i].title == sortedPrevious[i].title else { allStable = false; break }
      let cf = sortedCurrent[i].frame, pf = sortedPrevious[i].frame
      if abs(cf.origin.x - pf.origin.x) > frameTolerance || abs(cf.origin.y - pf.origin.y) > frameTolerance ||
         abs(cf.width - pf.width) > frameTolerance || abs(cf.height - pf.height) > frameTolerance {
        allStable = false; break
      }
    }
    previousThumbFrames = currentFrames
    if allStable { stableFrameCount += 1; if stableFrameCount >= requiredStableRounds { return true } }
    else { stableFrameCount = 0 }
    return false
  }
}

// MARK: - AXObserver C 回调

private func axObserverCallback(
  observer: AXObserver,
  element: AXUIElement,
  notification: CFString,
  refcon: UnsafeMutableRawPointer?
) {
  guard let refcon = refcon else { return }
  let detector = Unmanaged<MissionControlDetector>.fromOpaque(refcon).takeUnretainedValue()
  let name = notification as String
  DispatchQueue.main.async {
    detector.handleAXNotification(name)
  }
}

/// MC 会话期关闭检测（Esc / 左键）：仅 MC 激活期间注册到统一 EventTap。
/// 空闲不挂——打字零键盘唤醒（F3/⌃↑ 改由 MCKeyboardHotkeys Carbon 门铃）。
/// listen-only：只探测不消费；⌘Q/⌘W 消费由 KeyboardInterceptor 负责。
final class MCOpenKeyWatcher: EventHandler {

  var eventMask: CGEventMask {
    (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.leftMouseDown.rawValue)
  }
  var needsDefaultTap: Bool { false }
  weak var detector: MissionControlDetector?

  func handleEvent(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent) -> EventTapResult {
    if type == .leftMouseDown {
      DispatchQueue.main.async { [weak self] in
        self?.detector?.probeAfterDismissalAction()
      }
      return .passthrough
    }
    guard type == .keyDown else { return .passthrough }
    let flags = event.flags
    let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
    if keyCode == 53 && flags.intersection([.maskCommand, .maskAlternate, .maskControl]).isEmpty {
      DispatchQueue.main.async { [weak self] in
        self?.detector?.dismissViaEscape()
      }
      return .passthrough
    }
    return .passthrough
  }

  func tapDisabled() {}
}
