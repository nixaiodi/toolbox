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
      // 事件驱动首选：把 AXObserver 注册到 WindowManager 进程的 AXExpose 通知
      // （AX 接口公开，WM 进程同样可注册；若通知触发即纯事件驱动）。
      // 动态间隔兜底轮询：空间切换/刚有活动后 1s，闲置 1 分钟后放宽 3s（能耗优先）。
      Logger.info("Using WindowManager polling for MC detection (macOS 26+)", module: "MCDetect")
      tryInstallWindowManagerAXObserver()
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

  /// macOS 26+：轮询检测 MC 开关（无公开事件通知可用）
  private var previousMCLayersPresent = false
  /// 空间切换后的短时 burst：1s 内把探测间隔收紧到 90ms，之后回动态档。
  /// MC 打开历史上都会触发 activeSpaceDidChangeNotification（P-8 一级触发），
  /// 触发即 burst + 立即探测——激活延迟与轮询间隔无关。轮询只是兜底。
  private var burstUntil: Date?
  /// 动态间隔：最近有活动（空间切换/状态跳变）1 分钟内 1s，闲置后放宽 3s（能耗红线：空闲期无常驻高频唤醒）
  private var lastActivityAt = Date()
  private let activePollInterval: TimeInterval = 1.0
  private let idlePollInterval: TimeInterval = 5.0
  private let idleAfter: TimeInterval = 60
  private let burstPollInterval: TimeInterval = 0.09
  private let burstDuration: TimeInterval = 1.0

  /// 廉价检测：Dock / WindowManager 是否持有 exposé 覆盖窗。
  /// 学 CloseUp MissionControlSurface：PID + 精确 layer（两代 OR，不写死版本号）：
  /// - macOS ≤26：Dock layer 18
  /// - macOS 27+：WindowManager layer 19
  private func exposeSurfacePresent() -> Bool {
    guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else {
      return false
    }
    let dockPID = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first?.processIdentifier
    let wmPID = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.WindowManager").first?.processIdentifier
    for w in list {
      guard let pid = w[kCGWindowOwnerPID as String] as? pid_t,
            let layer = w[kCGWindowLayer as String] as? Int else { continue }
      // mac-mouse-fix PR#1875（macOS 27.0 实测）：MC/App Exposé 打开时 WM 进程持有
      // layer 16–19 的屏幕窗口，关闭时全部落回 kCGMinimumWindowLevel——精确判据
      if let wmPID, pid == wmPID, layer >= 16, layer <= 19 { return true }
      if let dockPID, pid == dockPID, layer == 18 { return true }
      // 宽松兜底：26 早期实测 WM 曾出现 layer 1–19；owner 名仅作辅助，优先 PID
      if wmPID == nil, let owner = w[kCGWindowOwnerName as String] as? String,
         owner == "WindowManager", layer >= 1, layer <= 19 {
        return true
      }
    }
    return false
  }

  private func currentPollInterval() -> TimeInterval {
    if let burstUntil, Date() < burstUntil { return burstPollInterval }
    return Date().timeIntervalSince(lastActivityAt) < idleAfter ? activePollInterval : idlePollInterval
  }

  private func startWindowManagerPolling() {
    stopFallbackPolling()
    previousMCLayersPresent = false
    lastActivityAt = Date()
    // 动态间隔兜底轮询：活跃 1s / 闲置 3s；空间切换后 1s 内 burst 到 90ms。
    // 每 tick 只做廉价 CGWindowList 检查，仅状态切换时才做完整 AX 遍历。
    scheduleWindowManagerTick()
  }

  private func scheduleWindowManagerTick() {
    let interval = currentPollInterval()
    fallbackTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { [weak self] _ in
      guard let self, !self.isSleeping else { return }
      self.windowManagerPollTick()
      self.scheduleWindowManagerTick()
    }
    // 宽 tolerance 让系统充分合并唤醒（空闲兜底 tick 不要求精度）
    fallbackTimer?.tolerance = interval * 0.5
  }

  private func windowManagerPollTick() {
    let layersNow = exposeSurfacePresent()
    let wasPresent = previousMCLayersPresent
    previousMCLayersPresent = layersNow

    if layersNow && !wasPresent {
      // MC 刚打开：跳过稳定性等待，立即完整检测一次
      lastActivityAt = Date()
      pendingAXExposeActivation = true
      firstDetectedTime = Date()
      Logger.debug("Exposé surface appeared — activating", module: "MCDetect")
      performCheck()
    } else if !layersNow && wasPresent {
      // MC 刚关闭：P-8 即时失活
      lastActivityAt = Date()
      Logger.debug("Exposé surface disappeared — instant deactivation (P-8)", module: "MCDetect")
      deactivateMissionControl()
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

  /// 三指上滑 / F3 / ⌃↑ 直连（事件回调）：打开 MC 的主路径——
  /// 触发即 arm burst + 立即探测，激活不等兜底轮询（空闲档最坏 3s 才看到小红点）。
  /// 零轮询、零功耗增量（事件驱动）。
  func armBurstFromKey() {
    guard !isSleeping else { return }
    // 已激活时不再拦截：手势/Esc/点击可能关闭 MC——探测一次即事件驱动关闭检测
    //（layer 消失 → deactivateMissionControl；layer 还在 → 零副作用）
    burstUntil = Date().addingTimeInterval(burstDuration)
    lastActivityAt = Date()
    if DockAXInspector.usesWindowManager {
      windowManagerPollTick()
    } else {
      // 旧系统：Dock AXObserver 为主信号，手势/按键路径立即补一次 pending 检测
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

  /// MC 激活期间点击左键（切空间/点桌面 = 可能关闭 MC）→ 短延迟后探测一次
  /// （事件驱动关闭检测；layer 消失 → deactivate，还在 → 零副作用）
  func probeAfterDismissalAction() {
    guard !isSleeping, isMissionControlActive else { return }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
      guard let self, !self.isSleeping, self.isMissionControlActive else { return }
      self.windowManagerPollTick()
    }
  }

  /// WindowServer 事件源（SkyLight 连接通知）回报：MC 覆盖层有变化。
  /// 纯事件驱动：MC 开/关由窗口 create/destroy 事件触发探测，不再依赖轮询发现。
  func surfacesChangedFromWindowServer() {
    windowManagerPollTick()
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
    if isMissionControlActive {
      Logger.info("Space changed while MC active — instant deactivation (P-8)", module: "MCDetect")
      deactivateMissionControl()
      return
    }
    // 打开 MC / 切空间：立即 arm 1s burst，并立刻做一次廉价 layer 探测——
    // 不必等下一轮动态间隔。若 layer 已出现则当场激活（pending 快路径）。
    lastActivityAt = Date()
    burstUntil = Date().addingTimeInterval(burstDuration)
    if DockAXInspector.usesWindowManager {
      Logger.debug("Space changed while idle — arming burst + immediate probe", module: "MCDetect")
      windowManagerPollTick()
    }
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
    }
    pendingAXExposeActivation = false
    pendingActivationTimer?.invalidate()
    pendingActivationTimer = nil
    installAXObserver()
    installDockRelaunchObserver()
    // SkyLight 事件源（纯事件驱动）：窗口 create/destroy/进出层 → MC 开/关探测。
    // opt-in 失败（启动时无自身窗口）时启动后 2s 重试一次。
    WindowServerEvents.shared.onSurfacesChanged = { [weak self] in
      self?.surfacesChangedFromWindowServer()
    }
    WindowServerEvents.shared.onSpaceTransitionLeadingEdge = { [weak self] in
      self?.surfacesChangedFromWindowServer()
    }
    WindowServerEvents.shared.observe()
    DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
      WindowServerEvents.shared.optInAtLeastOneWindow()
      _ = self // 捕获仅为了延迟语义
    }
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

/// MC 打开按键监听（F3 / ⌃↑ / Esc / 鼠标点击）：挂在统一 EventTap 上
/// （keyDown/leftMouseDown 已在掩码内，不新增 tap、不新增唤醒源），listen-only 零消费。
/// - F3/⌃↑：手势之外打开 MC 的键盘路径 → arm burst + 立即探测
/// - Esc：MC 激活期间按 Esc = 系统必然关闭 MC → 直接判定关闭（不等探测）
/// - 左键点击：MC 激活期间点击其他空间/桌面 = 关闭 MC → 短延迟后探测一次
/// （事件驱动的关闭检测：MC 激活期外的点击零开销，兜底轮询因此可大幅放宽）
/// ⚠ 必须显式 EventTapManager.register()（审查发现：定义后不注册即死代码）。
final class MCOpenKeyWatcher: EventHandler {

  var eventMask: CGEventMask {
    (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.leftMouseDown.rawValue)
  }
  var needsDefaultTap: Bool { false }   // listen-only：只看事件不消费
  weak var detector: MissionControlDetector?

  func handleEvent(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent) -> EventTapResult {
    if type == .leftMouseDown {
      // MC 激活期间点击 = 可能关闭 MC（切空间/点桌面）→ 短延迟后探测一次
      DispatchQueue.main.async { [weak self] in
        self?.detector?.probeAfterDismissalAction()
      }
      return .passthrough
    }
    guard type == .keyDown else { return .passthrough }
    let flags = event.flags
    let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
    // Esc：MC 激活期间系统必然关闭 MC → 直接判定关闭（事件驱动，不等探测）
    if keyCode == 53 && flags.intersection([.maskCommand, .maskAlternate, .maskControl]).isEmpty {
      DispatchQueue.main.async { [weak self] in
        self?.detector?.dismissViaEscape()
      }
      return .passthrough
    }
    let isF3 = keyCode == 99 && flags.intersection([.maskCommand, .maskAlternate, .maskControl]).isEmpty
    let isCtrlUp = keyCode == 126 && flags.contains(.maskControl)
        && flags.intersection([.maskCommand, .maskAlternate, .maskShift]).isEmpty
    guard isF3 || isCtrlUp else { return .passthrough }
    DispatchQueue.main.async { [weak self] in
      self?.detector?.armBurstFromKey()
    }
    return .passthrough
  }

  func tapDisabled() {}
}
