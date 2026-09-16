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
    stopFallbackPolling()
    uninstallAXObserver()
    removeDockRelaunchObserver()
  }

  // MARK: - AXObserver 事件驱动检测（私有 AXExpose 通知）

  private var axObserver: AXObserver?
  private var dockElement: AXUIElement?
  private var pendingActivationTimer: Timer?
  private var fallbackTimer: Timer?
  private var axObserverInstalled = false
  private var pendingAXExposeActivation = false
  private var dockLaunchObserver: NSObjectProtocol?

  /// 安装检测：macOS 26+ 用 WindowManager 轮询；旧系统用 Dock AXExpose 通知
  private func installAXObserver() {
    guard !axObserverInstalled else { return }

    if DockAXInspector.usesWindowManager {
      // macOS 26+：Mission Control 由 WindowManager 渲染，Dock AXExpose 通知不再触发。
      // 改为轮询 WindowManager AX 树（checkMissionControlActive 内部已指向 WM 进程）。
      Logger.info("Using WindowManager polling for MC detection (macOS 26+)", module: "MCDetect")
      startWindowManagerPolling()
      axObserverInstalled = true
      return
    }

    guard let dockPID = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first?.processIdentifier else {
      Logger.warning("Dock process not found", module: "MCDetect")
      fallbackToPolling()
      return
    }

    let dockApp = AXUIElementCreateApplication(dockPID)
    self.dockElement = dockApp

    var observer: AXObserver?
    let status = AXObserverCreate(dockPID, axObserverCallback, &observer)
    guard status == .success, let observer = observer else {
      Logger.warning("AXObserverCreate failed (status=\(status))", module: "MCDetect")
      fallbackToPolling()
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

  /// macOS 26+：轮询 WindowManager 检测 MC 开关（无事件通知可用）
  private var previousMCLayersPresent = false

  /// 轻量检测：WindowManager 是否持有 MC 层窗口（layer 1–19）。
  /// MC 关闭时 WM 仅剩 Wallpaper（layer≈min）；打开时出现 layer 1–19 的覆盖窗。
  private func windowManagerHasMCLayers() -> Bool {
    guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else {
      return false
    }
    for w in list {
      guard let owner = w[kCGWindowOwnerName as String] as? String, owner == "WindowManager" else { continue }
      let layer = w[kCGWindowLayer as String] as? Int ?? 0
      if layer >= 1 && layer <= 19 { return true }
    }
    return false
  }

  private func startWindowManagerPolling() {
    stopFallbackPolling()
    previousMCLayersPresent = false
    // 350ms 轮询；每 tick 只做廉价 CGWindowList 检查，仅状态切换时才做完整 AX 遍历
    fallbackTimer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: true) { [weak self] _ in
      guard let self = self, !self.isSleeping else { return }
      let layersNow = self.windowManagerHasMCLayers()
      let wasPresent = self.previousMCLayersPresent
      self.previousMCLayersPresent = layersNow

      if layersNow && !wasPresent {
        // MC 刚打开：跳过稳定性等待，立即完整检测一次
        self.pendingAXExposeActivation = true
        self.firstDetectedTime = Date()
        Logger.debug("WM MC layers appeared — activating", module: "MCDetect")
        self.performCheck()
      } else if !layersNow && wasPresent {
        // MC 刚关闭：P-8 即时失活——不再走 performCheck 的 3 轮确认
        // （deactivationRounds=3 × 350ms ≈ 1.05s，期间 isMCActive 仍为 true，
        // 悬停轮询会不断重新点亮红点 = 用户看到的"退出后残留"）。
        // deactivateMissionControl() 做全清理并同步触发 onMissionControlDeactivated。
        Logger.debug("WM MC layers disappeared — instant deactivation (P-8)", module: "MCDetect")
        self.deactivateMissionControl()
      } else if layersNow && self.isMissionControlActive {
        // MC 持续打开：跳过 AX 遍历（快照已冻结；关闭后由 invalidateCache 负责刷新）
      } else if !layersNow && !self.isMissionControlActive {
        // MC 持续关闭：跳过
      } else {
        // 兜底：状态不一致时做一次完整检测
        self.performCheck()
      }
    }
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
      self.stopFallbackPolling()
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
    if DockAXInspector.usesWindowManager {
      stopFallbackPolling()
    }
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

  // MARK: - 回退轮询（AXObserver 不可用时）

  private func fallbackToPolling() {
    guard fallbackTimer == nil else { return }
    Logger.warning("Falling back to polling-based MC detection (2s interval)", module: "MCDetect")
    fallbackTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
      guard let self = self, !self.isSleeping else { return }
      self.performCheck()
    }
  }

  private func stopFallbackPolling() {
    fallbackTimer?.invalidate()
    fallbackTimer = nil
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
    stopFallbackPolling()
    uninstallAXObserver()
    removeDockRelaunchObserver()
  }

  @objc private func systemDidWake() {
    isSleeping = false
    installAXObserver()
    installDockRelaunchObserver()
  }

  // MARK: - P-8：空间切换即时失活（事件驱动，双保险之一）

  /// 进出 MC 历史上都会触发 activeSpaceDidChangeNotification（26+ WM 渲染下待真机核验，
  /// 故仅作兜底，不作为唯一信号）。仅在"当前已激活"时视为 MC 退出 → 立即失活：
  /// - MC 打开瞬间：该通知先于我们的激活检测到达（isMCActive=false）→ 无副作用
  /// - 普通桌面切换：MC 未激活 → 无副作用
  /// - MC 退出：即刻 deactivateMissionControl()，红点不等 WM 轮询（原路径最多 ~1.05s）
  private func installSpaceChangeObserver() {
    NSWorkspace.shared.notificationCenter.addObserver(
      self, selector: #selector(activeSpaceDidChange),
      name: NSWorkspace.activeSpaceDidChangeNotification, object: nil
    )
  }

  @objc private func activeSpaceDidChange() {
    guard !isSleeping else { return }
    guard isMissionControlActive else { return }
    Logger.info("Space changed while MC active — instant deactivation (P-8)", module: "MCDetect")
    deactivateMissionControl()
  }

  // MARK: - MC 状态管理

  func setMCActive(_ active: Bool) {
    _mcLock.lock()
    _mcActiveValue = active
    _mcLock.unlock()
  }

  func getMCActive() -> Bool {
    _mcLock.lock()
    defer { _mcLock.unlock() }
    return _mcActiveValue
  }

  var onMissionControlActivated: (() -> Void)?
  var onMissionControlDeactivated: (() -> Void)?

  private var previousState: Bool = false
  private let dockInspector: DockAXInspector
  private var consecutiveInactiveCount: Int = 0
  private let deactivationRounds: Int = 3
  private var hasDetectedThumbnails: Bool = false

  private var previousThumbFrames: [(title: String, frame: CGRect)] = []
  private var stableFrameCount: Int = 0
  private let requiredStableRounds: Int = 2
  private let frameTolerance: CGFloat = 5.0
  private var firstDetectedTime: Date?
  private let minimumActivationDelay: TimeInterval = 0.35

  func startDetection() {
    if isMissionControlActive {
      isMissionControlActive = false
      setMCActive(false)
      previousState = false
      hasDetectedThumbnails = false
      previousThumbFrames = []
      stableFrameCount = 0
      firstDetectedTime = nil
    }
    pendingAXExposeActivation = false
    pendingActivationTimer?.invalidate()
    pendingActivationTimer = nil
    installAXObserver()
    installDockRelaunchObserver()
  }

  func stopDetection() {
    pendingActivationTimer?.invalidate()
    pendingActivationTimer = nil
    stopFallbackPolling()
    uninstallAXObserver()
    removeDockRelaunchObserver()
  }

  private func performCheck() {
    let isAXExposePending = pendingAXExposeActivation
    if isAXExposePending {
      pendingAXExposeActivation = false
    }
    let result = dockInspector.checkMissionControlActive()
    let hasThumbnails = result.isActive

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
      if isAXExposePending {
        isStable = true
      } else {
        isStable = checkThumbnailStability(result.thumbnails)
      }
    } else {
      isStable = false
    }
    let delayPassed = firstDetectedTime.map { Date().timeIntervalSince($0) >= minimumActivationDelay } ?? false

    let currentState: Bool
    if isMissionControlActive {
      currentState = consecutiveInactiveCount < deactivationRounds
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
          self.dockInspector.setMCSnapshot(result.thumbnails)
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
