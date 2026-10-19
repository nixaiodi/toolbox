// Copyright 2026 Toolbox. All rights reserved.
//
// ScrollWheelFlipper.swift
// 鼠标滚轮方向翻转器（2026-10-19 v7：tap 生命周期修正）
//
// v6（2026-10-15）把 tap 挂到 DispatchQueue 的 RunLoop 上，并用 destroyTap() 里
// 排队的 block 去 CFRunLoopStop——**串行队列线程一旦进入 CFRunLoopRun 就永远回不来**，
// 之后排进该队列的任何 block（停止 RunLoop / 新 tap 加源 / tapEnable）都永不执行。
// 结果：睡眠唤醒（systemWillSleep → suspend() → destroyTap()，唤醒 → resume()）
// 或「翻转滚轮」开关关→开后，新 tap 建出来却永远 enable 不了 → 翻转彻底失效，
// 直到重启 App。真机取证：进程 2026-10-16 13:27 启动，此后系统睡眠多次，
// 用户 2026-10-19 报修「鼠标反转失效」。
//
// v7 线程模型：
//   - tap 挂**独立 Thread** 的 RunLoop（控制块不再和 RunLoop 抢同一个持有者）；
//   - suspend()/resume() 只 enable/disable tap，不销毁线程（睡眠不再杀 tap）；
//   - uninstall()/重建才 CFRunLoopStop（线程安全，可从任意线程调）+ 世代号防旧线程回写；
//   - install() 发现 tap 在但被禁用（系统静默禁用）→ 当场 enable，失败即重建。
// 红线不变：掩码只挂 scrollWheel（绝不挂 mouseMoved）；触控板 continuous=1 早退；
// 空闲零 Timer 零唤醒（tap 是被动端口）。

import Combine
import CoreGraphics
import Foundation

/// 字段写回策略开关（真机 A/B：false = 只翻 DeltaAxis（LinearMouse 语义）；
/// true = v5 三组全写语义）。手感不佳把这里改 true 重编即可回退。
private let scrollFlipWriteAllFields = false

/// 鼠标滚轮方向翻转器（专用线程 + 常驻 tap）
final class ScrollWheelFlipper {

  private let settingsService: SettingsService

  /// tap 专用线程与它的 RunLoop（⚠ 绝不能用 DispatchQueue 承载 CFRunLoopRun，
  /// 原因见文件头 v7 说明）
  private var tapThread: Thread?
  private var tapRunLoop: CFRunLoop?
  private var tap: CFMachPort?
  private var runLoopSource: CFRunLoopSource?

  /// 世代号：每次销毁 +1，旧线程迟到的状态回写一律丢弃
  private var generation: Int = 0

  private var _isEnabled: Bool = false
  /// 共享状态（tap / source / 开关）统一走此锁（回调在专用线程，主线程会并发读写）
  private let lock = NSLock()

  /// 判定状态（信息不足沿用上次，门禁 ScrollFlipDecisionTests 钉死）
  private var decisionState = ScrollFlipDecisionState()

  /// tap 被系统禁用后自动复活的日志节流（避免异常机型刷屏）
  private var reviveLogCount = 0

  private var cancellables = Set<AnyCancellable>()

  var isEnabled: Bool {
    lock.lock()
    defer { lock.unlock() }
    return _isEnabled
  }

  init(settingsService: SettingsService) {
    self.settingsService = settingsService
    self._isEnabled = settingsService.enableScrollWheelFlip
    settingsService.$enableScrollWheelFlip
      .receive(on: DispatchQueue.main)
      .sink { [weak self] newValue in
        guard let self else { return }
        self.lock.lock()
        self._isEnabled = newValue
        self.lock.unlock()
        self.updateState()
      }
      .store(in: &cancellables)
  }

  deinit {
    uninstall()
    cancellables.removeAll()
  }

  // MARK: - 生命周期（兼容 AppDelegate 调用链）

  func register(with manager: EventTapManager) {
    updateState()
  }

  /// 安装/复用 tap。已有 tap 时只做一次 enable 自检（治系统静默禁用）。
  @discardableResult
  func install() -> Bool {
    guard isEnabled else { return false }
    if let existing = currentTap() {
      if isTapThreadAlive() {
        let ok = ensureTapEnabled(existing)
        Logger.info("ScrollWheelFlipper: 复用常驻 tap（enable=\(ok)）", module: "ScrollFlip")
        return ok
      }
      // tap 在但线程已退出：先清干净再重建
      Logger.warning("ScrollWheelFlipper: tap 在位但线程已退出 → 重建", module: "ScrollFlip")
      destroyTap()
    }
    createTap()
    let ok = currentTap() != nil
    Logger.info("ScrollWheelFlipper: 就绪（v7 专用线程，掩码仅 scrollWheel，tap=\(ok)）", module: "ScrollFlip")
    return ok
  }

  func uninstall() {
    destroyTap()
    Logger.info("ScrollWheelFlipper uninstalled", module: "ScrollFlip")
  }

  func updateState() {
    if isEnabled {
      _ = install()
    } else {
      uninstall()
    }
  }

  /// 权限丢失/睡眠：只停用 tap，**不销毁线程**（v6 的 destroy 会永久杀死回调线程）
  func suspend() {
    let t = currentTap()
    if let t {
      CGEvent.tapEnable(tap: t, enable: false)
    }
    Logger.info("ScrollWheelFlipper suspended（tap 停用，线程保留）", module: "ScrollFlip")
  }

  /// 唤醒/补授：重新 enable；线程或 tap 不可用则重建
  func resume() {
    guard isEnabled else { return }
    if let t = currentTap(), isTapThreadAlive() {
      if !ensureTapEnabled(t) {
        Logger.warning("ScrollWheelFlipper: resume 时 tap 无法启用 → 重建", module: "ScrollFlip")
        destroyTap()
        createTap()
      }
    } else {
      if currentTap() != nil { destroyTap() }
      createTap()
    }
    Logger.info("ScrollWheelFlipper resumed（tap 在位=\(currentTap() != nil)）", module: "ScrollFlip")
  }

  // MARK: - 共享状态（全部走 lock）

  private func currentTap() -> CFMachPort? {
    lock.lock()
    defer { lock.unlock() }
    return tap
  }

  /// tap 线程是否还活着（含「刚建好、RunLoop 尚未登记」的启动窗口——
  /// 该窗口里绝不能判定为死线程，否则连续两次 install() 会把刚建好的 tap 拆掉）
  private func isTapThreadAlive() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return tapThread != nil
  }

  /// 确保 tap 处于启用态；返回最终状态
  private func ensureTapEnabled(_ tap: CFMachPort) -> Bool {
    if CGEvent.tapIsEnabled(tap: tap) { return true }
    CGEvent.tapEnable(tap: tap, enable: true)
    return CGEvent.tapIsEnabled(tap: tap)
  }

  // MARK: - 常驻 tap（专用线程）

  private func createTap() {
    guard currentTap() == nil else { return }
    // 红线（G1）：掩码只挂 scrollWheel 一位，绝不挂 mouseMoved
    let mask: CGEventMask = 1 << CGEventType.scrollWheel.rawValue
    guard let newTap = CGEvent.tapCreate(
      tap: .cgSessionEventTap,
      place: .headInsertEventTap,
      options: .defaultTap,
      eventsOfInterest: mask,
      callback: { _, type, event, refcon -> Unmanaged<CGEvent>? in
        guard let refcon else { return Unmanaged.passUnretained(event) }
        let flipper = Unmanaged<ScrollWheelFlipper>.fromOpaque(refcon).takeUnretainedValue()
        return flipper.tapCallback(type: type, event: event)
      },
      userInfo: Unmanaged.passUnretained(self).toOpaque()
    ) else {
      Logger.error("ScrollWheelFlipper: tap 创建失败（辅助功能权限？）", module: "ScrollFlip")
      return
    }
    let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, newTap, 0)

    lock.lock()
    generation += 1
    let gen = generation
    tap = newTap
    runLoopSource = source
    lock.unlock()

    let thread = Thread { [weak self] in
      guard let self else { return }
      let runLoop = CFRunLoopGetCurrent()
      self.lock.lock()
      guard self.generation == gen else {          // 已被销毁/重建 → 本线程作废
        self.lock.unlock()
        return
      }
      self.tapRunLoop = runLoop
      self.lock.unlock()

      CFRunLoopAddSource(runLoop, source, .commonModes)
      CGEvent.tapEnable(tap: newTap, enable: true)
      if !CGEvent.tapIsEnabled(tap: newTap) {
        Logger.error("ScrollWheelFlipper: tap enable 后仍被系统禁用（权限/系统策略）", module: "ScrollFlip")
      }
      CFRunLoopRun()

      // RunLoop 退出（uninstall/销毁）：只清理本世代状态
      self.lock.lock()
      if self.generation == gen {
        self.tapRunLoop = nil
        self.tap = nil
        self.runLoopSource = nil
        self.tapThread = nil
      }
      self.lock.unlock()
    }
    thread.name = "com.toolbox.scrollflip.tap"
    thread.qualityOfService = .userInteractive
    thread.stackSize = 512 * 1024

    lock.lock()
    tapThread = thread
    lock.unlock()
    thread.start()
  }

  private func destroyTap() {
    var t: CFMachPort?
    var s: CFRunLoopSource?
    var rl: CFRunLoop?

    lock.lock()
    generation += 1                        // 旧线程的回写一律作废
    t = tap
    s = runLoopSource
    rl = tapRunLoop
    tap = nil
    runLoopSource = nil
    tapRunLoop = nil
    tapThread = nil
    lock.unlock()

    if let t {
      CGEvent.tapEnable(tap: t, enable: false)
    }
    if let rl {
      CFRunLoopStop(rl)                    // 线程安全：可从主线程调，让该线程退出 RunLoop
    }
    if let s {
      CFRunLoopSourceInvalidate(s)
    }
    if let t {
      CFMachPortInvalidate(t)
    }
  }

  // MARK: - tap 回调（运行在专用线程）

  private func tapCallback(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
    // 对标 Scroll Reverser：tap 被禁通知是控制消息不是 NSEvent，
    // 必须先处理再转 NSEvent（否则抛异常且 tap 无法恢复）。
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
      let t = currentTap()
      if let t, !CGEvent.tapIsEnabled(tap: t) {
        CGEvent.tapEnable(tap: t, enable: true)
        if reviveLogCount < 3 {
          reviveLogCount += 1
          Logger.warning("ScrollWheelFlipper: tap 被系统禁用（\(type == .tapDisabledByTimeout ? "超时" : "用户输入")）→ 已自动复活", module: "ScrollFlip")
        }
      }
      return Unmanaged.passUnretained(event)
    }
    return handle(type: type, event: event)
  }

  // MARK: - 事件处理（判定 + 字段写回）

  private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
    guard type == .scrollWheel, isEnabled else {
      return Unmanaged.passUnretained(event)
    }
    // v5.1 判定（门禁 ScrollFlipDecisionTests 钉死同一份逻辑）：
    // continuous=1 放行（触控板）；continuous=0 一律鼠标（无论 phase 值）
    let kind = ScrollFlipDecision.classify(
      continuous: event.getIntegerValueField(.scrollWheelEventIsContinuous) == 1,
      momentumPhase: event.getDoubleValueField(.scrollWheelEventMomentumPhase),
      scrollPhase: event.getDoubleValueField(.scrollWheelEventScrollPhase),
      state: &decisionState
    )
    if kind != .mouse {
      return Unmanaged.passUnretained(event)
    }
    flipEvent(event)
    return Unmanaged.passUnretained(event)
  }

  /// v6 字段写回（两种语义，编译开关 scrollFlipWriteAllFields 切换）：
  /// - false（LinearMouse 语义，默认）：只翻 DeltaAxis1/2，系统按内部系数重算
  ///   FixedPt/Point——消除 v5 三组全写的双重翻转/平滑打架风险
  /// - true（v5 全写语义，回退用）：先读全所有字段，再按 Delta → FixedPt → Point 顺序写回
  private func flipEvent(_ event: CGEvent) {
    if scrollFlipWriteAllFields {
      let delta1 = event.getIntegerValueField(.scrollWheelEventDeltaAxis1)
      let delta2 = event.getIntegerValueField(.scrollWheelEventDeltaAxis2)
      let fixed1 = event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1)
      let fixed2 = event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2)
      let point1 = event.getDoubleValueField(.scrollWheelEventPointDeltaAxis1)
      let point2 = event.getDoubleValueField(.scrollWheelEventPointDeltaAxis2)
      event.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: -delta1)
      if delta2 != 0 {
        event.setIntegerValueField(.scrollWheelEventDeltaAxis2, value: -delta2)
      }
      event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: -fixed1)
      if fixed2 != 0 {
        event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: -fixed2)
      }
      event.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: -point1)
      if point2 != 0 {
        event.setDoubleValueField(.scrollWheelEventPointDeltaAxis2, value: -point2)
      }
    } else {
      let delta1 = event.getIntegerValueField(.scrollWheelEventDeltaAxis1)
      let delta2 = event.getIntegerValueField(.scrollWheelEventDeltaAxis2)
      if delta1 != 0 || delta2 != 0 {
        event.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: -delta1)
        if delta2 != 0 {
          event.setIntegerValueField(.scrollWheelEventDeltaAxis2, value: -delta2)
        }
      } else {
        // 兜底（2026-10-19）：部分平滑滚轮驱动会发「Delta 全零、只带 FixedPt/Point」
        // 的事件，只翻 Delta 等于整批漏翻（与 2026-10-09「方向不生效」同类症状）。
        // 仅当 Delta 全零时才翻这两组，不会与系统按 Delta 重算的路径双重翻转。
        let fixed1 = event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1)
        let fixed2 = event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2)
        let point1 = event.getDoubleValueField(.scrollWheelEventPointDeltaAxis1)
        let point2 = event.getDoubleValueField(.scrollWheelEventPointDeltaAxis2)
        if fixed1 != 0 || fixed2 != 0 {
          event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: -fixed1)
          if fixed2 != 0 {
            event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: -fixed2)
          }
        }
        if point1 != 0 || point2 != 0 {
          event.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: -point1)
          if point2 != 0 {
            event.setDoubleValueField(.scrollWheelEventPointDeltaAxis2, value: -point2)
          }
        }
      }
    }
  }
}
