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
    if layersNow { consecutiveAbsentRounds = 0 }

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
      // BUG-2j：改为连续 2 帧确认制——MC 退出动画逐层拆窗的单帧抖动不再立即失活
      //（红点闪断），但层持续消失仍必然失活（保留电平触发的语义）
      consecutiveAbsentRounds += 1
      if consecutiveAbsentRounds >= deactivationConfirmRounds {
        consecutiveAbsentRounds = 0
        deactivateMissionControl()
      }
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

  /// MC-R2 看门狗判据：watched 宿主窗中是否已无任何 layer 2–19 覆盖窗
  ///（单窗级查询，≤48 个，微秒级，复用 MCWindowSignal）。
  /// 信号不可用 / watched 空 / 查询失败 → nil（不判，看门狗不计数）。
  private func mcOverlayWindowsGone() -> Bool? {
    guard MCWindowSignal.shared.isAvailable else { return nil }
    MCWindowSignal.shared.probe()
    let wids = WindowServerEvents.shared.watchedWidsSnapshot()
    guard !wids.isEmpty else { return nil }
    for wid in wids {
      if MCWindowSignal.shared.mcLayerWindowLevel(cid: CGS_CONNECTION, wid: wid) == true {
        return false
      }
    }
    return true
  }

  /// MC-R2 看门狗计数：失活被抑制期间「覆盖窗全消失」的连续次数（事件驱动 tick）
  private var watchdogSuppressedAbsent = 0

  /// 切桌面重建窗口（需求 8，v5）：切桌面后 4s 内看门狗免死——切换动画期
  /// 覆盖窗层样本抖动，看门狗误杀会话=旧桌面红点残留的另一入口。
  private var lastSpaceRebuildAt: TimeInterval = 0
  private var isSpaceRebuildWindow: Bool { CFAbsoluteTimeGetCurrent() - lastSpaceRebuildAt < 4.0 }

  // MARK: - v7 入口布防标志位（进入 MC 时按需布防，普通打开绝不误布防）

  /// 跨会话标志：MC 未激活期发生过真实桌面切换（覆盖窗不在场 + 退出会话 2s 外）
  /// → 下次 MC 激活时**验批**布防。退出 MC 会触发一次 activeSpaceDidChange
  /// （2026-09-27 实证），不设抑制窗则最常见的「退出 MC」就会误置位。
  private var spaceSwitchSinceLastSession = false
  /// 会话内事实标志：上个 MC 会话内真切过桌面（refreshForSpaceSwitch 已跑过）
  /// → 下次激活**直接**布防（激活批为空也布）。覆盖「MC 内切桌面 → 退出 → 重开」：
  /// 新会话首批播种仍是混合内容，且激活探测常逢 AX 滞后空批无从验批。
  private var spaceSwitchedInLastSession = false
  /// 上次 MC 会话结束时刻：退出 MC 触发的空间通知抑制窗（>2s 的通知才算真实切换）
  private var lastMCSessionEndAt: CFAbsoluteTime = 0

  /// 三指上滑 / F3 / ⌃↑ / 811 突发 / 切空间 直连：打开 MC 的主路径——
  /// 触发即 arm 突发扫描窗 + **信号优先**立即检测（不等 layer 判据跟上）。
  /// DOT-2b：单屏覆盖窗少、layer 样本与双屏不同，仅靠 layer 边沿会整场漏检。
  func armBurstFromKey() {
    guard !isSleeping else { return }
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
  /// 退出通知若直接当"切换桌面"处理，最常见的「退出 MC」动作就会误置位 → 下次
  /// 打开 MC 误布防 → 同桌面内容被全剔除（红点延迟乃至整场无红点），不可接受。
  /// v7 双保险见 activeSpaceDidChange 内的置位条件（覆盖窗不在场 + 退出会话 2s 外）
  /// 与激活时验批（consumeEntrySpaceFilter）。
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
      // v7 入口布防·会话内事实标志：本会话真切过桌面（beginSpaceRebuild 已冻结
      // 切换前指纹 + 固化入口指纹）。退出 MC 后重开时 AX 树仍返回混合内容
      // （14:09 实证 8 条 = uu远程 + 桌面 1 的 7 条旧节点），且激活探测常逢
      // AX 滞后空批无从验批——事实标志让下次进入直接布防，不依赖验批。
      spaceSwitchedInLastSession = true
      return
    }
    // v7 入口布防·跨会话标志位：MC 未激活 + 覆盖窗不在场 + 距上次 MC 会话结束
    // 超过 2s = 用户真实切换桌面。（MC 打开不触发本通知——实证；MC 退出会触发
    // 一次，由「2s 抑制窗」拦截；覆盖窗判据兜底历史行为。两道都漏了也不怕：
    // 激活时验批的全命中分支会拦下同桌面重开。）
    // 放在 MC-R2 轻查之前，不影响 spaceLeadingEdgeLightProbe() 的原有行为。
    if !exposeSurfacePresent(), CFAbsoluteTimeGetCurrent() - lastMCSessionEndAt > 2.0 {
      spaceSwitchSinceLastSession = true
      dockInspector.noteCrossSessionSpaceSwitch()
      Logger.info("Space switched outside MC → entry filter flagged for next session", module: "MCDetect")
    }
    // MC-R2 需求 7：空闲期切空间不再强制 MC 探测（exposeSurfacePresent 全扫 +
    // AX 遍历 + 假激活风险——假会话正是挂死 tap 的入口）。延迟 0.4s 先轻查
    //（屏上枚举）确认 MC 覆盖窗在场才 arm；普通切桌面无覆盖窗 → 零探测。
    // MC 激活期的切桌面刷新（需求 6）不受影响（上方已 return）。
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
    lastMCSignalAt = CFAbsoluteTimeGetCurrent()   // 重建期不被 layer 漏检误杀
    lastSpaceRebuildAt = CFAbsoluteTimeGetCurrent()   // 看门狗免死窗口开启
    dockInspector.beginSpaceRebuild()
    dockInspector.refreshSnapshotNow { [weak self] in
      self?.onSnapshotRebuilt?()
    }
  }

  /// v7 入口布防消费（MC 激活瞬间，**必须在 setMCSnapshot 之前**——首批混合内容
  /// 要过剔除闸）。两道防线保「普通打开 MC 绝不误布防」：
  /// ① 置位难：跨会话标志要求覆盖窗不在场 + 退出会话 2s 外；会话内事实标志
  ///   只在 MC 激活期真切过桌面时才置位；
  /// ② 验批：激活批 vs 入口指纹（preEntryFingerprint = 刚离开的桌面内容）。
  /// - 会话内事实标志 + 激活批为空（AX 树滞后，14:08:56 实证 thumbs=0）→ 直接
  ///   布防：紧随其后到达的混合批必须过闸，否则旧桌面红点直接残留；
  /// - 其余（含跨会话标志）需验批：至少一条命中指纹且至少一条不命中（= 混合批）
  ///   才布防；全命中（同桌面重开，基线零延迟）/ 全不命中（布局漂移，无信息可滤）
  ///   / 空批 / 空指纹都不布防，直接 setMCSnapshot 保持基线行为。
  private func consumeEntrySpaceFilter(_ thumbnails: [DockAXInspector.MCThumbnail]) {
    let insideSwitch = spaceSwitchedInLastSession
    spaceSwitchedInLastSession = false
    let outsideSwitch = spaceSwitchSinceLastSession
    spaceSwitchSinceLastSession = false
    guard insideSwitch || outsideSwitch else { return }

    if insideSwitch && thumbnails.isEmpty {
      dockInspector.armEntrySpaceFilter()
      return
    }
    guard !thumbnails.isEmpty else { return }
    let fingerprint = dockInspector.preEntryFingerprintSnapshot()
    guard !fingerprint.isEmpty else { return }
    let hit = thumbnails.contains { dockInspector.entryMatchesFingerprint($0, fingerprint) }
    let miss = thumbnails.contains { !dockInspector.entryMatchesFingerprint($0, fingerprint) }
    guard hit && miss else { return }
    dockInspector.armEntrySpaceFilter()
  }

  // MARK: - MC 状态管理

  func setMCActive(_ active: Bool) {
    _mcLock.lock()
    _mcActiveValue = active
    _mcLock.unlock()
    if !active {
      // v7：MC 会话结束时刻——退出 MC 触发的空间通知抑制窗起点
      // （实证通知在结束后 0.1~1.2s 到达，2s 内一律视为退出噪声不置位）
      lastMCSessionEndAt = CFAbsoluteTimeGetCurrent()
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
  /// BUG-2j：MC 失活的连续"见层消失"确认帧数（2 帧）。激活用双阈值确认，失活也用确认制：
  /// 1 帧太快——MC 退出动画逐层拆窗的单帧抖动会误闪（红点先灭后不再恢复）；
  /// 太慢则红点残留。2 帧（约 2 个轮询间隔）在两者间取衡，且保留"见层消失最终失活"的电平语义。
  private let deactivationConfirmRounds: Int = 2
  /// BUG-2j：连续"层消失"轮数，达到 deactivationConfirmRounds 才真正失活
  private var consecutiveAbsentRounds: Int = 0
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
          // v7 入口布防：必须在 setMCSnapshot 之前消费——首批（可能是混合的）
          // 内容要过剔除闸，否则上个空间的旧节点直接入库残留红点
          self.consumeEntrySpaceFilter(result.thumbnails)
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
