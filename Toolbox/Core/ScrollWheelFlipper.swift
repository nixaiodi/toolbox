import CoreGraphics
import Combine
import Foundation

/// 鼠标滚轮方向翻转器
/// 仅翻转鼠标滚轮事件，触控板事件保持原样
class ScrollWheelFlipper {

  private var eventTap: CFMachPort?
  private var runLoopSource: CFRunLoopSource?
  private let settingsService: SettingsService

  private var _isEnabled: Bool = false
  private let lock = NSLock()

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

  func install() -> Bool {
    let eventMask: CGEventMask = (1 << CGEventType.scrollWheel.rawValue)

    guard let tap = CGEvent.tapCreate(
      tap: .cgSessionEventTap,
      place: .headInsertEventTap,
      options: .defaultTap,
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
    if event.type == .tapDisabledByTimeout || event.type == .tapDisabledByUserInput {
      if let tap = eventTap {
        CGEvent.tapEnable(tap: tap, enable: true)
      }
      return Unmanaged.passUnretained(event)
    }

    guard isEnabled else { return Unmanaged.passUnretained(event) }

    // 检测是否为触控板
    let isContinuous = event.getIntegerValueField(.scrollWheelEventIsContinuous)

    // 触控板：isContinuous = 1，直接放行
    if isContinuous == 1 {
      return Unmanaged.passUnretained(event)
    }

    // 鼠标滚轮：isContinuous = 0，翻转方向
    // 直接修改原始事件，不创建新事件，保证流畅性
    flipEvent(event)
    return Unmanaged.passUnretained(event)
  }

  /// 直接修改原始事件的滚动方向
  private func flipEvent(_ event: CGEvent) {
    // 翻转整数 delta
    let delta1 = event.getIntegerValueField(.scrollWheelEventDeltaAxis1)
    let delta2 = event.getIntegerValueField(.scrollWheelEventDeltaAxis2)

    event.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: -delta1)
    if delta2 != 0 {
      event.setIntegerValueField(.scrollWheelEventDeltaAxis2, value: -delta2)
    }

    // 翻转连续 delta（高精度滚轮）
    let pointDelta1 = event.getDoubleValueField(.scrollWheelEventPointDeltaAxis1)
    let pointDelta2 = event.getDoubleValueField(.scrollWheelEventPointDeltaAxis2)

    event.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: -pointDelta1)
    if pointDelta2 != 0 {
      event.setDoubleValueField(.scrollWheelEventPointDeltaAxis2, value: -pointDelta2)
    }
  }
}
