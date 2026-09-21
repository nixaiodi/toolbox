import CoreGraphics
import Combine
import Foundation

/// 鼠标滚轮方向翻转器
/// 仅翻转鼠标滚轮事件，触控板事件保持原样
class ScrollWheelFlipper: EventHandler {

  // MARK: - EventHandler Protocol

  var eventMask: CGEventMask {
    return (1 << CGEventType.scrollWheel.rawValue)
  }

  var needsDefaultTap: Bool { true }  // 需要修改滚轮事件

  func tapDisabled() {
    Logger.warning("ScrollWheelFlipper: tap disabled by system", module: "ScrollFlip")
  }

  private let settingsService: SettingsService
  private weak var eventTapManager: EventTapManager?

  private var _isEnabled: Bool = false
  private let lock = NSLock()

  var isEnabled: Bool {
    lock.lock()
    defer { lock.unlock() }
    return _isEnabled
  }

  /// 实际生效条件（2026-09-21 触控板能耗优化）：设置开启 **且外接鼠标在场**。
  /// 触控板滚动（isContinuous=1）在翻转器里直接放行不改方向——纯触控板时
  /// scrollWheel 监听是零功能收益的纯唤醒税，摘除后双指零功耗。
  private var effectivelyEnabled: Bool {
    isEnabled && MousePresenceMonitor.shared.isMousePresent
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
    // 外接鼠标在场监测（插拔回调，零轮询）：插上→注册翻转；拔掉→摘除
    MousePresenceMonitor.shared.start()
    MousePresenceMonitor.shared.onPresenceChanged = { [weak self] _ in
      self?.updateState()
    }
  }

  private var cancellables = Set<AnyCancellable>()

  deinit {
    uninstall()
    cancellables.removeAll()
  }

  /// 注册到 EventTapManager
  func register(with manager: EventTapManager) {
    self.eventTapManager = manager
    if effectivelyEnabled {
      manager.register(self)
    }
  }

  /// 返回值仅表示安装是否成功；调用点（AppDelegate 启停/唤醒）有意忽略它。
  /// 功能关闭态或无外接鼠标时不注册（滚轮事件不流经统一 tap，触控板双指零功耗）。
  @discardableResult
  func install() -> Bool {
    guard effectivelyEnabled else { return false }
    guard let manager = eventTapManager else {
      Logger.error("ScrollWheelFlipper: EventTapManager not set", module: "ScrollFlip")
      return false
    }
    manager.register(self)
    Logger.info("ScrollWheelFlipper installed via EventTapManager", module: "ScrollFlip")
    return true
  }

  func uninstall() {
    eventTapManager?.unregister(self)
    Logger.info("ScrollWheelFlipper uninstalled", module: "ScrollFlip")
  }

  func updateState() {
    let enabled = effectivelyEnabled
    if enabled {
      _ = install()  // register() 内部有幂等保护，不会重复注册
    } else {
      uninstall()
    }
  }

  /// 合盖时：从 EventTapManager 注销
  func suspend() {
    eventTapManager?.unregister(self)
    Logger.info("ScrollWheelFlipper suspended", module: "ScrollFlip")
  }

  /// 开盖时：如果功能启用且外接鼠标在场，重新注册到 EventTapManager
  func resume() {
    guard effectivelyEnabled else { return }
    _ = install()
    Logger.info("ScrollWheelFlipper resumed", module: "ScrollFlip")
  }

  func handleEvent(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent) -> EventTapResult {
    guard isEnabled else { return .passthrough }

    // 检测是否为触控板
    let isContinuous = event.getIntegerValueField(.scrollWheelEventIsContinuous)

    // 触控板：isContinuous = 1，直接放行
    if isContinuous == 1 {
      return .passthrough
    }

    // 鼠标滚轮：isContinuous = 0，翻转方向
    // 直接修改原始事件，不创建新事件，保证流畅性
    flipEvent(event)
    return .passthrough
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
