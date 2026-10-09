// Copyright 2026 Toolbox. All rights reserved.
//
// ScrollWheelFlipper.swift
// 鼠标滚轮方向翻转器（2026-09-30 v5：常驻 tap + 全字段翻转 + 判定增强）
//
// v5 架构（对标调研见 文档/评估报告/2026-10-09-滚轮翻转开源对标调研.md）：
//   v4（按需创建/0.8s 销毁）教训：每次真实滚轮首刻度付一次 tapCreate 冷启动
//   （毫秒级），首格丢帧/粘滞即来源于此——用毫秒级可感知延迟换微秒级功耗，亏本。
//   开源三对标（Scroll Reverser / Mos / LinearMouse）全部 tap 常驻。
// v5 = 常驻 tap + 掩码只挂 scrollWheel（红线：绝不挂 mouseMoved）+
//   continuous/momentumPhase 双早退（触控板 0 处理）+ 回调自动复活。
// 功耗账：空闲 0 唤醒（tap 是被动回调端口）；滚轮 120 刻度/s × 4µs ≈ 0.05% CPU；
//   触控板 continuous=1 早退成本仅几微秒。G1 台账口径不变：
//   触控板 0、鼠标移动 0、仅滚轮有功耗。

import Combine
import CoreGraphics
import Foundation

/// 鼠标滚轮方向翻转器（v5 常驻专用 tap）
final class ScrollWheelFlipper {

  private let settingsService: SettingsService
  private var tap: CFMachPort?
  private var runLoopSource: CFRunLoopSource?

  private var _isEnabled: Bool = false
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
        self?.lock.lock()
        self?._isEnabled = newValue
        self?.lock.unlock()
        self?.updateState()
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
    Logger.info("ScrollWheelFlipper: 就绪（v5 常驻 tap，掩码仅 scrollWheel）", module: "ScrollFlip")
    return tap != nil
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

  // MARK: - 常驻 tap（v5：创建一次，靠回调自动复活）

  private func createTapIfNeeded() {
    guard tap == nil else { return }
    // 红线（G1）：掩码只挂 scrollWheel 一位，绝不挂 mouseMoved
    let mask: CGEventMask = 1 << CGEventType.scrollWheel.rawValue
    let tap = CGEvent.tapCreate(
      tap: .cgSessionEventTap,
      place: .headInsertEventTap,
      options: .defaultTap,
      eventsOfInterest: mask,
      callback: { _, type, event, refcon -> Unmanaged<CGEvent>? in
        // 对标 Scroll Reverser：tap 被禁通知是控制消息不是 NSEvent，
        // 必须先处理再转 NSEvent（否则抛异常且 tap 无法恢复）
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
          if let refcon {
            let flipper = Unmanaged<ScrollWheelFlipper>.fromOpaque(refcon).takeUnretainedValue()
            if let tap = flipper.tap, !CGEvent.tapIsEnabled(tap: tap) {
              CGEvent.tapEnable(tap: tap, enable: true)
            }
          }
          return Unmanaged.passUnretained(event)
        }
        guard let refcon else { return Unmanaged.passUnretained(event) }
        let flipper = Unmanaged<ScrollWheelFlipper>.fromOpaque(refcon).takeUnretainedValue()
        return flipper.handle(type: type, event: event)
      },
      userInfo: Unmanaged.passUnretained(self).toOpaque()
    )
    guard let tap else {
      Logger.error("ScrollWheelFlipper: tap 创建失败", module: "ScrollFlip")
      return
    }
    self.tap = tap
    let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
    self.runLoopSource = source
    CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    CGEvent.tapEnable(tap: tap, enable: true)
  }

  private func destroyTap() {
    if let tap {
      CGEvent.tapEnable(tap: tap, enable: false)
      CFMachPortInvalidate(tap)
    }
    if let source = runLoopSource {
      CFRunLoopSourceInvalidate(source)
      CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
    }
    tap = nil
    runLoopSource = nil
  }

  // MARK: - 事件处理（v5：双早退 + 全字段按序翻转）

  private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
    guard type == .scrollWheel, isEnabled else {
      return Unmanaged.passUnretained(event)
    }
    // v5 判定增强（门禁 ScrollFlipDecisionTests 钉死同一份逻辑）：
    // continuous=1 放行；momentum/scroll phase 非零放行；
    // 两路都无法判定沿用上一次（治「偶尔某一下没翻过来」）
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

  /// v5 全字段翻转：先读全所有字段，再按 Delta → FixedPt → Point 顺序写回。
  /// （对标 Scroll Reverser：先设 DeltaAxis 会令 macOS 按 8x 系数内部重算
  /// PointDeltaAxis，逐字段读一个写一个恰好踩在丢平滑滚动的坑边；
  /// v4 漏了 FixedPtDeltaAxis——部分 app 用它做平滑滚动，漏掉导致手感不一致）
  private func flipEvent(_ event: CGEvent) {
    // --- 先读全 ---
    let delta1 = event.getIntegerValueField(.scrollWheelEventDeltaAxis1)
    let delta2 = event.getIntegerValueField(.scrollWheelEventDeltaAxis2)
    let fixed1 = event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1)
    let fixed2 = event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2)
    let point1 = event.getDoubleValueField(.scrollWheelEventPointDeltaAxis1)
    let point2 = event.getDoubleValueField(.scrollWheelEventPointDeltaAxis2)
    // --- 再按序写回（Delta → FixedPt → Point）---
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
  }
}
