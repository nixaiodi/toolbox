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
  /// 快速跨缩略图缝隙时 hit-test 会短暂 nil；延迟隐藏避免红点闪烁丢失。
  private var pendingHideWork: DispatchWorkItem?
  private let hideLinger: TimeInterval = 0.25

  weak var hoverTracker: WindowHoverTracker?
  weak var actionExecutor: WindowActionExecutor?
  var onDockedWindowClicked: ((CGWindowID, pid_t) -> Void)?
  private weak var eventTapManager: EventTapManager?

  // MARK: - Public Methods

  /// P-7：MC 会话开始——tap 注册覆盖**整个会话期**（含无高亮时刻），
  /// mouseMoved 才能从"空白处进入缩略图"的第一刻就被捕获，实现即时显点。
  /// 会话结束时 endSession() 注销；MC 非激活期 tap 仍为零开销（P-1 语义不变）。
  func beginSession() {
    enableBadgeEventTap()
  }

  /// P-7：MC 会话结束——隐藏高亮并注销 tap（会话期注册的对称收口）。
  func endSession() {
    hideHighlightNow()
    disableBadgeEventTap()
  }

  /// 在指定 bounds 上显示红点（零动画，直接跳变）
  func showHighlight(on bounds: CGRect) {
    pendingHideWork?.cancel()
    pendingHideWork = nil
    guard bounds != currentHoverBounds else { return }
    Logger.info("[DotDiag] show bounds=(\(Int(bounds.minX)),\(Int(bounds.minY)),\(Int(bounds.width))×\(Int(bounds.height)))", module: "Badge")
    // P-7：AX 在 MC 内部动画期会报中间态小 frame——太小就不显示，避免"半个红点"
    // 小 frame 时也不立刻灭点，走 linger，避免动画中间态把红点闪掉
    guard min(bounds.width, bounds.height) >= 14 else {
      Logger.info("[DotDiag] show rejected (small frame)", module: "Badge")
      hideHighlight()
      return
    }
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
    // P-7：强制整体重绘，确保红点画在新 frame 的正确位置（消灭跳变期裁剪伪影）
    overlay.contentView?.needsDisplay = true
  }

  /// 隐藏（默认 linger，跨缝不闪；意图性关闭用 hideHighlightNow）。
  /// P-7：只隐藏视觉，**不再注销 tap**——会话期内 tap 常驻。
  func hideHighlight() {
    pendingHideWork?.cancel()
    let work = DispatchWorkItem { [weak self] in
      guard let self else { return }
      self.pendingHideWork = nil
      self.doHideHighlight()
    }
    pendingHideWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + hideLinger, execute: work)
  }

  /// 立即隐藏（Esc / 点击退出 / 会话结束 / 按住 ⌘ 等意图性关闭）
  func hideHighlightNow() {
    pendingHideWork?.cancel()
    pendingHideWork = nil
    doHideHighlight()
  }

  private func doHideHighlight() {
    Logger.info("[DotDiag] hide (last bounds=\(currentHoverBounds.map { "\(Int($0.minX)),\(Int($0.minY)),\(Int($0.width))×\(Int($0.height))" } ?? "nil"))", module: "Badge")
    currentHoverBounds = nil
    overlayWindow?.orderOut(nil)
  }

  // MARK: - Close

  private func handleCloseClick() {
    guard let hover = hoverTracker?.getThreadSafeHoverWindow() else { return }
    hideHighlightNow()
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

  /// P-7：mouseMoved 节流阈值（30ms ≈ 33Hz 上限；AX 缩略图缓存 200ms，多为缓存命中）
  private var lastHoverUpdateTime: CFAbsoluteTime = 0
  private let hoverUpdateMinInterval: CFTimeInterval = 0.03

  func handleEvent(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent) -> EventTapResult {
    if type == .mouseMoved {
      // P-7：事件直驱悬停更新——移到 A 即显 A、移到 B 即显 B，无 100ms 轮询跟随
      let now = CFAbsoluteTimeGetCurrent()   // 坑#9：计时一律 CFAbsoluteTimeGetCurrent
      if now - lastHoverUpdateTime >= hoverUpdateMinInterval {
        lastHoverUpdateTime = now
        hoverTracker?.updateHoverNow()
      }
      if event.flags.contains(.maskCommand) {
        DispatchQueue.main.async { self.hideHighlightNow() }
      }
      return .passthrough
    }

    if type == .keyDown {
      if event.getIntegerValueField(.keyboardEventKeycode) == 48, event.flags.contains(.maskCommand) {
        DispatchQueue.main.async { self.hideHighlightNow() }
        return .passthrough
      }
      // P-8b：Esc（keycode 53）是 MC 的标准退出键——预测性熄灭红点，
      // 不等 MC 退出动画走完（空间切换/层消失信号都晚于用户动作）。
      if event.getIntegerValueField(.keyboardEventKeycode) == 53 {
        DispatchQueue.main.async { self.hideHighlightNow() }
      }
      return .passthrough
    }

    guard type == .leftMouseDown else { return .passthrough }

    // 红点优先
    if processCloseDotClick(event: event) == .consume { return .consume }

    // 已吸附窗口主体点击
    if let hover = hoverTracker?.queryHoverWindowAtMouse(), hover.isDocked, hover.windowID > 0 {
      hideHighlightNow()
      onDockedWindowClicked?(hover.windowID, hover.pid)
      return .consume
    }

    // P-8b：MC 里点击缩略图（非吸附窗）= 选中窗口退出 MC——预测性熄灭红点。
    // 事件继续 passthrough（原生选中不受影响）；若点击并未真正退出 MC
    // （边缘情况），悬停轮询会自愈性重新点亮，无害。
    hideHighlightNow()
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
