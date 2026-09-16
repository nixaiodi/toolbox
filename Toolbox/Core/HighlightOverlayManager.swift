// Copyright 2026 Toolbox. All rights reserved.
//
// HighlightOverlayManager.swift
// 工具箱 高亮覆盖层生命周期管理
//
// 管理高亮 overlay 的创建、更新、显示和隐藏。
// macOS 27 起悬停切换无动画，直接跳变到目标缩略图。
// bounds 使用 CGWindow 坐标系，需通过 cgRectToFlipped() 转换为 AppKit 坐标系
// 后设置 HighlightOverlayWindow 的 frame。
//
// 关闭按钮点击：使用 CGEvent Tap（active 模式）拦截鼠标点击事件，
// 因为 Mission Control 会绕过 NSWindow 事件路由。

import AppKit

/// 高亮覆盖层管理器
class HighlightOverlayManager: EventHandler {

  // MARK: - EventHandler Protocol

  var eventMask: CGEventMask {
    return (1 << CGEventType.leftMouseDown.rawValue) |
           (1 << CGEventType.keyDown.rawValue) |
           (1 << CGEventType.mouseMoved.rawValue)
  }

  var needsDefaultTap: Bool { true }  // 需要消费关闭按钮点击事件

  func tapDisabled() {
    Logger.warning("HighlightOverlayManager: tap disabled by system", module: "Badge")
  }

  // MARK: - Properties

  /// 高亮 overlay 窗口
  private var overlayWindow: HighlightOverlayWindow?
  /// 当前高亮的 bounds（CGWindow 坐标系）
  private var currentHoverBounds: CGRect?

  /// 关闭按钮超出窗口边缘的额外空间（与 HighlightView 保持一致）
  private let badgeOverflow: CGFloat = 16

  /// 当前悬停窗口信息（用于关闭操作）
  private var currentHoverWindow: HoverWindow?

  /// 外部引用
  weak var hoverTracker: WindowHoverTracker?
  weak var actionExecutor: WindowActionExecutor?
  var onDockedWindowClicked: ((CGWindowID, pid_t) -> Void)?
  private weak var eventTapManager: EventTapManager?

  // MARK: - Public Methods

  /// 在指定 bounds 上显示高亮（无动画，直接跳变）
  /// - Parameter bounds: 窗口边界（CGWindow 坐标系，左上角原点）
  func showHighlight(on bounds: CGRect) {
    // 避免重复设置相同 bounds
    guard bounds != currentHoverBounds else { return }
    currentHoverBounds = bounds

    // 如果 overlay 窗口不存在则创建
    if overlayWindow == nil {
      overlayWindow = HighlightOverlayWindow()
    }

    guard let overlay = overlayWindow else { return }

    let appKitFrame = CGWindowHelpers.cgRectToFlipped(bounds)

    // 扩大 overlay 窗口：左侧和顶部各扩展 badgeOverflow，给关闭按钮留出绘制空间
    let expandedFrame = NSRect(
      x: appKitFrame.minX - badgeOverflow,
      y: appKitFrame.minY,
      width: appKitFrame.width + badgeOverflow,
      height: appKitFrame.height + badgeOverflow
    )

    // 无动画：直接设置位置并显示
    if !overlay.isVisible {
      overlay.setFrame(expandedFrame, display: true)
      overlay.orderFrontRegardless()

      // 注册关闭按钮点击回调
      overlay.highlightView?.onCloseClick = { [weak self] in
        self?.handleCloseClick()
      }
    } else {
      overlay.setFrame(expandedFrame, display: true)
    }

    // 确保窗口层级
    overlay.orderFront(nil)

    // 启用 CGEvent Tap 拦截关闭按钮点击
    enableBadgeEventTap()
  }

  /// 隐藏高亮（无动画，直接隐藏）
  func hideHighlight() {
    currentHoverBounds = nil

    // 禁用 CGEvent Tap
    disableBadgeEventTap()

    guard let overlay = overlayWindow, overlay.isVisible else { return }
    overlay.orderOut(nil)
  }

  // MARK: - Close Button Handler

  /// 处理关闭按钮点击
  func handleCloseClick() {
    guard let hover = hoverTracker?.getThreadSafeHoverWindow() else {
      Logger.warning("Close click: no hover window available", module: "Badge")
      return
    }

    // 先隐藏 overlay，避免操作后显示过期信息
    hideHighlight()

    guard let executor = actionExecutor else {
      Logger.warning("Close click: no action executor", module: "Badge")
      return
    }

    Logger.info("Badge: close window '\(hover.windowName ?? "?")'", module: "Badge")
    executor.closeWindow(
      pid: hover.pid, windowID: hover.windowID,
      windowName: hover.windowName, bounds: hover.bounds,
      axElement: hover.axElement
    )
  }

  // MARK: - Mission Control Dismiss

  /// 模拟 Escape 键退出 Mission Control
  /// kVK_Escape = 53 (0x35)
  func dismissMissionControl() {
    Logger.info("Dismissing Mission Control via Escape key simulation", module: "Badge")
    let escapeKeyCode: CGKeyCode = 53  // kVK_Escape
    guard let source = CGEventSource(stateID: .combinedSessionState) else {
      Logger.warning("Failed to create CGEventSource for MC dismiss", module: "Badge")
      return
    }
    let keyDown = CGEvent(keyboardEventSource: source, virtualKey: escapeKeyCode, keyDown: true)
    let keyUp = CGEvent(keyboardEventSource: source, virtualKey: escapeKeyCode, keyDown: false)
    keyDown?.post(tap: .cghidEventTap)
    keyUp?.post(tap: .cghidEventTap)
  }

  // MARK: - EventTapManager Integration

  /// 注册到 EventTapManager（MC 激活时调用）
  func register(with manager: EventTapManager) {
    self.eventTapManager = manager
  }

  /// 启用关闭按钮事件监听
  private func enableBadgeEventTap() {
    eventTapManager?.register(self)
    Logger.debug("Close button event handler enabled via EventTapManager", module: "Badge")
  }

  /// 禁用关闭按钮事件监听（仅在已注册时注销，避免无效 rebuild）
  private func disableBadgeEventTap() {
    guard eventTapManager?.isRegistered(self) == true else { return }
    eventTapManager?.unregister(self)
  }

  // MARK: - EventHandler

  func handleEvent(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent) -> EventTapResult {
    // 鼠标移动：Cmd 键被按住说明应用切换器正在显示，隐藏高亮
    if type == .mouseMoved {
      if event.flags.contains(.maskCommand) {
        DispatchQueue.main.async { self.hideHighlight() }
      }
      return .passthrough
    }

    // 键盘事件：Cmd+Tab 立即隐藏高亮
    if type == .keyDown {
      if event.getIntegerValueField(.keyboardEventKeycode) == 48 {  // Tab
        if event.flags.contains(.maskCommand) {
          DispatchQueue.main.async { self.hideHighlight() }
        }
      }
      return .passthrough
    }

    guard type == .leftMouseDown else {
      return .passthrough
    }

    // 关闭按钮优先，避免已吸附窗口吞掉关闭操作。
    let badgeResult = processBadgeClick(event: event)
    if badgeResult == .consume { return .consume }

    // 未命中关闭按钮时，检查是否点击了已吸附的窗口缩略图主体。
    if let hover = hoverTracker?.queryHoverWindowAtMouse(), hover.isDocked, hover.windowID > 0 {
      Logger.info("Docked window clicked in MC: \(hover.ownerName) WID=\(hover.windowID)", module: "Badge")
      hideHighlight()
      onDockedWindowClicked?(hover.windowID, hover.pid)
      return .consume
    }

    return .passthrough
  }

  /// 处理 CGEvent 鼠标点击，判断是否命中关闭按钮
  func processBadgeClick(event: CGEvent) -> EventTapResult {
    guard let overlay = overlayWindow, overlay.isVisible,
          let hv = overlay.highlightView else {
      return .passthrough
    }

    let cgPoint = event.location  // CG 坐标系
    let appKitPoint = CGWindowHelpers.cgToFlipped(cgPoint)  // 转 AppKit 坐标系

    // 将全局 AppKit 坐标转换为 HighlightView 本地坐标
    let viewOrigin = overlay.frame.origin
    let localPoint = CGPoint(x: appKitPoint.x - viewOrigin.x, y: appKitPoint.y - viewOrigin.y)

    let btn = hv.closeButtonRect
    let expanded = btn.insetBy(dx: -5, dy: -5)

    guard expanded.contains(localPoint) else {
      return .passthrough
    }

    Logger.info("Close button clicked via CGEvent tap", module: "Badge")
    DispatchQueue.main.async { [weak self] in
      self?.handleCloseClick()
    }
    return .consume
  }
}
