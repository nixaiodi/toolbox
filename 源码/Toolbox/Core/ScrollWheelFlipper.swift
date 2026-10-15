// Copyright 2026 Toolbox. All rights reserved.
//
// ScrollWheelFlipper.swift
// 鼠标滚轮方向翻转器（2026-10-15 v6：独立回调线程 + 字段写回开关）
//
// v6 架构（方案 A，对标调研见 文档/评估报告/2026-10-09-滚轮翻转开源对标调研.md）：
//   v5（常驻 tap + 挂主 RunLoop + 三组字段全写）遗留两个嫌疑根因：
//   1) 回调排队在主 RunLoop（.commonModes），与 MC hover/剪贴板等共用主线程，
//      主线程卡顿 + tap 超时禁用/恢复的瞬间事件流断裂 → 滚轮「一下一下不跟手」。
//      对标 Scroll Reverser：tap 回调跑在独立串行队列的 RunLoop，与主线程解耦。
//   2) 无条件三组字段全写（Delta/FixedPt/Point 全翻），对标 LinearMouse
//      ReverseScrollingTransformer：只翻 DeltaAxis，系统按内部系数重算其余字段；
//      三组全写存在双重翻转/平滑打架风险（v4 漏 FixedPt 与 v5 全写之间取中）。
//   字段策略做成编译开关 scrollFlipWriteAllFields：默认 false（只翻 Delta，
//   LinearMouse 语义）；真机 A/B 手感不佳改 true（回退 v5 全写语义）。
// 红线不变：掩码只挂 scrollWheel（绝不挂 mouseMoved）；触控板 continuous=1 早退。
// 线程模型：tap 挂独立串行队列 RunLoop；decisionState 与 tap 属性一律走 lock
//   （v5 靠「主 RunLoop 独占」免锁的前提随线程分离失效）。

import Combine
import CoreGraphics
import Foundation

/// 字段写回策略开关（真机 A/B：false = 只翻 DeltaAxis（LinearMouse 语义）；
/// true = v5 三组全写语义）。手感不佳把这里改 true 重编即可回退。
private let scrollFlipWriteAllFields = false

/// 鼠标滚轮方向翻转器（v6 独立回调线程专用 tap）
final class ScrollWheelFlipper {

  private let settingsService: SettingsService
  private var tap: CFMachPort?
  private var runLoopSource: CFRunLoopSource?

  /// tap 回调专用串行队列 + RunLoop（对标 Scroll Reverser：与主线程解耦，
  /// 主线程卡顿不再表现为滚轮不灵敏）
  private static let tapQueue = DispatchQueue(label: "com.toolbox.scrollflip.tap", qos: .userInteractive)
  private static var tapRunLoop: CFRunLoop?

  private var _isEnabled: Bool = false
  /// 全部共享状态（tap / runLoopSource / _isEnabled / decisionState）统一走此锁
  /// （v5 靠主 RunLoop 独占免锁的前提随线程分离失效，必须显式加锁）
  private let lock = NSLock()

  /// 判定状态（信息不足沿用上次，门禁 ScrollFlipDecisionTests 钉死）
  private var decisionState = ScrollFlipDecisionState()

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

  private var cancellables = Set<AnyCancellable>()

  deinit {
    uninstall()
    cancellables.removeAll()
  }

  // MARK: - 生命周期（兼容 AppDelegate 调用链）

  func register(with manager: EventTapManager) {
    updateState()
  }

  @discardableResult
  func install() -> Bool {
    guard isEnabled else { return false }
    createTapIfNeeded()
    Logger.info("ScrollWheelFlipper: 就绪（v6 独立回调线程，掩码仅 scrollWheel）", module: "ScrollFlip")
    return currentTap() != nil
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

  /// 权限丢失挂起：销毁 tap（权限失效时 tap 本就收不到事件，销毁即干净状态）
  func suspend() {
    destroyTap()
    Logger.info("ScrollWheelFlipper suspended", module: "ScrollFlip")
  }

  func resume() {
    guard isEnabled else { return }
    _ = install()
    Logger.info("ScrollWheelFlipper resumed", module: "ScrollFlip")
  }

  // MARK: - 共享状态访问（全部走 lock）

  private func currentTap() -> CFMachPort? {
    lock.lock()
    defer { lock.unlock() }
    return tap
  }

  private func setTapState(tap: CFMachPort?, source: CFRunLoopSource?) {
    lock.lock()
    defer { lock.unlock() }
    self.tap = tap
    self.runLoopSource = source
  }

  // MARK: - 常驻 tap（v6：独立串行队列 RunLoop，创建一次靠回调自动复活）

  private func createTapIfNeeded() {
    guard currentTap() == nil else { return }
    // 红线（G1）：掩码只挂 scrollWheel 一位，绝不挂 mouseMoved
    let mask: CGEventMask = 1 << CGEventType.scrollWheel.rawValue
    let tap = CGEvent.tapCreate(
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
    )
    guard let tap else {
      Logger.error("ScrollWheelFlipper: tap 创建失败", module: "ScrollFlip")
      return
    }
    let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
    setTapState(tap: tap, source: source)
    // 独立串行队列的 RunLoop（对标 Scroll Reverser）：tap 回调不再排队主线程，
    // 主线程卡顿/MC hover 不再拖慢滚轮事件链
    Self.tapQueue.async {
      let runLoop = CFRunLoopGetCurrent()
      CFRunLoopAddSource(runLoop, source, .commonModes)
      CGEvent.tapEnable(tap: tap, enable: true)
      Self.tapRunLoop = runLoop
      CFRunLoopRun()   // 常驻：本队列专用于 tap 回调
    }
  }

  private func destroyTap() {
    // 先在 tap 队列上停掉 RunLoop，再失效端口（顺序防竞态）
    Self.tapQueue.async {
      if let runLoop = Self.tapRunLoop {
        CFRunLoopStop(runLoop)
        Self.tapRunLoop = nil
      }
    }
    let (t, s) = {
      self.lock.lock()
      defer { self.lock.unlock() }
      let t = self.tap
      let s = self.runLoopSource
      self.tap = nil
      self.runLoopSource = nil
      return (t, s)
    }()
    if let t {
      CGEvent.tapEnable(tap: t, enable: false)
      CFMachPortInvalidate(t)
    }
    if let s {
      CFRunLoopSourceInvalidate(s)
    }
  }

  // MARK: - tap 回调（运行在独立串行队列）

  private func tapCallback(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
    // 对标 Scroll Reverser：tap 被禁通知是控制消息不是 NSEvent，
    // 必须先处理再转 NSEvent（否则抛异常且 tap 无法恢复）。
    // v6：tap 属性与复活全部收敛到 lock 内（消除 v5 的跨线程属性竞态）
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
      lock.lock()
      let t = tap
      let alreadyEnabled = t.map { CGEvent.tapIsEnabled(tap: $0) } ?? true
      lock.unlock()
      if let t, !alreadyEnabled {
        CGEvent.tapEnable(tap: t, enable: true)
      }
      return Unmanaged.passUnretained(event)
    }
    return handle(type: type, event: event)
  }

  // MARK: - 事件处理（v6：双早退 + 字段策略开关）

  private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
    lock.lock()
    guard type == .scrollWheel, _isEnabled else {
      lock.unlock()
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
    lock.unlock()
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
  ///   （Scroll Reverser 注释坑：先设 DeltaAxis 会令 macOS 按 8x 系数内部重算
  ///   PointDeltaAxis；逐字段读一个写一个恰好踩在丢平滑滚动的坑边）
  private func flipEvent(_ event: CGEvent) {
    if scrollFlipWriteAllFields {
      // --- v5 全写语义（回退开关）---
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
      // --- v6 Delta-only 语义（LinearMouse 对标，默认）---
      let delta1 = event.getIntegerValueField(.scrollWheelEventDeltaAxis1)
      let delta2 = event.getIntegerValueField(.scrollWheelEventDeltaAxis2)
      event.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: -delta1)
      if delta2 != 0 {
        event.setIntegerValueField(.scrollWheelEventDeltaAxis2, value: -delta2)
      }
    }
  }
}
