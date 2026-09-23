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
  /// 跨缝/重排短暂 miss 时延迟隐藏（目标3 稳态=无点；linger 仅防闪断）。
  private var pendingHideWork: DispatchWorkItem?
  private let hideLinger: TimeInterval = 0.18

  weak var hoverTracker: WindowHoverTracker?
  weak var actionExecutor: WindowActionExecutor?
  var onDockedWindowClicked: ((CGWindowID, pid_t) -> Void)?
  private weak var eventTapManager: EventTapManager?

  /// 目标5：本次 MC 会话是否允许画红点。
  /// - true = 悬停可亮
  /// - false = 本会话点过/退出中 → 一律不亮（直到下次 beginSession）
  /// - Note: ⚠️ 交互变更（用户 2026-09-23 目标5 明确批准）。禁止秒级禁画+补画
  ///   （那是残留根因）。快捷键不看本开关。
  private(set) var redDotsEnabled: Bool = true

  /// 目标5：会话内锁定红点（点击退出等）。立即隐藏，本会话不再亮。
  func lockRedDotsForRestOfSession() {
    redDotsEnabled = false
    hideHighlightNow()
  }

  // MARK: - Public Methods

  /// MC 会话开始：允许红点（目标5 锁的复位点）+ 注册会话期 tap。
  func beginSession() {
    redDotsEnabled = true
    enableBadgeEventTap()
  }

  /// MC 会话结束：立即无点 + 本会话锁死 + 注销 tap（目标1/5）。
  func endSession() {
    redDotsEnabled = false
    pendingHoverWork?.cancel()
    pendingHoverWork = nil
    hideHighlightNow()
    disableBadgeEventTap()
  }

  /// 在命中框上显示**左上角关窗按钮**（唯一红点；无鼠标指示点，2026-09-23 用户裁定）。
  /// - Parameter bounds: CG 坐标命中框（与 hitTest 一致）
  /// - Note: 每次 show 强制 orderFront + 重绘。点击退出路径用 beginDismissSuppression
  ///   + hideHighlightNow，避免零点几秒残留。
  func showHighlight(on bounds: CGRect) {
    pendingHideWork?.cancel()
    pendingHideWork = nil
    currentHoverBounds = bounds

    if overlayWindow == nil {
      let w = HighlightOverlayWindow()
      w.highlightView?.onCloseClick = { [weak self] in self?.handleCloseClick() }
      overlayWindow = w
    }
    guard let overlay = overlayWindow else { return }

    // CG → AppKit，overlay 与命中框等大（红点画在内部左上）
    let frame = CGWindowHelpers.cgRectToFlipped(bounds)
    if overlay.frame != frame {
      overlay.setFrame(frame, display: true)
    }
    // 补8：无条件拉前 + 强制重绘，消灭「窗在、点没画上」
    overlay.orderFrontRegardless()
    overlay.contentView?.needsDisplay = true
  }

  /// 隐藏视觉（目标3：无悬停/锁死均立即消失）。会话期 tap 不注销。
  func hideHighlight() {
    hideHighlightNow()
  }

  /// 立即隐藏（Esc / 点击退出 / 会话结束 / 按住 ⌘ 等意图性关闭）。
  /// - Note: 补8。同步取消 trailing 补采样，防止 hide 后 ≤30ms 又 update 再亮。
  func hideHighlightNow() {
    pendingHideWork?.cancel()
    pendingHideWork = nil
    pendingHoverWork?.cancel()
    pendingHoverWork = nil
    doHideHighlight()
  }

  private func doHideHighlight() {
    currentHoverBounds = nil
    overlayWindow?.orderOut(nil)
  }

  // MARK: - Close

  /// 关窗按钮点击：只关窗、**不**锁死本会话（仍留在 MC，可继续悬停）。
  /// 目标5 锁死仅用于「点击退出 MC」路径。关窗后立即藏点，下一悬停再亮。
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
  /// DOT-1：节流 trailing 补采样——leading-only 会丢「甩到目标窗后停住」的最后一拍
  private var pendingHoverWork: DispatchWorkItem?

  func handleEvent(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent) -> EventTapResult {
    if type == .mouseMoved {
      // P-7：事件直驱悬停更新——移到 A 即显 A、移到 B 即显 B，无 100ms 轮询跟随
      let now = CFAbsoluteTimeGetCurrent()   // 坑#9：计时一律 CFAbsoluteTimeGetCurrent
      let elapsed = now - lastHoverUpdateTime
      if elapsed >= hoverUpdateMinInterval {
        lastHoverUpdateTime = now
        pendingHoverWork?.cancel()
        pendingHoverWork = nil
        hoverTracker?.updateHoverNow()
      } else {
        // DOT-1 trailing：30ms 内的尾帧不再直接丢弃，延迟到窗口末补采样一次
        let delay = hoverUpdateMinInterval - elapsed
        pendingHoverWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
          guard let self else { return }
          self.pendingHoverWork = nil
          self.lastHoverUpdateTime = CFAbsoluteTimeGetCurrent()
          self.hoverTracker?.updateHoverNow()
        }
        pendingHoverWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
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
      // Esc：意图性无点（目标5 口径：退出路径不再亮）
      if event.getIntegerValueField(.keyboardEventKeycode) == 53 {
        DispatchQueue.main.async {
          self.lockRedDotsForRestOfSession()
        }
      }
      return .passthrough
    }

    guard type == .leftMouseDown else { return .passthrough }

    // 红点优先
    if processCloseDotClick(event: event) == .consume { return .consume }

    // 已吸附窗主体点击：锁 + 灭（目标5）
    if let hover = hoverTracker?.queryHoverWindowAtMouse(), hover.isDocked, hover.windowID > 0 {
      lockRedDotsForRestOfSession()
      onDockedWindowClicked?(hover.windowID, hover.pid)
      return .consume
    }

    // 任意左键（点缩略图/空白）：目标5 —— 立即无点，本会话不再亮。
    // 事件仍 passthrough（MC 原生选窗不受影响）。
    lockRedDotsForRestOfSession()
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
