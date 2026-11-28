// Copyright 2026 Toolbox. All rights reserved.
//
// HighlightOverlayManager.swift
// MC 红点 — 事件入口 + 会话锁；**显示全部委托 MissionControlRedDot**
//
// 认出就必须看见；框不盖鼠标则钉鼠标旁；点击退出本会话锁死。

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

  // MARK: - Dependencies

  weak var hoverTracker: WindowHoverTracker?
  weak var actionExecutor: WindowActionExecutor?
  weak var effectCoordinator: MCExitEffectCoordinator?
  var onDockedWindowClicked: ((CGWindowID, pid_t) -> Void)?
  var isPausedProvider: (() -> Bool)?
  var shortcutFlagsProvider: (() -> (cmdW: Bool, cmdQ: Bool))?
  private weak var eventTapManager: EventTapManager?

  // MARK: - Red Dot (display)

  private let redDot = MissionControlRedDot()
  private var pendingHoverWork: DispatchWorkItem?
  private var lastHoverUpdateTime: CFAbsoluteTime = 0
  private let hoverUpdateMinInterval: CFTimeInterval = 0.03
  /// 点按短抑制（非锁死）：0.6s 内不画，避免退出残留
  private var clickSuppressUntil: CFAbsoluteTime = 0

  // MARK: - Session（目标 1/5）

  /// MC 会话开始：解锁红点 + 会话期 tap
  func beginSession() {
    redDot.beginSession()
    enableBadgeEventTap()
  }

  /// MC 会话结束：立即无点、锁死、注销 tap
  func endSession() {
    redDot.endSession()
    pendingHoverWork?.cancel()
    pendingHoverWork = nil
    disableBadgeEventTap()
  }

  /// 目标5：点击退出 → 本会话不再显示
  func lockRedDotsForRestOfSession() {
    redDot.lockRestOfSession()
  }

  // MARK: - Display API（宿主 AppDelegate sink 调用）

  /// 目标3：认出窗就必须看见。bounds=命中框；内部会保证落在鼠标可见处。
  func showHighlight(on bounds: CGRect, hoverWindow: HoverWindow? = nil) {
    pendingHoverWork?.cancel() // 不取消 trailing 的 update，只清 hide
    if isPausedProvider?() == true {
      redDot.hide()
      return
    }
    if CFAbsoluteTimeGetCurrent() < clickSuppressUntil {
      Logger.debug("show suppressed (click window)", module: "Badge")
      redDot.hide()
      return
    }
    let resolved = hoverWindow ?? hoverTracker?.getThreadSafeHoverWindow()
    let flags: (cmdW: Bool, cmdQ: Bool) = shortcutFlagsProvider?() ?? (cmdW: true, cmdQ: true)
    let target = resolved.map {
      MissionControlBadgePolicy.Target(
        pid: $0.pid,
        windowID: $0.windowID,
        appName: $0.ownerName,
        isDocked: $0.isDocked,
        enableCmdW: flags.cmdW,
        enableCmdQ: flags.cmdQ
      )
    }
    Logger.info("show red dot at \(bounds) mouse=\(NSEvent.mouseLocation)", module: "Badge")
    redDot.show(cgFrame: bounds, appKitMouse: NSEvent.mouseLocation, target: target)
  }

  func hideHighlight() {
    hideHighlightNow()
  }

  /// 立即隐藏（无悬停 / 意图性关闭）
  func hideHighlightNow() {
    pendingHoverWork?.cancel()
    pendingHoverWork = nil
    redDot.hide()
  }

  // MARK: - Close

  /// 点关窗钮：只关窗，**不**锁会话（仍可继续亮红点）
  private func handleCloseClick(clickCGPoint: CGPoint) {
    guard let hover = hoverTracker?.getThreadSafeHoverWindow() else {
      Logger.info("CloseClick: hover 为空 → 无法关窗（诊断）", module: "Badge")
      return
    }
    // v7.1→v7.2 R7：跨空间误杀兜底（同 KeyboardInterceptor 的 ⌘W 校验）——悬停
    // 命中冻结指纹（= 上个空间的旧节点，带真实 wid）或 wid 解析为 0 → 不执行
    // 关窗。点到的红点本就是旧节点的画点位置，灭点即可；普通会话统计零误触发。
    if hoverTracker?.isHoverActionSuppressed() == true {
      Logger.info("CloseClick suppressed — hover hit a frozen pre-switch entry or unresolvable wid (space filter/W1), pid=\(hover.pid) name=\(hover.ownerName)", module: "Badge")
      redDot.hide()
      return
    }
    redDot.hide()
    guard let executor = actionExecutor else {
      Logger.info("CloseClick: executor 为空（诊断）", module: "Badge")
      return
    }
    Logger.info("CloseClick: '\(hover.windowName ?? "?")' pid=\(hover.pid) wid=\(hover.windowID)", module: "Badge")
    let performClose = { [weak self] in
      executor.closeWindow(
        pid: hover.pid, windowID: hover.windowID,
        windowName: hover.windowName, bounds: hover.bounds,
        axElement: hover.axElement
      )
      self?.hoverTracker?.refreshAfterWindowAction()
    }
    if let effectCoordinator {
      effectCoordinator.playCloseEffectThenExecute(
        hover: hover,
        isQuit: false,
        clickCGPoint: clickCGPoint,
        execute: performClose
      )
    } else {
      performClose()
    }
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
    if isPausedProvider?() == true {
      return .passthrough
    }
    if type == .mouseMoved {
      redDot.updateCloseHover(appKitMouse: NSEvent.mouseLocation)
      let now = CFAbsoluteTimeGetCurrent()
      let elapsed = now - lastHoverUpdateTime
      if elapsed >= hoverUpdateMinInterval {
        lastHoverUpdateTime = now
        hoverTracker?.updateHoverNow()
      } else {
        // 尾帧补采样（甩到目标窗停住不丢最后一拍）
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
      return .passthrough
    }

    if type == .keyDown {
      if event.getIntegerValueField(.keyboardEventKeycode) == 53 {
        // Esc：只灭点，不锁死（锁由 MC 真正退出时 endSession 收口）
        DispatchQueue.main.async { self.hideHighlightNow() }
      }
      return .passthrough
    }

    guard type == .leftMouseDown else { return .passthrough }

    if redDot.hitCloseDot(cgEventLocation: event.location) {
      let clickLoc = event.location
      DispatchQueue.main.async { [weak self] in self?.handleCloseClick(clickCGPoint: clickLoc) }
      return .consume
    }

    if let hover = hoverTracker?.queryHoverWindowAtMouse(), hover.isDocked, hover.windowID > 0 {
      lockRedDotsForRestOfSession()
      onDockedWindowClicked?(hover.windowID, hover.pid)
      return .consume
    }

    // 目标5：仅「点窗**退出 MC**」才由 endSession 锁。
    // 点按/Esc 只灭点短抑制，禁止锁死本场（否则红点+⌘W/⌘Q 一起失效）。
    clickSuppressUntil = CFAbsoluteTimeGetCurrent() + 0.6
    redDot.hide()
    return .passthrough
  }
}
