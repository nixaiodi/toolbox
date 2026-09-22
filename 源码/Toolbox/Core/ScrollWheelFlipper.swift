// Copyright 2026 Toolbox. All rights reserved.
//
// ScrollWheelFlipper.swift
// 鼠标滚轮方向翻转器（2026-09-22 v4：按需创建 + 真实滚轮销毁）
//
// 用户功耗目标 G1：触控板单指/双指/三指 0；鼠标移动 0；仅鼠标滚轮有功耗。
//
// v4 架构（教训链见 MousePresenceMonitor 头注释）：
//   - 翻转 tap **平时不存在**（触控板双指滑动 = 0 唤醒）；
//   - HID 真实滚轮刻度（val!=0）→ 创建 tap + 翻转；
//   - 0.8s 无真实滚轮 → **销毁** tap（回到零唤醒态）；
//   - 鼠标移动：HID val=0 早退（纯唤醒税，小米鼠标报告格式限制）+ tap 不存在 = 接近 0。
// 无轮询（R1 合规）。

import Combine
import CoreGraphics
import Foundation

/// 鼠标滚轮方向翻转器（按需创建的专用 tap）
final class ScrollWheelFlipper {

  private let settingsService: SettingsService
  private var tap: CFMachPort?
  private var runLoopSource: CFRunLoopSource?
  private var destroyWorkItem: DispatchWorkItem?

  private var _isEnabled: Bool = false
  private let lock = NSLock()

  /// 真实滚轮静默多久后销毁 tap
  private static let destroyDelay: TimeInterval = 0.8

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
    MousePresenceMonitor.shared.start()
    MousePresenceMonitor.shared.onPresenceChanged = { [weak self] _ in
      self?.updateState()
    }
    // 真实滚轮刻度（val!=0）才创建翻转 tap——触控板/移动永远不触发
    MousePresenceMonitor.shared.onWheelActivity = { [weak self] in
      self?.armForRealWheel()
    }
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
    // v4：install 不建 tap——tap 由真实滚轮刻度按需创建（空闲零 tap）
    Logger.info("ScrollWheelFlipper: 就绪（v4 tap 按需创建/销毁）", module: "ScrollFlip")
    return true
  }

  func uninstall() {
    destroyWorkItem?.cancel()
    destroyWorkItem = nil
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

  func suspend() {
    destroyWorkItem?.cancel()
    destroyWorkItem = nil
    destroyTap()
    Logger.info("ScrollWheelFlipper suspended", module: "ScrollFlip")
  }

  func resume() {
    guard isEnabled else { return }
    _ = install()
    Logger.info("ScrollWheelFlipper resumed", module: "ScrollFlip")
  }

  // MARK: - 按需创建 / 销毁

  private func armForRealWheel() {
    guard isEnabled else { return }
    createTapIfNeeded()
    // 0.8s 无真实滚轮 → 销毁（触控板双指回到 0 唤醒）
    destroyWorkItem?.cancel()
    let work = DispatchWorkItem { [weak self] in
      guard let self else { return }
      self.destroyTap()
    }
    destroyWorkItem = work
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.destroyDelay, execute: work)
  }

  private func createTapIfNeeded() {
    guard tap == nil else { return }
    let mask: CGEventMask = 1 << CGEventType.scrollWheel.rawValue
    let tap = CGEvent.tapCreate(
      tap: .cgSessionEventTap,
      place: .headInsertEventTap,
      options: .defaultTap,
      eventsOfInterest: mask,
      callback: { _, type, event, refcon -> Unmanaged<CGEvent>? in
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
          if let refcon {
            let flipper = Unmanaged<ScrollWheelFlipper>.fromOpaque(refcon).takeUnretainedValue()
            if let tap = flipper.tap { CGEvent.tapEnable(tap: tap, enable: true) }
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

  // MARK: - 翻转

  private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
    guard type == .scrollWheel, isEnabled else {
      return Unmanaged.passUnretained(event)
    }
    // 触控板（isContinuous=1）放行；鼠标滚轮（=0）翻转
    if event.getIntegerValueField(.scrollWheelEventIsContinuous) == 1 {
      return Unmanaged.passUnretained(event)
    }
    flipEvent(event)
    return Unmanaged.passUnretained(event)
  }

  private func flipEvent(_ event: CGEvent) {
    let delta1 = event.getIntegerValueField(.scrollWheelEventDeltaAxis1)
    let delta2 = event.getIntegerValueField(.scrollWheelEventDeltaAxis2)
    event.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: -delta1)
    if delta2 != 0 {
      event.setIntegerValueField(.scrollWheelEventDeltaAxis2, value: -delta2)
    }
    let pointDelta1 = event.getDoubleValueField(.scrollWheelEventPointDeltaAxis1)
    let pointDelta2 = event.getDoubleValueField(.scrollWheelEventPointDeltaAxis2)
    event.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: -pointDelta1)
    if pointDelta2 != 0 {
      event.setDoubleValueField(.scrollWheelEventPointDeltaAxis2, value: -pointDelta2)
    }
  }
}
