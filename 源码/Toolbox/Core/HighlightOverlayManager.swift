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
  private let hideLinger: TimeInterval = 0.45

  weak var hoverTracker: WindowHoverTracker?
  weak var actionExecutor: WindowActionExecutor?
  var onDockedWindowClicked: ((CGWindowID, pid_t) -> Void)?
  private weak var eventTapManager: EventTapManager?

  /// 角色 C：点击后短抑制（**只**防「退出动画期把点又点亮」，2026-09-23 职责拆分）。
  ///
  /// 历史：2026-09-20 为「点完红点不要赖着」写了 1.5s 禁画；副作用是点空白后
  /// 正常悬停也不亮，与快捷键不对称（⌘W 不看本开关）。
  /// 现语义：
  /// - **纯悬停永不进入本抑制**
  /// - 仅 `leftMouseDown`（点缩略图/空白 = 可能退出 MC）后短暂抑制
  /// - `endSession`（MC 确认关闭）= 权威收口，点不再出现
  /// - 探测/超时发现 MC **仍在** → 立刻解除并补画（点击并未退出）
  /// - 角色 A 指示点、角色 B 关窗按钮在抑制期内一同隐藏，避免残留
  private var dismissSuppressUntil: CFAbsoluteTime = 0
  private let dismissSuppressTTL: TimeInterval = 0.8

  /// 是否处于「点击退出预测期」——只拦画点，不拦识别/快捷键
  var isDismissSuppressed: Bool {
    CFAbsoluteTimeGetCurrent() < dismissSuppressUntil
  }

  /// 点击后开启短抑制 + 熄灭（仅点击路径；关窗按钮点击不设）。
  /// - Note: TTL 0.8s 覆盖退出动画；到期或探测仍在 MC 会 restore。
  func beginDismissSuppression() {
    dismissSuppressUntil = CFAbsoluteTimeGetCurrent() + dismissSuppressTTL
    let ttl = dismissSuppressTTL
    DispatchQueue.main.asyncAfter(deadline: .now() + ttl + 0.05) { [weak self] in
      guard let self else { return }
      guard !self.isDismissSuppressed else { return }
      if let hover = self.hoverTracker?.getThreadSafeHoverWindow() {
        self.showHighlight(on: hover.bounds)
      }
    }
  }

  /// 解除抑制。restoreHighlight=true 时按当前悬停补画（角色 A+B 一并恢复）。
  func clearDismissSuppression(restoreHighlight: Bool = false) {
    dismissSuppressUntil = 0
    if restoreHighlight, let hover = hoverTracker?.getThreadSafeHoverWindow() {
      showHighlight(on: hover.bounds)
    }
  }

  // MARK: - Public Methods

  /// P-7：MC 会话开始——tap 注册覆盖整个会话期。
  /// - Note: 补8。clear 抑制后按当前悬停补画（原先不 restore，同窗会一直无点）。
  func beginSession() {
    clearDismissSuppression(restoreHighlight: true)
    enableBadgeEventTap()
  }

  /// P-7：MC 会话结束——隐藏高亮并注销 tap（会话期注册的对称收口）。
  /// 失活确认 = 预测性抑制的权威解除信号（点击路径的 TTL 只是兜底）。
  func endSession() {
    clearDismissSuppression()
    pendingHoverWork?.cancel()
    pendingHoverWork = nil
    hideHighlightNow()
    disableBadgeEventTap()
  }

  /// 在命中框上显示：左上**关窗按钮**（角色 B）+ 鼠标旁**悬停指示**（角色 A）。
  /// - Parameter bounds: CG 坐标命中框（与 hitTest 一致）
  /// - Note: 指示跟鼠标画在 HighlightView.draw；按钮钉角。每次 show 强制重绘。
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
      // Esc（53）= 退出 MC。补8：同步短抑制，防异步 sink 晚到把点又点亮。
      if event.getIntegerValueField(.keyboardEventKeycode) == 53 {
        DispatchQueue.main.async {
          self.beginDismissSuppression()
          self.hideHighlightNow()
        }
      }
      return .passthrough
    }

    guard type == .leftMouseDown else { return .passthrough }

    // 红点优先
    if processCloseDotClick(event: event) == .consume { return .consume }

    // 已吸附窗口主体点击（点吸附窗 MC 同样退出 → 同样需要预测性抑制）
    if let hover = hoverTracker?.queryHoverWindowAtMouse(), hover.isDocked, hover.windowID > 0 {
      beginDismissSuppression()
      hideHighlightNow()
      onDockedWindowClicked?(hover.windowID, hover.pid)
      return .consume
    }

    // P-8b：MC 里点击缩略图（非吸附窗）= 选中窗口退出 MC——预测性熄灭红点。
    // 事件继续 passthrough（原生选中不受影响）。
    // ⚠ 2026-09-20 用户需求：点击窗口后红点必须立刻消失且**不再被重新点亮**。
    // 此前熄灭后，退出动画 + 失活确认期间的兜底轮询/ mouseMoved 会命中动画中的
    // 缩略图，经 sink 的 showHighlight 把红点重新点亮——现在由抑制窗口挡住
    //（AppDelegate sink 判 isDismissSuppressed；解除见 dismissSuppressUntil 注释）。
    // 若点击并未真正退出 MC（点空白区等边缘情况），TTL 过期或 1.0s 探测自愈。
    beginDismissSuppression()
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
