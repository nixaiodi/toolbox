// Copyright 2026 Toolbox. All rights reserved.
//
// CleaningModeController.swift
// 工具箱 清理模式（F2）：全局锁定键盘，长按 ⌘L 三秒解锁
//
// 场景：擦拭键盘/屏幕时防止误触。锁定期间通过统一 CGEvent Tap 消费全部
// 键盘事件（keyDown/keyUp/flagsChanged），系统内任何应用都收不到键盘输入；
// 触控板与鼠标事件不在掩码内，完全不受影响。
//
// 解锁手势（唯一途径）：⌘ 与 L 两键同时按住、无任何其他修饰键/其他按键，
// 持续 3 秒。严格规则：
// - 长按期间按下任何其他键 → 本次进度立即作废，须重按 ⌘L 重新计满；
// - 连发（autorepeat）不算重按；
// - Shift/Control/Option/Fn/CapsLock 任一出现即视为不合格组合。
//
// 安全设计：
// - 锁定态仅存内存（isCleaningModeActive 不持久化），进程退出/崩溃时 tap 随
//   Mach port 销毁，键盘必然恢复；
// - 安全输入（Secure Event Input，如密码框）占用时系统不向本进程投递键盘事件，
//   锁定失效开放；开启前拒绝、锁定期间每 2 秒复检并在 HUD 提示，解除后自动恢复。
//
// 能耗合规：未锁定时不注册到 EventTapManager（零注册零开销）；锁定期间的唯一
// 定时器为 2s 安全输入复检 Timer，解锁即 invalidate；进度环 Timer 仅在按住
// 手势进行中存活（见 CleaningModeOverlayWindow）。

import CoreGraphics
import AppKit
import Carbon.HIToolbox
import Combine

/// 清理模式控制器
class CleaningModeController: EventHandler {

  // MARK: - EventHandler Protocol

  var eventMask: CGEventMask {
    return (1 << CGEventType.keyDown.rawValue) |
           (1 << CGEventType.keyUp.rawValue) |
           (1 << CGEventType.flagsChanged.rawValue)
  }

  var needsDefaultTap: Bool { true }   // 需要消费事件
  var eventPriority: Int { 100 }       // 最高优先级：锁定期间最先消费键盘事件

  func tapDisabled() {
    // EventTapManager 会自动重新启用 tap；短暂间隙内键盘可能穿透，属已知可接受边界
    Logger.warning("CleaningMode: tap disabled by system, will be re-enabled by EventTapManager", module: "CleanMode")
  }

  // MARK: - Constants

  /// 解锁需持续按住的时长（秒）
  static let holdDuration: TimeInterval = 3.0
  /// L 键的 keyCode
  private let keyCodeL: Int64 = 37

  // MARK: - Dependencies

  private let settingsService: SettingsService
  private weak var eventTapManager: EventTapManager?

  // MARK: - State（全部仅在主线程访问：tap 的 run loop source 挂在主线程）

  /// 是否处于锁定中（内部真实状态；开关语义以 settingsService 为准）
  private var isActive = false

  /// ⌘ 当前是否按住（由 flagsChanged 维护）
  private var commandDown = false
  /// L 当前是否按住（由 keyDown/keyUp 维护；外来按键会将其作废，须重按）
  private var lDown = false
  /// 3 秒倒计时任务（nil = 无进行中的手势）
  private var holdWorkItem: DispatchWorkItem?
  /// 进行中手势的起始时间（nil = 无进行中的手势；供 HUD 进度计算）
  private var holdStartDate: Date?

  /// 安全输入复检 Timer（仅锁定期间存活）
  private var secureInputTimer: Timer?
  /// 上一次安全输入状态（仅用于日志去重）
  private var lastSecureInputState = false

  // MARK: - Overlay

  private var overlayWindow: CleaningModeOverlayWindow?

  // MARK: - Initialization

  init(settingsService: SettingsService) {
    self.settingsService = settingsService

    // 开关变化 → 启停锁定（P0-8 可逆化同款即时生效模式）
    settingsService.$isCleaningModeActive
      .receive(on: DispatchQueue.main)
      .sink { [weak self] enabled in
        if enabled {
          self?.tryActivate()
        } else {
          self?.deactivate(unlockedByGesture: self?.pendingUnlock ?? false)
        }
      }
      .store(in: &cancellables)
  }

  /// unlockViaGesture 在改写设置前的标记：让订阅方知道这次关闭是手势达成（HUD 播成功动画）
  private var pendingUnlock = false

  private var cancellables = Set<AnyCancellable>()

  deinit {
    uninstall()
    cancellables.removeAll()
  }

  // MARK: - Public Methods

  /// 保存 EventTapManager 引用（不立即注册；未锁定时零开销）
  func register(with manager: EventTapManager) {
    self.eventTapManager = manager
  }

  /// 完全卸载（teardown 用）
  func uninstall() {
    pendingUnlock = false
    deactivate(unlockedByGesture: false)
    Logger.info("CleaningMode uninstalled", module: "CleanMode")
  }

  // MARK: - Activate / Deactivate

  private func tryActivate() {
    guard !isActive else { return }
    guard let manager = eventTapManager else {
      Logger.error("CleaningMode: EventTapManager not set", module: "CleanMode")
      settingsService.isCleaningModeActive = false
      return
    }

    // 安全输入预检：密码框等场景下系统不向我们投递键盘事件，锁定形同虚设
    if IsSecureEventInputEnabled() {
      Logger.warning("CleaningMode: secure event input active — refusing to lock", module: "CleanMode")
      DispatchQueue.main.async {
        self.settingsService.isCleaningModeActive = false
      }
      showTransientRefusal()
      return
    }

    isActive = true
    resetGestureState()
    lastSecureInputState = IsSecureEventInputEnabled()

    manager.register(self)
    startSecureInputWatch()
    ensureOverlay().showLocked()

    Logger.info("CleaningMode: keyboard LOCKED (long-press ⌘L \(Self.holdDuration)s to unlock)", module: "CleanMode")
  }

  /// 退出锁定。unlockedByGesture 决定 HUD 是否播「已解锁」成功动画
  private func deactivate(unlockedByGesture: Bool) {
    let wasActive = isActive
    pendingUnlock = false
    isActive = false
    resetGestureState()
    stopSecureInputWatch()
    if wasActive {
      eventTapManager?.unregister(self)
    }
    if let overlay = overlayWindow {
      if unlockedByGesture {
        overlay.showUnlocked()
      } else if wasActive {
        overlay.holdDidEnd()
        overlay.orderOut(nil)
        overlayWindow = nil
      }
      // 未激活过的关闭（如开关被回退）无需动 HUD
    }
    if wasActive {
      Logger.info("CleaningMode: keyboard UNLOCKED\(unlockedByGesture ? " (gesture)" : "")", module: "CleanMode")
    }
  }

  /// 手势倒计时到期：达成解锁条件
  private func unlockViaGesture() {
    guard isActive else { return }
    holdWorkItem = nil
    holdStartDate = nil
    pendingUnlock = true
    overlayWindow?.holdDidEnd()
    settingsService.isCleaningModeActive = false   // 驱动 deactivate(unlockedByGesture: true)
  }

  // MARK: - EventHandler

  func handleEvent(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent
  ) -> EventTapResult {
    guard isActive else { return .passthrough }

    switch type {
    case .keyDown:
      // 连发不算新按键，静默吞掉
      if event.getIntegerValueField(.keyboardEventAutorepeat) != 1 {
        handleKeyDown(keyCode: event.getIntegerValueField(.keyboardEventKeycode))
      }
      return .consume

    case .keyUp:
      handleKeyUp(keyCode: event.getIntegerValueField(.keyboardEventKeycode))
      return .consume

    case .flagsChanged:
      handleFlagsChanged(event.flags)
      return .consume

    default:
      // 掩码只含上述三类，兜底消费，保证锁定期间不放行任何键盘事件
      return .consume
    }
  }

  // MARK: - Gesture State Machine（主线程）

  private func handleKeyDown(keyCode: Int64) {
    if keyCode == keyCodeL {
      lDown = true
      evaluateHoldCondition()
    } else {
      // 外来按键：作废本次进度，必须重按 L 才能再次计时（严格防误触）
      if lDown || holdWorkItem != nil {
        Logger.debug("CleaningMode: foreign key \(keyCode) — hold attempt invalidated", module: "CleanMode")
      }
      lDown = false
      cancelHold()
    }
  }

  private func handleKeyUp(keyCode: Int64) {
    guard keyCode == keyCodeL else { return }
    lDown = false
    cancelHold()
  }

  private func handleFlagsChanged(_ flags: CGEventFlags) {
    let hasCommand = flags.contains(.maskCommand)
    let hasDisqualifier = flags.contains(.maskShift) ||
      flags.contains(.maskControl) ||
      flags.contains(.maskAlternate) ||
      flags.contains(.maskSecondaryFn) ||
      flags.contains(.maskAlphaShift)

    if hasCommand && !hasDisqualifier {
      commandDown = true
      evaluateHoldCondition()   // 兼容「先按 L 再按 ⌘」的顺序
    } else {
      commandDown = false
      // 与字母键同规则：混入其他修饰键（或 ⌘ 松开）即作废进度，须重按 ⌘L
      lDown = false
      cancelHold()
    }
  }

  /// ⌘ 与 L 同时按住且无进行中的手势 → 启动 3 秒倒计时
  private func evaluateHoldCondition() {
    guard commandDown, lDown, holdWorkItem == nil else { return }
    let startDate = Date()
    holdStartDate = startDate
    let item = DispatchWorkItem { [weak self] in
      self?.unlockViaGesture()
    }
    holdWorkItem = item
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.holdDuration, execute: item)
    overlayWindow?.holdDidBegin(startDate: startDate)
    Logger.debug("CleaningMode: unlock hold started", module: "CleanMode")
  }

  /// 取消进行中的手势（松开任一键 / 组合不再纯粹）
  private func cancelHold() {
    guard holdWorkItem != nil else {
      holdStartDate = nil
      return
    }
    holdWorkItem?.cancel()
    holdWorkItem = nil
    holdStartDate = nil
    overlayWindow?.holdDidEnd()
  }

  private func resetGestureState() {
    holdWorkItem?.cancel()
    holdWorkItem = nil
    holdStartDate = nil
    commandDown = false
    lDown = false
  }

  /// 供 HUD 进度计算使用
  fileprivate var currentHoldStart: Date? { holdStartDate }

  // MARK: - Secure Input Watch

  private func startSecureInputWatch() {
    stopSecureInputWatch()
    let timer = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in
      self?.checkSecureInput()
    }
    RunLoop.main.add(timer, forMode: .common)
    secureInputTimer = timer
  }

  private func stopSecureInputWatch() {
    secureInputTimer?.invalidate()
    secureInputTimer = nil
  }

  private func checkSecureInput() {
    guard isActive else { return }
    let secure = IsSecureEventInputEnabled()
    overlayWindow?.setSecureWarning(visible: secure)
    guard secure != lastSecureInputState else { return }
    lastSecureInputState = secure
    if secure {
      Logger.warning("CleaningMode: secure event input engaged — keystroke blocking suspended by system (fail-open)", module: "CleanMode")
    } else {
      Logger.info("CleaningMode: secure event input cleared — locking resumed", module: "CleanMode")
    }
  }

  // MARK: - Overlay

  private func ensureOverlay() -> CleaningModeOverlayWindow {
    if let existing = overlayWindow {
      return existing
    }
    let window = CleaningModeOverlayWindow(holdDuration: Self.holdDuration)
    window.onDismissed = { [weak self, weak window] in
      guard let self, let window, !self.isActive, self.overlayWindow === window else { return }
      self.overlayWindow = nil
    }
    overlayWindow = window
    return window
  }

  /// 安全输入占用时的拒绝提示（短暂显示后自动消失）
  private func showTransientRefusal() {
    let overlay = ensureOverlay()
    overlay.showRefused()
  }
}
