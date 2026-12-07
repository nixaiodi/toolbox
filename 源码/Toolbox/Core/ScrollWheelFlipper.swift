// Copyright 2026 Toolbox. All rights reserved.
//
// ScrollWheelFlipper.swift
// 纯方向反转器（独立专用线程 CGEventTap + IOHID 精确设备归因 + 原位字段全翻）
//
// 架构要点：
// 1. 仅做纯方向反转（不做平滑补帧）：原位取反并放行，完整保留系统原生加速曲线与手感。
// 2. 独立 Thread + CFRunLoop（.userInteractive QoS）：绝不用 DispatchQueue 承载 CFRunLoopRun，
//    避免主线程或串口队列卡死导致系统超时禁用 tap（kCGEventTapDisabledByTimeout）。
// 3. 能耗零额外唤醒：掩码只挂 scrollWheel（绝不挂 mouseMoved）；开关关闭即销毁 tap，
//    全局暂停/睡眠仅停用 tap 不销毁线程；回调内零日志 I/O、零 NSEvent 构造、零 Timer。
// 4. 双重防「滑动中途突然反向又恢复」：
//    - IOHID SenderID 精确区分触控板与鼠标 + 三组轴字段（Delta/FixedPt/Point）全翻；
//    - 85ms 内孤立单格编码器物理回弹杂散去抖（ScrollFlipPolicy）。

import Combine
import CoreGraphics
import Foundation
import os.lock

/// 鼠标滚轮纯方向反转器
final class ScrollWheelFlipper {

  private let settingsService: SettingsService
  private let deviceClassifier = ScrollDeviceClassifier()

  /// tap 专用线程与它的 RunLoop
  private var tapThread: Thread?
  private var tapRunLoop: CFRunLoop?
  private var tap: CFMachPort?
  private var runLoopSource: CFRunLoopSource?

  /// 世代号：每次销毁 +1，防止旧线程延迟回写
  private var generation: Int = 0

  /// 生命周期锁（仅用于 install/destroy/suspend/resume 等低频控制操作）
  private let lifecycleLock = NSLock()
  /// 热路径状态锁（os_unfair_lock 纳秒级，保护高频只读标志）
  private var stateLock = os_unfair_lock()

  private var _isEnabled: Bool
  private var _isPaused: Bool
  private var _bounceFilterEnabled: Bool

  /// 策略状态：仅在 tapThread 回调内单线程访问，无需加锁
  private var policyState = ScrollFlipPolicyState()

  /// 系统自动禁用恢复日志节流（防止异常机器刷屏）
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
    if UserDefaults.standard.object(forKey: AppSettings.enableScrollBounceFilter) != nil {
      self._bounceFilterEnabled = UserDefaults.standard.bool(forKey: AppSettings.enableScrollBounceFilter)
    } else {
      self._bounceFilterEnabled = true
    }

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
  }

  deinit {
    uninstall()
    cancellables.removeAll()
  }

  // MARK: - 生命周期

  /// 启动或复用常驻 tap（受开关与暂停态控制）
  @discardableResult
  func install() -> Bool {
    syncState()
    return currentTap() != nil
  }

  /// 彻底卸载 tap 并停止专用线程
  func uninstall() {
    destroyTap()
    Logger.info("ScrollWheelFlipper uninstalled", module: "ScrollFlip")
  }

  /// 睡眠或权限撤销：只停用 tap，保留专用线程（唤醒时秒级恢复）
  func suspend() {
    if let t = currentTap() {
      CGEvent.tapEnable(tap: t, enable: false)
    }
    Logger.info("ScrollWheelFlipper suspended（tap 已停用，线程保留）", module: "ScrollFlip")
  }

  /// 唤醒或权限恢复：重新启用或必要时重建
  func resume() {
    syncState()
  }

  // MARK: - Private Lifecycle

  private func syncState() {
    os_unfair_lock_lock(&stateLock)
    let enabled = _isEnabled
    let paused = _isPaused
    // 同步一次隐藏诊断逃生门开关（非高频热路径）
    if UserDefaults.standard.object(forKey: AppSettings.enableScrollBounceFilter) != nil {
      _bounceFilterEnabled = UserDefaults.standard.bool(forKey: AppSettings.enableScrollBounceFilter)
    } else {
      _bounceFilterEnabled = true
    }
    os_unfair_lock_unlock(&stateLock)

    guard enabled else {
      destroyTap()
      return
    }

    if paused {
      if let t = currentTap() {
        CGEvent.tapEnable(tap: t, enable: false)
      }
      return
    }

    if let existing = currentTap(), isTapThreadAlive() {
      let ok = ensureTapEnabled(existing)
      if !ok {
        Logger.warning("ScrollWheelFlipper: 常驻 tap 无法重新启用 → 重建", module: "ScrollFlip")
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
    Logger.info("ScrollWheelFlipper: 就绪（纯方向反转，独立线程CFRunLoop，\(hidMode)）", module: "ScrollFlip")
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

  // MARK: - Tap Callback（运行在专用线程，极致轻量）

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

    guard type == .scrollWheel, isActive else {
      return Unmanaged.passUnretained(event)
    }

    let delta1 = event.getIntegerValueField(.scrollWheelEventDeltaAxis1)
    let delta2 = event.getIntegerValueField(.scrollWheelEventDeltaAxis2)
    let fixed1 = event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1)
    let fixed2 = event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2)
    let point1 = event.getDoubleValueField(.scrollWheelEventPointDeltaAxis1)
    let point2 = event.getDoubleValueField(.scrollWheelEventPointDeltaAxis2)
    let isContinuous = event.getIntegerValueField(.scrollWheelEventIsContinuous) == 1

    let deviceSource = deviceClassifier.classify(event: event)
    let snapshot = ScrollEventSnapshot(
      deviceSource: deviceSource,
      isContinuous: isContinuous,
      delta1: delta1,
      delta2: delta2,
      fixed1: fixed1,
      fixed2: fixed2,
      point1: point1,
      point2: point2,
      timestamp: ProcessInfo.processInfo.systemUptime
    )

    os_unfair_lock_lock(&stateLock)
    let bounceFilter = _bounceFilterEnabled
    os_unfair_lock_unlock(&stateLock)

    let action = ScrollFlipPolicy.evaluate(
      snapshot,
      bounceFilterEnabled: bounceFilter,
      state: &policyState
    )

    switch action {
    case .passthrough:
      return Unmanaged.passUnretained(event)
    case .suppressBounce:
      // 丢弃 85ms 内的编码器单脉冲物理回弹杂散，防止画面往反方向跳一下
      return nil
    case .flip:
      flipEventInPlace(
        event,
        delta1: delta1,
        delta2: delta2,
        fixed1: fixed1,
        fixed2: fixed2,
        point1: point1,
        point2: point2
      )
      return Unmanaged.passUnretained(event)
    }
  }

  /// 原位写回：必须按 Delta → FixedPt → Point 顺序三组同号全翻，
  /// 避免先写 Delta 触发系统按 8x 系数重算 Point 破坏平滑/细粒度滚轮流。
  private func flipEventInPlace(
    _ event: CGEvent,
    delta1: Int64,
    delta2: Int64,
    fixed1: Double,
    fixed2: Double,
    point1: Double,
    point2: Double
  ) {
    if delta1 != 0 {
      event.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: -delta1)
    }
    if delta2 != 0 {
      event.setIntegerValueField(.scrollWheelEventDeltaAxis2, value: -delta2)
    }
    if fixed1 != 0 {
      event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: -fixed1)
    }
    if fixed2 != 0 {
      event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: -fixed2)
    }
    if point1 != 0 {
      event.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: -point1)
    }
    if point2 != 0 {
      event.setDoubleValueField(.scrollWheelEventPointDeltaAxis2, value: -point2)
    }
  }
}
