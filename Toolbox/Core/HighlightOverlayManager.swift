// Copyright 2026 Toolbox. All rights reserved.
//
// HighlightOverlayManager.swift
// 工具箱 MC 悬停覆盖层管理
//
// 管理 HighlightOverlayWindow 的显示/隐藏/移动。
// 零动画：setFrame 走 CATransaction.setDisableActions，orderFront 仅首次。
// bounds 为 CGWindow 坐标系（左上原点），内部转 AppKit 后直接 setFrame。

import AppKit

class HighlightOverlayManager: EventHandler {

  // MARK: - EventHandler Protocol

  var eventMask: CGEventMask {
    return (1 << CGEventType.leftMouseDown.rawValue) |
           (1 << CGEventType.keyDown.rawValue) |
           (1 << CGEventType.mouseMoved.rawValue)
  }

  var needsDefaultTap: Bool { true }

  func tapDisabled() {
    Logger.warning("HighlightOverlayManager: tap disabled", module: "Badge")
  }

  // MARK: - Properties

  private var overlayWindow: HighlightOverlayWindow?
  private var currentHoverBounds: CGRect?

  weak var hoverTracker: WindowHoverTracker?
  weak var actionExecutor: WindowActionExecutor?
  var onDockedWindowClicked: ((CGWindowID, pid_t) -> Void)?
  private weak var eventTapManager: EventTapManager?

  // MARK: - Public Methods

  /// 在指定 bounds 上显示压暗+红点（零动画，直接跳变）
  func showHighlight(on bounds: CGRect) {
    guard bounds != currentHoverBounds else { return }
    currentHoverBounds = bounds

    if overlayWindow == nil {
      let w = HighlightOverlayWindow()
      w.highlightView?.onCloseClick = { [weak self] in self?.handleCloseClick() }
      overlayWindow = w
    }
    guard let overlay = overlayWindow else { return }

    // CG → AppKit 坐标，overlay 与缩略图等大（红点画在内部，无需外扩）
    let frame = CGWindowHelpers.cgRectToFlipped(bounds)

    let wasVisible = overlay.isVisible
    overlay.setFrame(frame, display: true)
    if !wasVisible {
      overlay.orderFrontRegardless()
    }

    enableBadgeEventTap()
  }

  /// 隐藏（零动画）
  func hideHighlight() {
    currentHoverBounds = nil
    disableBadgeEventTap()
    overlayWindow?.orderOut(nil)
  }

  // MARK: - Close

  private func handleCloseClick() {
    guard let hover = hoverTracker?.getThreadSafeHoverWindow() else { return }
    hideHighlight()
    guard let executor = actionExecutor else { return }
    Logger.info("Close: '\(hover.windowName ?? "?")'", module: "Badge")
    executor.closeWindow(
      pid: hover.pid, windowID: hover.windowID,
      windowName: hover.windowName, bounds: hover.bounds,
      axElement: hover.axElement
    )
  }

  // MARK: - MC Dismiss

  func dismissMissionControl() {
    guard let src = CGEventSource(stateID: .combinedSessionState) else { return }
    CGEvent(keyboardEventSource: src, virtualKey: 53, keyDown: true)?.post(tap: .cghidEventTap)
    CGEvent(keyboardEventSource: src, virtualKey: 53, keyDown: false)?.post(tap: .cghidEventTap)
  }

  // MARK: - EventTapManager

  func register(with manager: EventTapManager) {
    self.eventTapManager = manager
  }

  private func enableBadgeEventTap() {
    eventTapManager?.register(self)
  }

  private func disableBadgeEventTap() {
    guard eventTapManager?.isRegistered(self) == true else { return }
    eventTapManager?.unregister(self)
  }

  // MARK: - EventHandler

  func handleEvent(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent) -> EventTapResult {
    if type == .mouseMoved {
      if event.flags.contains(.maskCommand) {
        DispatchQueue.main.async { self.hideHighlight() }
      }
      return .passthrough
    }

    if type == .keyDown {
      if event.getIntegerValueField(.keyboardEventKeycode) == 48, event.flags.contains(.maskCommand) {
        DispatchQueue.main.async { self.hideHighlight() }
        return .passthrough
      }
      // P-8b：Esc（keycode 53）是 MC 的标准退出键——预测性熄灭红点，
      // 不等 MC 退出动画走完（空间切换/层消失信号都晚于用户动作）。
      if event.getIntegerValueField(.keyboardEventKeycode) == 53 {
        DispatchQueue.main.async { self.hideHighlight() }
      }
      return .passthrough
    }

    guard type == .leftMouseDown else { return .passthrough }

    // 红点优先
    if processCloseDotClick(event: event) == .consume { return .consume }

    // 已吸附窗口主体点击
    if let hover = hoverTracker?.queryHoverWindowAtMouse(), hover.isDocked, hover.windowID > 0 {
      hideHighlight()
      onDockedWindowClicked?(hover.windowID, hover.pid)
      return .consume
    }

    // P-8b：MC 里点击缩略图（非吸附窗）= 选中窗口退出 MC——预测性熄灭红点。
    // 事件继续 passthrough（原生选中不受影响）；若点击并未真正退出 MC
    // （边缘情况），悬停轮询会自愈性重新点亮，无害。
    hideHighlight()
    return .passthrough
  }

  private func processCloseDotClick(event: CGEvent) -> EventTapResult {
    guard let overlay = overlayWindow, overlay.isVisible,
          let hv = overlay.highlightView else {
      return .passthrough
    }

    let appKitPoint = CGWindowHelpers.cgToFlipped(event.location)
    let localPoint = CGPoint(
      x: appKitPoint.x - overlay.frame.origin.x,
      y: appKitPoint.y - overlay.frame.origin.y
    )

    guard hv.closeDotRect.insetBy(dx: -5, dy: -5).contains(localPoint) else {
      return .passthrough
    }

    DispatchQueue.main.async { [weak self] in self?.handleCloseClick() }
    return .consume
  }
}
