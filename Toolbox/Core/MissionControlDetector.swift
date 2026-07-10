import AppKit

class MissionControlDetector: ObservableObject {

  @Published var isMissionControlActive: Bool = false

  private var _mcActiveValue: Bool = false
  private let _mcLock = NSLock()
  private var isSleeping = false

  init(dockInspector: DockAXInspector) {
    self.dockInspector = dockInspector
    let center = NSWorkspace.shared.notificationCenter
    center.addObserver(self, selector: #selector(systemWillSleep), name: NSWorkspace.willSleepNotification, object: nil)
    center.addObserver(self, selector: #selector(systemDidWake), name: NSWorkspace.didWakeNotification, object: nil)
  }
  
  @objc private func systemWillSleep() {
    isSleeping = true
  }
  
  @objc private func systemDidWake() {
    isSleeping = false
  }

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

  private var checkTimer: Timer?
  private var previousState: Bool = false
  private let dockInspector: DockAXInspector
  private var consecutiveInactiveCount: Int = 0
  private let deactivationRounds: Int = 3

  /// 是否已检测到缩略图（动画可能尚未稳定），用于切换高频轮询
  private var hasDetectedThumbnails: Bool = false

  // MARK: - 动画稳定性检测

  /// 上一次轮询的缩略图帧（标题 + 位置）
  private var previousThumbFrames: [(title: String, frame: CGRect)] = []
  /// 连续帧稳定的轮询次数
  private var stableFrameCount: Int = 0
  /// 判定稳定所需的最小连续次数
  private let requiredStableRounds: Int = 2
  /// 位置容差（像素）
  private let frameTolerance: CGFloat = 5.0

  /// 首次检测到缩略图的时间（用于最短延迟保护）
  private var firstDetectedTime: Date?
  /// 最短激活延迟（秒）——防止手指停在半路时缩略图恰好稳定导致误判
  private let minimumActivationDelay: TimeInterval = 0.35

  func startDetection() {
    guard checkTimer == nil else { return }
    scheduleNextCheck()
    Logger.info("Mission Control detection started (DockAX)", module: "MCDetect")
  }

  func stopDetection() {
    checkTimer?.invalidate()
    checkTimer = nil
    Logger.info("Mission Control detection stopped", module: "MCDetect")
  }

  private func scheduleNextCheck() {
    guard !isSleeping else { return }
    // 三档间隔：完全空闲 1.5s / 已检测到缩略图(动画未稳定) 0.15s / MC 已激活 0.15s
    let interval: TimeInterval = (isMissionControlActive || hasDetectedThumbnails) ? 0.15 : 1.5
    checkTimer = Timer.scheduledTimer(
      withTimeInterval: interval,
      repeats: false
    ) { [weak self] _ in
      guard !(self?.isSleeping ?? true) else { return }
      self?.performCheck()
      self?.scheduleNextCheck()
    }
  }

  private func performCheck() {
    let hasThumbnails = dockInspector.isMissionControlActive()

    if hasThumbnails {
      consecutiveInactiveCount = 0
      hasDetectedThumbnails = true  // 进入高频轮询模式
      // 记录首次检测到缩略图的时间
      if firstDetectedTime == nil {
        firstDetectedTime = Date()
      }
    } else {
      consecutiveInactiveCount += 1
      // MC 不可见时重置所有状态
      previousThumbFrames = []
      stableFrameCount = 0
      firstDetectedTime = nil
    }

    // 检测缩略图帧是否稳定（动画完成）
    let isStable: Bool
    if hasThumbnails {
      isStable = checkThumbnailStability()
    } else {
      isStable = false
    }

    // 检查是否满足最短延迟（防止手指停半路时缩略图恰好不动）
    let delayPassed: Bool
    if let firstTime = firstDetectedTime {
      delayPassed = Date().timeIntervalSince(firstTime) >= minimumActivationDelay
    } else {
      delayPassed = false
    }

    let currentState: Bool
    if isMissionControlActive {
      // 已激活状态：需要连续多轮无缩略图才判定退出
      currentState = consecutiveInactiveCount < deactivationRounds
    } else {
      // 未激活状态：有缩略图 + 帧稳定 + 最短延迟已过 → MC 完全打开
      currentState = hasThumbnails && isStable && delayPassed
    }

    if currentState != previousState {
      previousState = currentState
      setMCActive(currentState)
      DispatchQueue.main.async { [weak self] in
        guard let self = self else { return }
        self.isMissionControlActive = currentState
        if currentState {
          Logger.info("Mission Control activated (动画已稳定)", module: "MCDetect")
          self.onMissionControlActivated?()
        } else {
          Logger.info("Mission Control deactivated", module: "MCDetect")
          self.onMissionControlDeactivated?()
          // 退出时重置所有状态
          self.previousThumbFrames = []
          self.stableFrameCount = 0
          self.firstDetectedTime = nil
          self.hasDetectedThumbnails = false  // 恢复低频轮询
        }
      }
    }
  }

  /// 检查缩略图帧是否在连续轮询间保持稳定
  /// MC 动画期间缩略图位置持续变化，动画结束后位置不再改变
  private func checkThumbnailStability() -> Bool {
    let currentFrames = dockInspector.collectThumbnailFrames()

    guard !currentFrames.isEmpty, !previousThumbFrames.isEmpty,
          currentFrames.count == previousThumbFrames.count else {
      previousThumbFrames = currentFrames
      stableFrameCount = 0
      return false
    }

    // 按标题排序后逐一比较位置
    let sortedCurrent = currentFrames.sorted { $0.title < $1.title }
    let sortedPrevious = previousThumbFrames.sorted { $0.title < $1.title }

    var allStable = true
    for i in 0..<sortedCurrent.count {
      guard sortedCurrent[i].title == sortedPrevious[i].title else {
        allStable = false
        break
      }
      let cf = sortedCurrent[i].frame
      let pf = sortedPrevious[i].frame
      if abs(cf.origin.x - pf.origin.x) > frameTolerance ||
         abs(cf.origin.y - pf.origin.y) > frameTolerance ||
         abs(cf.width - pf.width) > frameTolerance ||
         abs(cf.height - pf.height) > frameTolerance {
        allStable = false
        break
      }
    }

    previousThumbFrames = currentFrames

    if allStable {
      stableFrameCount += 1
      if stableFrameCount >= requiredStableRounds {
        return true
      }
    } else {
      stableFrameCount = 0
    }

    return false
  }
}
