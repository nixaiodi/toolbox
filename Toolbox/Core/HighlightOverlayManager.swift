// Copyright 2026 Toolbox. All rights reserved.
//
// HighlightOverlayManager.swift
// 工具箱 高亮覆盖层生命周期与动画管理
//
// 管理高亮 overlay 的创建、更新、显示和隐藏。
// showHighlight 使用 0.15s easeOut 动画过渡。
// hideHighlight 使用 0.1s 淡出动画。
// bounds 使用 CGWindow 坐标系，需通过 cgRectToFlipped() 转换为 AppKit 坐标系
// 后设置 HighlightOverlayWindow 的 frame。
//
// 交通灯点击：使用 CGEvent Tap（active 模式）拦截鼠标点击事件，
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

  var needsDefaultTap: Bool { true }  // 需要消费徽章点击事件

  func tapDisabled() {
    Logger.warning("HighlightOverlayManager: tap disabled by system", module: "Badge")
  }

  // MARK: - Properties

  /// 高亮 overlay 窗口
  private var overlayWindow: HighlightOverlayWindow?
  /// 当前高亮的 bounds（CGWindow 坐标系）
  private var currentHoverBounds: CGRect?

  /// 徽章超出窗口边缘的额外空间（与 HighlightView 保持一致）
  private let badgeOverflow: CGFloat = 12

  /// 当前悬停窗口信息（用于交通灯点击操作）
  private var currentHoverWindow: HoverWindow?

  /// 外部引用
  weak var hoverTracker: WindowHoverTracker?
  weak var actionExecutor: WindowActionExecutor?
  var onDockedWindowClicked: ((CGWindowID, pid_t) -> Void)?
  private weak var eventTapManager: EventTapManager?

  // MARK: - Public Methods

  /// 在指定 bounds 上显示高亮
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

    // 扩大 overlay 窗口：左侧和顶部各扩展 badgeOverflow，给徽章留出绘制空间
    // AppKit 中 NSRect 的 origin.y 是底边，高度增加 = 顶部向上扩展
    let expandedFrame = NSRect(
      x: appKitFrame.minX - badgeOverflow,
      y: appKitFrame.minY,
      width: appKitFrame.width + badgeOverflow,
      height: appKitFrame.height + badgeOverflow
    )

    // 确保 overlay 可见
    if !overlay.isVisible {
      // 首次显示：先设 alpha=0，然后动画过渡到 1.0
      overlay.alphaValue = 0
      overlay.setFrame(expandedFrame, display: true)
      // MC 环境下需要确保窗口在最前面
      // 使用 orderFrontRegardless 不抢焦点（makeKeyAndOrderFront 会抢焦点干扰 MC）
      overlay.orderFrontRegardless()

      // 注册交通灯点击回调
      overlay.highlightView?.onDotClick = { [weak self] dotIndex in
        self?.handleDotClick(dotIndex)
      }

      NSAnimationContext.runAnimationGroup { context in
        context.duration = 0.15
        context.timingFunction = CAMediaTimingFunction(name: .easeOut)
        overlay.animator().alphaValue = 1.0
      }
    } else {
      // 使用动画更新位置
      NSAnimationContext.runAnimationGroup { context in
        context.duration = 0.15
        context.timingFunction = CAMediaTimingFunction(name: .easeOut)
        overlay.animator().setFrame(expandedFrame, display: true)
      }
    }

    // 每次显示时重新确保窗口层级（MC 可能在动画期间改变覆盖层级）
    overlay.orderFront(nil)

    // 启用 CGEvent Tap 拦截徽章点击
    enableBadgeEventTap()
  }

  /// 隐藏高亮
  func hideHighlight() {
    currentHoverBounds = nil

    // 禁用 CGEvent Tap
    disableBadgeEventTap()

    guard let overlay = overlayWindow, overlay.isVisible else { return }

    // 使用淡出动画
    NSAnimationContext.runAnimationGroup({ context in
      context.duration = 0.1
      overlay.animator().alphaValue = 0
    }, completionHandler: { [weak self] in
      guard let self = self, let overlay = self.overlayWindow else { return }
      overlay.orderOut(nil)
      overlay.alphaValue = 1.0
    })
  }

  // MARK: - Badge Click Handler

  /// 处理交通灯圆点点击
  /// - Parameter dotIndex: 0=红色(关闭), 1=黄色(最小化), 2=绿色(最大化)
  func handleDotClick(_ dotIndex: Int) {
    // 获取当前悬停的窗口信息
    guard let hover = hoverTracker?.getThreadSafeHoverWindow() else {
      Logger.warning("Badge click: no hover window available", module: "Badge")
      return
    }

    // 先隐藏 overlay，避免操作后显示过期信息
    hideHighlight()

    guard let executor = actionExecutor else {
      Logger.warning("Badge click: no action executor", module: "Badge")
      return
    }

    // 短暂延迟确保 MC 动画稳定后再执行操作
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
      switch dotIndex {
      case 0:
        Logger.info("Badge: close window '\(hover.windowName ?? "?")'", module: "Badge")
        executor.closeWindow(
          pid: hover.pid, windowID: hover.windowID,
          windowName: hover.windowName, bounds: hover.bounds,
          axElement: hover.axElement
        )
      case 1:
        Logger.info("Badge: minimize window '\(hover.windowName ?? "?")'", module: "Badge")
        executor.minimizeWindow(
          pid: hover.pid, windowID: hover.windowID,
          windowName: hover.windowName, bounds: hover.bounds,
          axElement: hover.axElement
        )
      case 2:
        // 最大化/填充窗口：必须先退出 Mission Control，否则 zoom 不生效
        Logger.info("Badge: maximize window '\(hover.windowName ?? "?")' — exiting MC first", module: "Badge")
        self.dismissMissionControl()
        // 等待 MC 完全关闭后再执行 zoom
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
          executor.maximizeWindow(
            pid: hover.pid, windowID: hover.windowID,
            windowName: hover.windowName, bounds: hover.bounds,
            axElement: hover.axElement
          )
        }
      default:
        break
      }
    }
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

  /// 启用徽章事件监听
  private func enableBadgeEventTap() {
    eventTapManager?.register(self)
    Logger.debug("Badge event handler enabled via EventTapManager", module: "Badge")
  }

  /// 禁用徽章事件监听（仅在已注册时注销，避免无效 rebuild）
  private func disableBadgeEventTap() {
    guard eventTapManager?.isRegistered(self) == true else { return }
    eventTapManager?.unregister(self)
  }

  // MARK: - EventHandler

  func handleEvent(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent) -> EventTapResult {
    // 鼠标移动：Cmd 键被按住说明应用切换器正在显示，隐藏徽章
    if type == .mouseMoved {
      if event.flags.contains(.maskCommand) {
        DispatchQueue.main.async { self.hideHighlight() }
      }
      return .passthrough
    }

    // 键盘事件：Cmd+Tab 立即隐藏徽章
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

    // 交通灯按钮优先，避免已吸附窗口吞掉关闭/最小化/最大化操作。
    let badgeResult = processBadgeClick(event: event)
    if badgeResult == .consume { return .consume }

    // 未命中交通灯时，检查是否点击了已吸附的窗口缩略图主体。
    if let hover = hoverTracker?.queryHoverWindowAtMouse(), hover.isDocked, hover.windowID > 0 {
      Logger.info("Docked window clicked in MC: \(hover.ownerName) WID=\(hover.windowID)", module: "Badge")
      hideHighlight()
      onDockedWindowClicked?(hover.windowID, hover.pid)
      return .consume
    }

    return .passthrough
  }

  /// 处理 CGEvent 鼠标点击，判断是否命中交通灯圆点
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

    let capsule = hv.capsuleRect
    let expanded = capsule.insetBy(dx: -4, dy: -4)

    guard expanded.contains(localPoint) else {
      return .passthrough
    }

    // 命中胶囊区域，检测具体哪个圆点
    let dotDiameter: CGFloat = 14
    let dotGap: CGFloat = 6
    let padH: CGFloat = 7
    let padV: CGFloat = 5

    for i in 0..<3 {
      let dotX = capsule.minX + padH + CGFloat(i) * (dotDiameter + dotGap) + dotDiameter / 2
      let dotY = capsule.minY + padV + dotDiameter / 2
      let dx = localPoint.x - dotX
      let dy = localPoint.y - dotY
      if dx * dx + dy * dy <= (dotDiameter / 2 + 5) * (dotDiameter / 2 + 5) {
        Logger.info("Badge dot \(i) clicked via CGEvent tap", module: "Badge")
        DispatchQueue.main.async { [weak self] in
          self?.handleDotClick(i)
        }
        return .consume
      }
    }

    return .passthrough
  }
}
