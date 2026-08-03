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

  /// 安装 AXObserver 监听 Dock 的私有 AXExpose 通知
  private func installAXObserver() {
    guard !axObserverInstalled else { return }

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

  /// 监听 Dock 进程重启（crash / killall Dock），自动重新安装 AXObserver
  private func installDockRelaunchObserver() {
    guard dockLaunchObserver == nil else { return }
    dockLaunchObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main
    ) { [weak self] notification in
      guard let self = self, !self.isSleeping else { return }
      guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
            app.bundleIdentifier == "com.apple.dock" else { return }
      Logger.info("Dock relaunched (PID=\(app.processIdentifier)), reinstalling AXObserver", module: "MCDetect")
      self.uninstallAXObserver()
      self.stopFallbackPolling()
      DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
        self.installAXObserver()
      }
    }
  }

  /// 卸载 AXObserver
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

    if isMissionControlActive {
      previousState = false
      setMCActive(false)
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
