// Copyright 2026 Toolbox. All rights reserved.
//
// KeyboardInterceptor.swift
// 工具箱 CGEvent Tap 全局键盘拦截
//
// 通过 CGEvent Tap 拦截全局键盘事件，仅在以下条件全部满足时拦截：
// 1. MC 激活（missionControlDetector.isMissionControlActive == true）
// 2. 有悬停窗口（windowHoverTracker.currentHoverWindow != nil）
// 3. 对应功能开关已启用
// 4. 按键为 Cmd+Q 或 Cmd+W（不含其他修饰键）
//
// CGEvent Tap 回调通过 userInfo (Unmanaged.passUnretained(self).toOpaque()) 获取 self 引用。
// Event Tap 被禁用时自动重新启用。

import CoreGraphics
import AppKit

/// 键盘事件拦截器
class KeyboardInterceptor: EventHandler {

  // MARK: - EventHandler Protocol

  var eventMask: CGEventMask {
    return (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)
  }

  /// 必须 active：handleEvent 对 ⌘Q/⌘W 返回 .consume，listen-only 下系统会忽略 nil
  var needsDefaultTap: Bool { true }

  func tapDisabled() {
    Logger.warning("KeyboardInterceptor: tap disabled by system, will be re-enabled by EventTapManager", module: "KeyIntercept")
  }

  // MARK: - Dependencies

  private let missionControlDetector: MissionControlDetector
  private let windowHoverTracker: WindowHoverTracker
  private let settingsService: SettingsService
  private let actionExecutor: WindowActionExecutor
  private weak var eventTapManager: EventTapManager?
  weak var effectCoordinator: MCExitEffectCoordinator?
  var onWillPerformWindowAction: (() -> Void)?

  /// Q 键的 keyCode
  private let keyCodeQ: Int64 = 12
  /// W 键的 keyCode
  private let keyCodeW: Int64 = 13

  // MARK: - Initialization

  /// 创建键盘拦截器
  /// - Parameters:
  ///   - missionControlDetector: MC 状态检测器
  ///   - windowHoverTracker: 悬停窗口追踪器
  ///   - settingsService: 设置服务
  ///   - actionExecutor: 窗口操作执行器
  init(
    missionControlDetector: MissionControlDetector,
    windowHoverTracker: WindowHoverTracker,
    settingsService: SettingsService,
    actionExecutor: WindowActionExecutor
  ) {
    self.missionControlDetector = missionControlDetector
    self.windowHoverTracker = windowHoverTracker
    self.settingsService = settingsService
    self.actionExecutor = actionExecutor
  }

  /// 保存 EventTapManager 引用（不立即注册）
  func register(with manager: EventTapManager) {
    self.eventTapManager = manager
  }

  // MARK: - Public Methods

  /// MC 激活时：注册到 EventTapManager（开始监听键盘事件）
  func activate() {
    guard let manager = eventTapManager else { return }
    manager.register(self)
    Logger.info("Keyboard interceptor activated (MC active)", module: "KeyIntercept")
  }

  /// MC 退出时：从 EventTapManager 注销（停止监听键盘事件）
  func deactivate() {
    eventTapManager?.unregister(self)
    Logger.info("Keyboard interceptor deactivated (MC inactive)", module: "KeyIntercept")
  }

  /// 完全卸载
  func uninstall() {
    eventTapManager?.unregister(self)
    Logger.info("Keyboard interceptor uninstalled", module: "KeyIntercept")
  }

  // MARK: - Private Methods

  /// 处理拦截到的键盘事件
  func handleEvent(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent
  ) -> EventTapResult {
    let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
    let flags = event.flags

    // 仅处理 keyDown 事件
    guard type == .keyDown else {
      return .passthrough
    }

    let isCommand = flags.contains(.maskCommand)
    let isShift = flags.contains(.maskShift)
    let isControl = flags.contains(.maskControl)
    let isAlternate = flags.contains(.maskAlternate)

    // 仅拦截 Cmd+Q 和 Cmd+W（不含其他修饰键）
    guard isCommand && !isShift && !isControl && !isAlternate else {
      return .passthrough
    }

    // 仅处理 Q 或 W 键，其他 Cmd 组合直接放行
    let isQ = keyCode == keyCodeQ
    let isW = keyCode == keyCodeW
    guard isQ || isW else {
      return .passthrough
    }

    // 检查功能是否已暂停
    guard !settingsService.isPaused else {
      return .passthrough
    }

    // 使用线程安全的方式检查 MC 状态
    let mcActive = missionControlDetector.getMCActive()
    guard mcActive else {
      return .passthrough
    }

    // 实时查询鼠标下的缩略图
    guard let hoverWindow = windowHoverTracker.queryHoverWindowAtMouse() else {
      Logger.info("Cmd+\(isQ ? "Q" : "W") pressed in MC but no hover window — passing through", module: "KeyIntercept")
      return .passthrough
    }

    // v7.1→v7.2 R7：跨空间误杀兜底。悬停条目命中冻结指纹（= 上个空间的旧
    // 节点）**或** wid 解析为 0 → 吞键不执行——14:09 实证旧条目带真实 wid
    // （'微信' wid=80632、'Google Chrome' wid=80584），不拦则 ⌘W/⌘Q 真的
    // 关掉/退出上个桌面的窗。普通会话统计零误触发。只加在动作路径，不影响
    // 红点显示路径。
    if windowHoverTracker.isHoverActionSuppressed() {
      Logger.info("Cmd+\(isQ ? "Q" : "W") suppressed — hover hit a frozen pre-switch entry or unresolvable wid (space filter/W1), pid=\(hoverWindow.pid) name=\(hoverWindow.ownerName)", module: "KeyIntercept")
      return .consume
    }

    // Cmd+Q 处理
    if isQ && settingsService.enableCmdQ {
      Logger.info("Cmd+Q intercepted — quitting application PID: \(hoverWindow.pid), name: \(hoverWindow.ownerName)", module: "KeyIntercept")
      DispatchQueue.main.async { [weak self] in
        guard let self else { return }
        self.onWillPerformWindowAction?()
        let performQuit = {
          self.actionExecutor.quitApplication(pid: hoverWindow.pid)
          self.windowHoverTracker.refreshAfterWindowAction()
        }
        if let effectCoordinator = self.effectCoordinator {
          effectCoordinator.playCloseEffectThenExecute(hover: hoverWindow, isQuit: true, execute: performQuit)
        } else {
          performQuit()
        }
      }
      return .consume
    }

    // Cmd+W 处理
    if isW && settingsService.enableCmdW {
      Logger.info("Cmd+W intercepted — closing window for PID: \(hoverWindow.pid), name: \(hoverWindow.ownerName), bounds: \(hoverWindow.bounds)", module: "KeyIntercept")
      DispatchQueue.main.async { [weak self] in
        guard let self else { return }
        self.onWillPerformWindowAction?()
        let performClose = {
          self.actionExecutor.closeWindow(
            pid: hoverWindow.pid,
            windowID: hoverWindow.windowID,
            windowName: hoverWindow.windowName,
            bounds: hoverWindow.bounds,
            axElement: hoverWindow.axElement
          )
          self.windowHoverTracker.refreshAfterWindowAction()
        }
        if let effectCoordinator = self.effectCoordinator {
          effectCoordinator.playCloseEffectThenExecute(hover: hoverWindow, isQuit: false, execute: performClose)
        } else {
          performClose()
        }
      }
      return .consume
    }

    Logger.info("Cmd+\(isQ ? "Q" : "W") in MC but feature disabled — passing through", module: "KeyIntercept")
    return .passthrough
  }
}
