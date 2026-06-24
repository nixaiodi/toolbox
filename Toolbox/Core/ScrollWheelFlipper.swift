import CoreGraphics
import Combine
import Foundation

/// 鼠标滚轮方向翻转器
/// 仅翻转鼠标滚轮事件，触控板事件保持原样
class ScrollWheelFlipper {

  private var eventTap: CFMachPort?
  private var runLoopSource: CFRunLoopSource?
  private let settingsService: SettingsService

  /// 线程安全的启用状态缓存
  private var _isEnabled: Bool = false
  private let lock = NSLock()

  /// 是否启用翻转
  var isEnabled: Bool {
    lock.lock()
    defer { lock.unlock() }
    return _isEnabled
  }

  init(settingsService: SettingsService) {
    self.settingsService = settingsService
    self._isEnabled = settingsService.enableScrollWheelFlip
    // 监听设置变化，同步到本地缓存并更新状态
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

  func install() -> Bool {
    let eventMask: CGEventMask = (1 << CGEventType.scrollWheel.rawValue)

    guard let tap = CGEvent.tapCreate(
      tap: .cgSessionEventTap,
      place: .headInsertEventTap,
      options: .defaultTap,  // 需要 active tap 才能修改事件
      eventsOfInterest: eventMask,
      callback: { (proxy, type, event, refcon) -> Unmanaged<CGEvent>? in
        guard let refcon = refcon else { return Unmanaged.passUnretained(event) }
        let flipper = Unmanaged<ScrollWheelFlipper>.fromOpaque(refcon).takeUnretainedValue()
        return flipper.handleScrollEvent(event: event)
      },
      userInfo: Unmanaged.passUnretained(self).toOpaque()
    ) else {
      Logger.error("ScrollWheelFlipper: failed to create event tap", module: "ScrollFlip")
      return false
    }

    self.eventTap = tap
    let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
    self.runLoopSource = source
    CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
    CGEvent.tapEnable(tap: tap, enable: true)

    Logger.info("ScrollWheelFlipper installed", module: "ScrollFlip")
    return true
  }

  func uninstall() {
    if let tap = eventTap {
      CGEvent.tapEnable(tap: tap, enable: false)
      CFMachPortInvalidate(tap)
    }
    if let source = runLoopSource {
      CFRunLoopSourceInvalidate(source)
    }
    eventTap = nil
    runLoopSource = nil
    Logger.info("ScrollWheelFlipper uninstalled", module: "ScrollFlip")
  }

  func updateState() {
    let enabled = isEnabled
    if enabled {
      if eventTap == nil { _ = install() }
    } else {
      uninstall()
    }
  }

  private func handleScrollEvent(event: CGEvent) -> Unmanaged<CGEvent>? {
    // 处理 Event Tap 被禁用的情况
    if event.type == .tapDisabledByTimeout || event.type == .tapDisabledByUserInput {
      if let tap = eventTap {
        CGEvent.tapEnable(tap: tap, enable: true)
        Logger.warning("ScrollWheelFlipper: tap was disabled, re-enabled", module: "ScrollFlip")
      }
      return Unmanaged.passUnretained(event)
    }

    guard isEnabled else { return Unmanaged.passUnretained(event) }

    // 判断是否为触控板事件
    if isTrackpadEvent(event) {
      return Unmanaged.passUnretained(event)
    }

    // 鼠标事件：翻转滚动方向
    return flipScrollDirection(event: event)
  }

  /// 判断是否为触控板事件
  private func isTrackpadEvent(_ event: CGEvent) -> Bool {
    // 通过 delta 精度判断
    // 触控板的连续 delta 通常有小数部分，鼠标滚轮的 delta 是整数
    let continuousDelta1 = event.getDoubleValueField(.scrollWheelEventPointDeltaAxis1)
    let integerDelta1 = event.getIntegerValueField(.scrollWheelEventDeltaAxis1)

    // 如果连续 delta 和整数 delta 完全一致，通常是鼠标滚轮
    if integerDelta1 != 0 && continuousDelta1 == Double(integerDelta1) {
      return false  // 鼠标
    }

    // 如果连续 delta 为 0 但整数 delta 不为 0，是鼠标
    if continuousDelta1 == 0 && integerDelta1 != 0 {
      return false  // 鼠标
    }

    // 如果连续 delta 不为 0 且有小数部分，可能是触控板
    if continuousDelta1 != 0 && continuousDelta1 != Double(Int(continuousDelta1)) {
      return true  // 触控板
    }

    // 默认判断为鼠标（保守策略）
    return false
  }

  /// 翻转滚动方向
  private func flipScrollDirection(event: CGEvent) -> Unmanaged<CGEvent>? {
    // 获取当前 delta
    let deltaAxis1 = event.getIntegerValueField(.scrollWheelEventDeltaAxis1)
    let deltaAxis2 = event.getIntegerValueField(.scrollWheelEventDeltaAxis2)

    // 创建新事件
    guard let source = CGEventSource(stateID: .combinedSessionState) else {
      return Unmanaged.passUnretained(event)
    }

    guard let newEvent = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 1, wheel1: 0, wheel2: 0, wheel3: 0) else {
      return Unmanaged.passUnretained(event)
    }

    // 复制事件标志
    let flags = event.flags
    newEvent.flags = flags

    // 翻转垂直滚动
    newEvent.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: -deltaAxis1)

    // 翻转水平滚动
    if deltaAxis2 != 0 {
      newEvent.setIntegerValueField(.scrollWheelEventDeltaAxis2, value: -deltaAxis2)
    }

    // 同时翻转连续滚动的 delta（用于高精度滚轮）
    let continuousDelta1 = event.getDoubleValueField(.scrollWheelEventPointDeltaAxis1)
    let continuousDelta2 = event.getDoubleValueField(.scrollWheelEventPointDeltaAxis2)
    newEvent.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: -continuousDelta1)
    newEvent.setDoubleValueField(.scrollWheelEventPointDeltaAxis2, value: -continuousDelta2)

    Logger.debug("Scroll flipped: delta1=\(deltaAxis1) -> \(-deltaAxis1)", module: "ScrollFlip")

    return Unmanaged.passRetained(newEvent)
  }
}
