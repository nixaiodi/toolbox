// Copyright 2026 Toolbox. All rights reserved.
//
// ScrollWheelFlipper.swift
// 鼠标滚轮方向反转 + 两段惯性平滑引擎（CADisplayLink 垂直同步 + IOHID 精确设备归因）
//
// 架构要点：
// 1. 独立 Thread + CFRunLoop（.userInteractive QoS）：tapCallback 绝不阻塞在主线程，
//    并处理 tapDisabledByTimeout 自动恢复。
// 2. 设备归因：ScrollDeviceClassifier 读取 IOHID SenderID 与 IORegistry 属性
//    （HIDMouseScrollAcceleration vs HIDTrackpadScrollAcceleration），彻底避免误判触控板；
//    触控板接管时立即清空鼠标平滑残余并原样放行。
// 3. 顺滑与惯性手感：竖直滚轮离散输入喂入 ScrollSmoothingEngine，由仅在滚动期存活的
//    CADisplayLink 按屏幕刷新率逐帧输出带 Tracking(1/2/4) 与 Momentum(1/2/3)
//    相位的连续事件（isContinuous=1）；排空宽限结束立即 invalidate 归零能耗。
// 4. 高速物理回弹去抖：对活跃连滚 <120ms 内突现的反向脉冲（无论系统加速后 d1=1 还是 d1=5）
//    先挂起冻结输出，由下一事件确认（同向到达即丢弃杂散、连反合并提交、停顿补发）。

import AppKit
import Combine
import CoreGraphics
import Foundation
import QuartzCore
import os.lock

/// 垂直同步补帧驱动：对齐鼠标所在显示器的 CADisplayLink，仅滚动/惯性期间运行（R1 零常驻）
fileprivate final class SmoothFrameDriver: NSObject {

  var onTick: (() -> Void)?

  private let fallbackRate: Double
  private let lock = NSLock()
  private var generation: UInt64 = 0
  private var link: CADisplayLink?
  private var fallbackTimer: DispatchSourceTimer?
  private let fallbackQueue = DispatchQueue(
    label: "com.toolbox.scroll-flip.smooth-fallback",
    qos: .userInteractive
  )

  init(fallbackRate: Double) {
    self.fallbackRate = max(60, fallbackRate)
  }

  var isRunning: Bool {
    lock.lock()
    defer { lock.unlock() }
    return link != nil || fallbackTimer != nil
  }

  func start() {
    lock.lock()
    if link != nil || fallbackTimer != nil {
      lock.unlock()
      return
    }
    generation &+= 1
    let myGen = generation
    lock.unlock()

    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.lock.lock()
      guard self.generation == myGen, self.link == nil, self.fallbackTimer == nil else {
        self.lock.unlock()
        return
      }
      self.lock.unlock()

      if let screen = Self.scrollScreen() {
        let newLink = screen.displayLink(target: self, selector: #selector(self.tick(_:)))
        newLink.add(to: .main, forMode: .common)
        self.lock.lock()
        if self.generation == myGen {
          self.link = newLink
          self.lock.unlock()
        } else {
          self.lock.unlock()
          newLink.invalidate()
        }
        return
      }
      self.startFallbackTimer(generation: myGen)
    }
  }

  func stop() {
    lock.lock()
    generation &+= 1
    let current = link
    link = nil
    let timer = fallbackTimer
    fallbackTimer = nil
    lock.unlock()

    if let current {
      if Thread.isMainThread {
        current.invalidate()
      } else {
        DispatchQueue.main.async { current.invalidate() }
      }
    }
    timer?.cancel()
  }

  @objc private func tick(_ link: CADisplayLink) {
    onTick?()
  }

  private func startFallbackTimer(generation myGen: UInt64) {
    let interval = 1.0 / fallbackRate
    let timer = DispatchSource.makeTimerSource(queue: fallbackQueue)
    timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .microseconds(300))
    timer.setEventHandler { [weak self] in
      self?.onTick?()
    }
    lock.lock()
    if generation == myGen {
      fallbackTimer = timer
      lock.unlock()
      timer.resume()
    } else {
      lock.unlock()
      timer.cancel()
    }
  }

  private static func scrollScreen() -> NSScreen? {
    let cursor = NSEvent.mouseLocation
    if let hit = NSScreen.screens.first(where: { $0.frame.contains(cursor) }) {
      return hit
    }
    return NSScreen.main ?? NSScreen.screens.first
  }
}

/// 鼠标滚轮方向反转与平滑惯性控制器
final class ScrollWheelFlipper {

  /// 合成连续事件标记（防 tap 自噬死循环）
  private static let syntheticMarker: Int64 = 0x5442_5343
  /// 攒够 >= 0.5px 再发送整数像素，亚像素残差回补进下一帧
  private static let smoothPostThreshold: Double = 0.5

  private let settingsService: SettingsService
  private let deviceClassifier = ScrollDeviceClassifier()

  private var tapThread: Thread?
  private var tapRunLoop: CFRunLoop?
  private var tap: CFMachPort?
  private var runLoopSource: CFRunLoopSource?

  private var generation: Int = 0
  private let lifecycleLock = NSLock()
  private var stateLock = os_unfair_lock()

  private var _isEnabled: Bool
  private var _isPaused: Bool
  private var _isSmoothEnabled: Bool
  private var _bounceFilterEnabled: Bool

  /// 非平滑降级路径用的无缓冲去抖状态（仅 tapThread 单线程访问）
  private var purePolicyState = ScrollFlipPolicyState()

  /// 平滑引擎共享状态（tapThread 入库 与 补帧线程 step 共用）
  private let smoothLock = NSLock()
  private var smoothEngine = ScrollSmoothingEngine()
  private var phaseSequencer = ScrollGesturePhaseSequencer()
  private var smoothLastIngestUptime: UInt64 = 0
  private var smoothLastTickUptime: UInt64 = 0
  private var smoothPending: Double = 0
  private var smoothDriver: SmoothFrameDriver?

  /// 测试期轻量异步抓拍环形缓冲区（仅 tapThread 访问）
  private struct TraceEntry {
    let seq: Int
    let dtMs: Int
    let senderID: UInt64
    let source: ScrollDeviceSource
    let isContinuous: Bool
    let delta1: Int64
    let fixed1: Double
    let point1: Double
    let delta2: Int64
    let tag: String
  }

  private var traceRing: [TraceEntry] = []
  private var traceSeq: Int = 0
  private var lastTraceUptime: TimeInterval = 0
  private var lastTraceSign: Int = 0
  private var postAnomalyRemaining: Int = 0
  private let traceLogQueue = DispatchQueue(label: "com.toolbox.scroll-flip.trace", qos: .utility)

  private var reviveLogCount = 0
  private var cancellables = Set<AnyCancellable>()

  private var isActive: Bool {
    os_unfair_lock_lock(&stateLock)
    let enabled = _isEnabled
    let paused = _isPaused
    os_unfair_lock_unlock(&stateLock)
    return enabled && !paused
  }

  init(settingsService: SettingsService) {
    self.settingsService = settingsService
    self._isEnabled = settingsService.enableScrollWheelFlip
    self._isPaused = settingsService.isPaused
    self._isSmoothEnabled = Self.readDefaultBool(AppSettings.enableScrollSmooth, defaultValue: true)
    self._bounceFilterEnabled = Self.readDefaultBool(AppSettings.enableScrollBounceFilter, defaultValue: true)

    let refreshRate = Double(NSScreen.screens.map { $0.maximumFramesPerSecond }.max() ?? 60)
    let driver = SmoothFrameDriver(fallbackRate: min(180, max(90, refreshRate * 3)))
    driver.onTick = { [weak self] in
      self?.smoothTick()
    }
    self.smoothDriver = driver

    settingsService.$enableScrollWheelFlip
      .dropFirst()
      .receive(on: DispatchQueue.main)
      .sink { [weak self] newValue in
        guard let self else { return }
        os_unfair_lock_lock(&self.stateLock)
        self._isEnabled = newValue
        os_unfair_lock_unlock(&self.stateLock)
        self.syncState()
      }
      .store(in: &cancellables)

    settingsService.$isPaused
      .dropFirst()
      .receive(on: DispatchQueue.main)
      .sink { [weak self] newValue in
        guard let self else { return }
        os_unfair_lock_lock(&self.stateLock)
        self._isPaused = newValue
        os_unfair_lock_unlock(&self.stateLock)
        self.syncState()
      }
      .store(in: &cancellables)

    // 外接屏热插拔或息屏时释放绑定旧屏的 CADisplayLink，防止停跳吞滚轮
    NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
      .sink { [weak self] _ in
        self?.resetSmoothing()
      }
      .store(in: &cancellables)

    NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.screensDidSleepNotification)
      .sink { [weak self] _ in
        self?.resetSmoothing()
      }
      .store(in: &cancellables)
  }

  deinit {
    uninstall()
    cancellables.removeAll()
  }

  // MARK: - 生命周期

  @discardableResult
  func install() -> Bool {
    syncState()
    return currentTap() != nil
  }

  func uninstall() {
    resetSmoothing()
    destroyTap()
    Logger.info("ScrollWheelFlipper uninstalled", module: "ScrollFlip")
  }

  func suspend() {
    resetSmoothing()
    if let t = currentTap() {
      CGEvent.tapEnable(tap: t, enable: false)
    }
    Logger.info("ScrollWheelFlipper suspended（tap 已停用，线程保留）", module: "ScrollFlip")
  }

  func resume() {
    syncState()
  }

  // MARK: - Private Lifecycle

  private static func readDefaultBool(_ key: String, defaultValue: Bool) -> Bool {
    if UserDefaults.standard.object(forKey: key) != nil {
      return UserDefaults.standard.bool(forKey: key)
    }
    return defaultValue
  }

  private func syncState() {
    let smooth = Self.readDefaultBool(AppSettings.enableScrollSmooth, defaultValue: true)
    let bounce = Self.readDefaultBool(AppSettings.enableScrollBounceFilter, defaultValue: true)

    os_unfair_lock_lock(&stateLock)
    let enabled = _isEnabled
    let paused = _isPaused
    _isSmoothEnabled = smooth
    _bounceFilterEnabled = bounce
    os_unfair_lock_unlock(&stateLock)

    guard enabled else {
      resetSmoothing()
      destroyTap()
      return
    }

    if paused {
      resetSmoothing()
      if let t = currentTap() {
        CGEvent.tapEnable(tap: t, enable: false)
      }
      return
    }

    if let existing = currentTap(), isTapThreadAlive() {
      let ok = ensureTapEnabled(existing)
      if !ok {
        Logger.warning("ScrollWheelFlipper: 常驻 tap 无法重新启用 → 重建", module: "ScrollFlip")
        resetSmoothing()
        destroyTap()
        createTap()
      }
      return
    }

    if currentTap() != nil {
      destroyTap()
    }
    createTap()
  }

  private func currentTap() -> CFMachPort? {
    lifecycleLock.lock()
    defer { lifecycleLock.unlock() }
    return tap
  }

  private func isTapThreadAlive() -> Bool {
    lifecycleLock.lock()
    defer { lifecycleLock.unlock() }
    guard let thread = tapThread else { return false }
    return !thread.isFinished && !thread.isCancelled
  }

  private func ensureTapEnabled(_ t: CFMachPort) -> Bool {
    if !CGEvent.tapIsEnabled(tap: t) {
      CGEvent.tapEnable(tap: t, enable: true)
    }
    return CGEvent.tapIsEnabled(tap: t)
  }

  private func createTap() {
    lifecycleLock.lock()
    let myGen = generation
    lifecycleLock.unlock()

    let mask: CGEventMask = 1 << CGEventType.scrollWheel.rawValue
    let userInfo = Unmanaged.passUnretained(self).toOpaque()

    let callback: CGEventTapCallBack = { _, type, event, userInfo in
      guard let userInfo else {
        return Unmanaged.passUnretained(event)
      }
      let flipper = Unmanaged<ScrollWheelFlipper>.fromOpaque(userInfo).takeUnretainedValue()
      return flipper.tapCallback(type: type, event: event)
    }

    guard let createdTap = CGEvent.tapCreate(
      tap: .cgSessionEventTap,
      place: .headInsertEventTap,
      options: .defaultTap,
      eventsOfInterest: mask,
      callback: callback,
      userInfo: userInfo
    ) else {
      Logger.error("ScrollWheelFlipper: CGEvent.tapCreate 失败（请检查辅助功能权限）", module: "ScrollFlip")
      return
    }

    guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, createdTap, 0) else {
      CFMachPortInvalidate(createdTap)
      Logger.error("ScrollWheelFlipper: 创建 RunLoopSource 失败", module: "ScrollFlip")
      return
    }

    let ready = DispatchSemaphore(value: 0)
    var spawnedRunLoop: CFRunLoop?

    let thread = Thread {
      let rl = CFRunLoopGetCurrent()
      CFRunLoopAddSource(rl, source, .commonModes)
      CGEvent.tapEnable(tap: createdTap, enable: true)
      spawnedRunLoop = rl
      ready.signal()
      CFRunLoopRun()
    }
    thread.name = "com.toolbox.scroll-flip.tap"
    thread.qualityOfService = QualityOfService.userInteractive
    thread.start()

    let waited = ready.wait(timeout: .now() + 1.0)
    guard waited == .success, let rl = spawnedRunLoop else {
      thread.cancel()
      CFRunLoopSourceInvalidate(source)
      CFMachPortInvalidate(createdTap)
      Logger.error("ScrollWheelFlipper: 专用 tap 线程启动超时", module: "ScrollFlip")
      return
    }

    lifecycleLock.lock()
    guard generation == myGen else {
      lifecycleLock.unlock()
      CGEvent.tapEnable(tap: createdTap, enable: false)
      CFRunLoopStop(rl)
      CFRunLoopSourceInvalidate(source)
      CFMachPortInvalidate(createdTap)
      return
    }
    self.tap = createdTap
    self.runLoopSource = source
    self.tapRunLoop = rl
    self.tapThread = thread
    lifecycleLock.unlock()

    let hidMode = deviceClassifier.isHardwareAttributionAvailable ? "IOHID硬件归因" : "isContinuous回退"
    Logger.info("ScrollWheelFlipper: 就绪（两段惯性平滑+方向反转，独立线程CFRunLoop，\(hidMode)）", module: "ScrollFlip")
  }

  private func destroyTap() {
    var t: CFMachPort?
    var s: CFRunLoopSource?
    var rl: CFRunLoop?

    lifecycleLock.lock()
    generation += 1
    t = tap
    s = runLoopSource
    rl = tapRunLoop
    tap = nil
    runLoopSource = nil
    tapRunLoop = nil
    tapThread = nil
    lifecycleLock.unlock()

    if let t {
      CGEvent.tapEnable(tap: t, enable: false)
    }
    if let rl {
      CFRunLoopStop(rl)
    }
    if let s {
      CFRunLoopSourceInvalidate(s)
    }
    if let t {
      CFMachPortInvalidate(t)
    }
  }

  // MARK: - Tap Callback（运行在专用线程）

  private func tapCallback(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
      if isActive, let t = currentTap(), !CGEvent.tapIsEnabled(tap: t) {
        CGEvent.tapEnable(tap: t, enable: true)
        if reviveLogCount < 5 {
          reviveLogCount += 1
          Logger.warning(
            "ScrollWheelFlipper: tap 被系统禁用（\(type == .tapDisabledByTimeout ? "超时" : "用户输入")）→ 已自动恢复",
            module: "ScrollFlip"
          )
        }
      }
      return Unmanaged.passUnretained(event)
    }

    guard type == .scrollWheel else {
      return Unmanaged.passUnretained(event)
    }

    // 本进程发出的合成平滑帧：最高速 O(1) 原样放行，防 tap 自噬死循环
    if event.getIntegerValueField(.eventSourceUserData) == Self.syntheticMarker {
      return Unmanaged.passUnretained(event)
    }

    guard isActive else {
      return Unmanaged.passUnretained(event)
    }

    let delta1 = event.getIntegerValueField(.scrollWheelEventDeltaAxis1)
    let delta2 = event.getIntegerValueField(.scrollWheelEventDeltaAxis2)
    let fixed1 = event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1)
    let fixed2 = event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2)
    let point1 = event.getDoubleValueField(.scrollWheelEventPointDeltaAxis1)
    let point2 = event.getDoubleValueField(.scrollWheelEventPointDeltaAxis2)
    let isContinuous = event.getIntegerValueField(.scrollWheelEventIsContinuous) == 1

    let now = ProcessInfo.processInfo.systemUptime
    let (deviceSource, senderID) = deviceClassifier.classifyWithSenderID(event: event)
    let snapshot = ScrollEventSnapshot(
      deviceSource: deviceSource,
      isContinuous: isContinuous,
      delta1: delta1,
      delta2: delta2,
      fixed1: fixed1,
      fixed2: fixed2,
      point1: point1,
      point2: point2,
      timestamp: now
    )

    os_unfair_lock_lock(&stateLock)
    let smoothEnabled = _isSmoothEnabled
    let bounceFilter = _bounceFilterEnabled
    os_unfair_lock_unlock(&stateLock)

    // 触控板或全零事件：清空鼠标平滑残余，原样放行
    guard ScrollFlipPolicy.isTargetMouse(snapshot) else {
      if smoothEnabled && deviceSource == .trackpad {
        resetSmoothing()
      }
      if deviceSource != .trackpad && snapshot.hasScrollAmount {
        recordTrace(
          uptime: now, senderID: senderID, source: deviceSource, isContinuous: isContinuous,
          delta1: delta1, fixed1: fixed1, point1: point1, delta2: delta2,
          sign: snapshot.primaryVerticalSign, tag: "PASS_UNEXPECTED", triggerReason: "非触控板被放行"
        )
      }
      return Unmanaged.passUnretained(event)
    }

    // 优先走平滑+两段惯性引擎（仅纯竖直滚轮；横向/斜向滚轮走立即原位反转）
    if smoothEnabled {
      let pxY = ScrollSmoothingEngine.pixelDelta(point: point1, fixed: fixed1, lines: delta1)
      let pxX = ScrollSmoothingEngine.pixelDelta(point: point2, fixed: fixed2, lines: delta2)
      if pxX == 0, pxY != 0 {
        let traceTag = feedSmoothing(pixels: -pxY)
        let trigger: String?
        if traceTag == "HELD" {
          trigger = "挂起疑似高速回弹"
        } else if traceTag == "DROPPED_BOUNCE" {
          trigger = "已丢弃确认回弹杂散"
        } else {
          trigger = nil
        }
        recordTrace(
          uptime: now, senderID: senderID, source: deviceSource, isContinuous: isContinuous,
          delta1: delta1, fixed1: fixed1, point1: point1, delta2: delta2,
          sign: snapshot.primaryVerticalSign, tag: traceTag, triggerReason: trigger
        )
        return nil
      }
      if pxX != 0, pxY != 0 {
        resetSmoothing()
      }
    }

    // 降级路径（横向滚轮或关闭平滑时）：走纯方向反转 + 85ms 回弹过滤
    let action = ScrollFlipPolicy.evaluate(
      snapshot,
      bounceFilterEnabled: bounceFilter,
      state: &purePolicyState
    )
    switch action {
    case .passthrough:
      return Unmanaged.passUnretained(event)
    case .suppressBounce:
      recordTrace(
        uptime: now, senderID: senderID, source: deviceSource, isContinuous: isContinuous,
        delta1: delta1, fixed1: fixed1, point1: point1, delta2: delta2,
        sign: snapshot.primaryVerticalSign, tag: "SUPPRESS", triggerReason: "降级路径已抑制回弹"
      )
      return nil
    case .flip:
      flipEventInPlace(
        event,
        delta1: delta1, delta2: delta2,
        fixed1: fixed1, fixed2: fixed2,
        point1: point1, point2: point2
      )
      return Unmanaged.passUnretained(event)
    }
  }

  private func flipEventInPlace(
    _ event: CGEvent,
    delta1: Int64, delta2: Int64,
    fixed1: Double, fixed2: Double,
    point1: Double, point2: Double
  ) {
    if delta1 != 0 { event.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: -delta1) }
    if delta2 != 0 { event.setIntegerValueField(.scrollWheelEventDeltaAxis2, value: -delta2) }
    if fixed1 != 0 { event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: -fixed1) }
    if fixed2 != 0 { event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: -fixed2) }
    if point1 != 0 { event.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: -point1) }
    if point2 != 0 { event.setDoubleValueField(.scrollWheelEventPointDeltaAxis2, value: -point2) }
  }

  // MARK: - 平滑与惯性补帧

  private func feedSmoothing(pixels: Double) -> String {
    let now = DispatchTime.now().uptimeNanoseconds
    smoothLock.lock()
    var interval: Double? = nil
    if smoothLastIngestUptime != 0 {
      let gap = Double(now &- smoothLastIngestUptime) / 1_000_000_000
      if gap < ScrollSmoothingEngine.rhythmGate {
        interval = gap
      }
    }
    smoothLastIngestUptime = now

    let hadPending = smoothEngine.pendingReversal != nil
    let prevPendingDir = smoothEngine.pendingReversal.map { $0.pixels > 0 ? 1.0 : -1.0 }
    _ = smoothEngine.ingest(pixels: pixels, sinceLast: interval)
    let isHeldNow = smoothEngine.pendingReversal != nil
    smoothLock.unlock()

    ensureSmoothDriver()

    if isHeldNow {
      return "HELD"
    }
    if hadPending, let prevPendingDir {
      let curDir = pixels > 0 ? 1.0 : -1.0
      return curDir == prevPendingDir ? "COMMIT_REV" : "DROPPED_BOUNCE"
    }
    return "SMOOTH"
  }

  private func ensureSmoothDriver() {
    guard let driver = smoothDriver else { return }
    smoothLock.lock()
    let running = driver.isRunning
    if !running {
      smoothLastTickUptime = DispatchTime.now().uptimeNanoseconds
    }
    smoothLock.unlock()
    guard !running else { return }
    driver.start()
  }

  private func smoothTick() {
    let now = DispatchTime.now().uptimeNanoseconds
    smoothLock.lock()
    let dt = smoothLastTickUptime == 0 ? 0 : Double(now &- smoothLastTickUptime) / 1_000_000_000
    smoothLastTickUptime = now

    let inputAge: Double = smoothLastIngestUptime == 0
      ? .infinity
      : Double(now &- smoothLastIngestUptime) / 1_000_000_000

    let frame = smoothEngine.step(dt: dt, inputAge: inputAge)
    let needed = smoothEngine.needsDrive
    var outgoing: Double? = nil
    if let frame {
      smoothPending += frame
    }
    if abs(smoothPending) >= Self.smoothPostThreshold {
      let (delivered, residue) = ScrollSmoothingEngine.splitForPublish(smoothPending)
      if delivered != 0 {
        outgoing = delivered
        smoothPending = residue
      }
    }
    if !needed {
      if outgoing == nil, abs(smoothPending) >= 1 {
        let (delivered, residue) = ScrollSmoothingEngine.splitForPublish(smoothPending)
        if delivered != 0 {
          outgoing = delivered
          smoothPending = residue
        }
      }
      smoothPending = 0
    }
    let frames = phaseSequencer.frames(
      dy: outgoing,
      inputAge: needed ? inputAge : 0,
      needed: needed
    )
    smoothLock.unlock()

    for f in frames { publish(f) }
    if !needed {
      stopSmoothDriver()
    }
  }

  private func publish(_ frame: ScrollGesturePhaseSequencer.Frame) {
    switch frame {
    case let .frame(dy, scrollPhase, momentumPhase):
      postSmoothEvent(dy: dy, scrollPhase: scrollPhase, momentumPhase: momentumPhase)
    case let .phase(scrollPhase, momentumPhase):
      postSmoothEvent(dy: 0, scrollPhase: scrollPhase, momentumPhase: momentumPhase)
    }
  }

  private func postSmoothEvent(dy: Double, scrollPhase: Double, momentumPhase: Double) {
    let wheel = Int32(max(-32000, min(32000, dy.rounded())))
    guard let event = CGEvent(
      scrollWheelEvent2Source: nil,
      units: .pixel,
      wheelCount: 1,
      wheel1: wheel,
      wheel2: 0,
      wheel3: 0
    ) else { return }
    event.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: dy)
    event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
    event.setDoubleValueField(.scrollWheelEventScrollPhase, value: scrollPhase)
    event.setDoubleValueField(.scrollWheelEventMomentumPhase, value: momentumPhase)
    event.setIntegerValueField(.eventSourceUserData, value: Self.syntheticMarker)
    event.post(tap: .cghidEventTap)
  }

  private func stopSmoothDriver() {
    smoothLock.lock()
    smoothLastTickUptime = 0
    smoothLock.unlock()
    smoothDriver?.stop()
  }

  private func resetSmoothing() {
    smoothLock.lock()
    smoothEngine.reset()
    smoothLastIngestUptime = 0
    smoothPending = 0
    phaseSequencer.reset()
    smoothLock.unlock()
    stopSmoothDriver()
  }

  // MARK: - 异常瞬时抓拍

  private func recordTrace(
    uptime: TimeInterval,
    senderID: UInt64,
    source: ScrollDeviceSource,
    isContinuous: Bool,
    delta1: Int64,
    fixed1: Double,
    point1: Double,
    delta2: Int64,
    sign: Int,
    tag: String,
    triggerReason: String?
  ) {
    traceSeq += 1
    let dtMs = lastTraceUptime > 0 ? Int(((uptime - lastTraceUptime) * 1000.0).rounded()) : -1
    let isNewBurst = dtMs < 0 || dtMs > 600
    let entry = TraceEntry(
      seq: traceSeq,
      dtMs: dtMs,
      senderID: senderID,
      source: source,
      isContinuous: isContinuous,
      delta1: delta1,
      fixed1: fixed1,
      point1: point1,
      delta2: delta2,
      tag: tag
    )
    traceRing.append(entry)
    if traceRing.count > 10 {
      traceRing.removeFirst(traceRing.count - 10)
    }

    let reversedWithinBurst = !isNewBurst && sign != 0 && lastTraceSign != 0 && sign != lastTraceSign
    let reason = triggerReason ?? (reversedWithinBurst ? "同次滚动内方向反转" : nil)

    if let reason {
      let snapshotRing = traceRing
      postAnomalyRemaining = 2
      traceLogQueue.async {
        let lines = snapshotRing.map { item in
          let src = item.source == .mouse ? "mouse" : (item.source == .trackpad ? "trackpad" : "unknown")
          return String(
            format: "#%d dt=%dms sid=0x%llx src=%@ cont=%d d1=%lld f1=%.3f p1=%.2f d2=%lld -> %@",
            item.seq, item.dtMs, item.senderID, src, item.isContinuous ? 1 : 0,
            item.delta1, item.fixed1, item.point1, item.delta2, item.tag
          )
        }.joined(separator: " | ")
        Logger.info("抓拍[\(reason)]: \(lines)", module: "ScrollTrace")
      }
    } else if postAnomalyRemaining > 0 {
      postAnomalyRemaining -= 1
      let single = entry
      traceLogQueue.async {
        let src = single.source == .mouse ? "mouse" : (single.source == .trackpad ? "trackpad" : "unknown")
        Logger.info(
          String(
            format: "后续 #%d dt=%dms sid=0x%llx src=%@ cont=%d d1=%lld f1=%.3f p1=%.2f d2=%lld -> %@",
            single.seq, single.dtMs, single.senderID, src, single.isContinuous ? 1 : 0,
            single.delta1, single.fixed1, single.point1, single.delta2, single.tag
          ),
          module: "ScrollTrace"
        )
      }
    }

    lastTraceUptime = uptime
    if sign != 0 {
      lastTraceSign = sign
    }
  }
}
