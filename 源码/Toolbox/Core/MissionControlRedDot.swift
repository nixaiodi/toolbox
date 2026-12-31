// Copyright 2026 Toolbox. All rights reserved.
//
// MissionControlRedDot.swift
// 调度中心悬停胶囊（方案 D：停顿渐显）— 显示层唯一入口
//
// 交互与渲染约束：
// - 快速扫过（0 ~ 0.35s）仅显示 26×26 紧凑磨砂「×」圆钮；
// - 同一窗口停顿 ≥ 0.35s 经单次 DispatchWorkItem（零常驻 Timer）平滑展开应用名 + 快捷键/吸附提示；
// - level 用 `.screenSaver`（macOS 26/27 实证不被 MC 压住）；
// - `hasShadow=false`（1x 外接屏无灰边）、自绘圆角磨砂底（避开 NSVisualEffectView 液态玻璃圆角方框残影）；
// - 跨屏同步 `WindowBackingScale.apply`，`setFrame` 禁用隐式动画。

import AppKit

final class MissionControlRedDot {

  // MARK: - State

  private(set) var locked = false
  private(set) var sessionActive = false

  private var window: NSWindow?
  private var view: BadgeView?

  private var currentTargetKey: String?
  private var currentTarget: MissionControlBadgePolicy.Target?
  private var lastCGFrame: CGRect = .zero
  private var isExpanded = false
  private var dwellWorkItem: DispatchWorkItem?

  private var cachedHintText: NSAttributedString?
  private var cachedExpandedWidth: CGFloat = MissionControlBadgePolicy.compactSize.width

  // MARK: - Session（目标 1/5）

  func beginSession() {
    sessionActive = true
    locked = false
    resetDwellState()
    ensureWindow()
    Logger.info("RedDot session begin", module: "Badge")
  }

  func endSession() {
    sessionActive = false
    locked = true
    hide()
    Logger.info("RedDot session end", module: "Badge")
  }

  /// 目标5：点击窗退出等——立即无点，本会话不再显示
  func lockRestOfSession() {
    locked = true
    hide()
    Logger.info("RedDot locked for rest of session", module: "Badge")
  }

  // MARK: - Display（目标 3：认出就必须看见）

  func show(cgFrame: CGRect, appKitMouse: CGPoint, target: MissionControlBadgePolicy.Target? = nil) {
    guard sessionActive, !locked else {
      hide()
      return
    }
    ensureWindow()
    guard let window, let view else { return }

    let resolvedTarget = target ?? MissionControlBadgePolicy.Target(
      pid: 0,
      windowID: 0,
      appName: "窗口",
      isDocked: false,
      enableCmdW: true,
      enableCmdQ: true
    )

    lastCGFrame = cgFrame

    if resolvedTarget.identityKey != currentTargetKey {
      resetDwellState()
      currentTargetKey = resolvedTarget.identityKey
      currentTarget = resolvedTarget
      prepareHintCache(for: resolvedTarget)
      view.setHintText(cachedHintText, expanded: false, animated: false)
      scheduleDwellExpansion(for: resolvedTarget.identityKey)
    } else if resolvedTarget != currentTarget {
      currentTarget = resolvedTarget
      prepareHintCache(for: resolvedTarget)
      view.setHintText(cachedHintText, expanded: isExpanded, animated: false)
    }

    applyLayout(cgFrame: cgFrame, appKitMouse: appKitMouse, window: window, view: view)
    window.orderFrontRegardless()
  }

  /// 仅刷新左侧「×」按钮的鼠标悬停高亮（零额外遍历开销）
  func updateCloseHover(appKitMouse: CGPoint) {
    guard sessionActive, !locked, let window, window.isVisible, let view else { return }
    let local = CGPoint(
      x: appKitMouse.x - window.frame.origin.x,
      y: appKitMouse.y - window.frame.origin.y
    )
    let hovered = MissionControlBadgePolicy.isCloseButtonHit(
      localPoint: local,
      badgeSize: window.frame.size
    )
    if view.isCloseHovered != hovered {
      view.isCloseHovered = hovered
      view.needsDisplay = true
    }
  }

  func hide() {
    resetDwellState()
    lastCGFrame = .zero
    view?.isCloseHovered = false
    view?.setHintText(nil, expanded: false, animated: false)
    window?.orderOut(nil)
  }

  func hitCloseDot(cgEventLocation: CGPoint) -> Bool {
    guard let window, window.isVisible else { return false }
    let appKitPoint = CGWindowHelpers.cgToFlipped(cgEventLocation)
    let local = CGPoint(
      x: appKitPoint.x - window.frame.origin.x,
      y: appKitPoint.y - window.frame.origin.y
    )
    return MissionControlBadgePolicy.isCloseButtonHit(
      localPoint: local,
      badgeSize: window.frame.size
    )
  }

  // MARK: - Dwell & Layout

  private func resetDwellState() {
    dwellWorkItem?.cancel()
    dwellWorkItem = nil
    currentTargetKey = nil
    currentTarget = nil
    isExpanded = false
    cachedHintText = nil
    cachedExpandedWidth = MissionControlBadgePolicy.compactSize.width
  }

  private func scheduleDwellExpansion(for key: String) {
    let work = DispatchWorkItem { [weak self] in
      guard let self,
            self.sessionActive,
            !self.locked,
            self.currentTargetKey == key,
            let window = self.window,
            let view = self.view else { return }
      self.dwellWorkItem = nil
      self.isExpanded = true
      view.setHintText(self.cachedHintText, expanded: true, animated: true)
      self.applyLayout(
        cgFrame: self.lastCGFrame,
        appKitMouse: NSEvent.mouseLocation,
        window: window,
        view: view
      )
      window.orderFrontRegardless()
    }
    dwellWorkItem = work
    DispatchQueue.main.asyncAfter(
      deadline: .now() + MissionControlBadgePolicy.dwellExpandDelay,
      execute: work
    )
  }

  private func applyLayout(
    cgFrame: CGRect,
    appKitMouse: CGPoint,
    window: NSWindow,
    view: BadgeView
  ) {
    let size = isExpanded
      ? CGSize(width: cachedExpandedWidth, height: MissionControlBadgePolicy.compactSize.height)
      : MissionControlBadgePolicy.compactSize
    let cgMouse = CGWindowHelpers.flippedPointToCG(appKitMouse)
    let appKitFrame = CGWindowHelpers.cgRectToFlipped(cgFrame)
    let origin = MissionControlBadgePolicy.placementOrigin(
      cgFrame: cgFrame,
      cgMouse: cgMouse,
      appKitFrame: appKitFrame,
      appKitMouse: appKitMouse,
      badgeSize: size
    )
    let place = MissionControlBadgePolicy.clampToVisibleFrames(
      CGRect(origin: origin, size: size),
      visibleFrames: NSScreen.screens.map { $0.visibleFrame },
      fallback: NSScreen.main?.visibleFrame
    )

    if window.frame != place {
      window.setFrame(place, display: true)
    }
    let targetScreen = NSScreen.screens.first { $0.frame.intersects(place) } ?? NSScreen.main
    WindowBackingScale.apply(window, for: targetScreen)

    let localMouse = CGPoint(
      x: appKitMouse.x - place.origin.x,
      y: appKitMouse.y - place.origin.y
    )
    view.isCloseHovered = MissionControlBadgePolicy.isCloseButtonHit(
      localPoint: localMouse,
      badgeSize: place.size
    )
    view.needsDisplay = true
  }

  private func prepareHintCache(for target: MissionControlBadgePolicy.Target) {
    let seg = MissionControlBadgePolicy.hintSegments(for: target)
    let attr = NSMutableAttributedString()

    let primaryColor = target.isDocked
      ? ToolboxGlassTheme.accentBlue
      : NSColor.white.withAlphaComponent(0.95)
    attr.append(NSAttributedString(
      string: seg.primary,
      attributes: [
        .font: NSFont.systemFont(ofSize: 12, weight: .medium),
        .foregroundColor: primaryColor,
      ]
    ))

    if let secondary = seg.secondary, !secondary.isEmpty {
      attr.append(NSAttributedString(
        string: " · ",
        attributes: [
          .font: NSFont.systemFont(ofSize: 11.5, weight: .regular),
          .foregroundColor: NSColor.white.withAlphaComponent(0.38),
        ]
      ))
      attr.append(NSAttributedString(
        string: secondary,
        attributes: [
          .font: NSFont.systemFont(ofSize: 11.5, weight: .regular),
          .foregroundColor: NSColor.white.withAlphaComponent(0.82),
        ]
      ))
    }

    cachedHintText = attr
    let maxTextWidth = MissionControlBadgePolicy.maxExpandedWidth - 38
    let measured = min(ceil(attr.size().width), maxTextWidth)
    cachedExpandedWidth = MissionControlBadgePolicy.expandedWidth(textWidth: measured)
  }

  // MARK: - Window

  private func ensureWindow() {
    guard window == nil else { return }
    let box = MissionControlBadgePolicy.compactSize
    let w = BorderlessBoxWindow(
      contentRect: NSRect(origin: .zero, size: box),
      styleMask: .borderless, backing: .buffered, defer: false
    )
    w.isOpaque = false
    w.backgroundColor = .clear
    w.hasShadow = false
    // 多代理：35 会被 MC 压住；截图面板用 screenSaver 已验证可盖住
    w.level = .screenSaver
    w.ignoresMouseEvents = true
    w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
    w.sharingType = .readOnly
    w.animationBehavior = .none
    w.isReleasedWhenClosed = false
    w.isMovableByWindowBackground = false

    let v = BadgeView(frame: NSRect(origin: .zero, size: box))
    v.autoresizingMask = [.width, .height]
    w.contentView = v
    self.window = w
    self.view = v
    Logger.info("RedDot badge window created level=screenSaver", module: "Badge")
  }
}

/// setFrame 禁隐式动画
private final class BorderlessBoxWindow: NSWindow {
  override func setFrame(_ frameRect: NSRect, display flag: Bool) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    super.setFrame(frameRect, display: flag)
    CATransaction.commit()
  }
}

private final class BadgeView: NSView {
  var isCloseHovered = false

  private let hintLabel: NSTextField = {
    let label = NSTextField(labelWithString: "")
    label.isBezeled = false
    label.drawsBackground = false
    label.isEditable = false
    label.isSelectable = false
    label.lineBreakMode = .byTruncatingTail
    label.maximumNumberOfLines = 1
    label.alphaValue = 0
    label.isHidden = true
    return label
  }()

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
    layer?.actions = [
      "bounds": NSNull(), "position": NSNull(),
      "backgroundColor": NSNull(), "opacity": NSNull(),
    ]
    addSubview(hintLabel)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  func setHintText(_ attributed: NSAttributedString?, expanded: Bool, animated: Bool) {
    if let attributed {
      hintLabel.attributedStringValue = attributed
    } else {
      hintLabel.stringValue = ""
    }
    if expanded, attributed != nil {
      hintLabel.isHidden = false
      if animated {
        hintLabel.alphaValue = 0
        NSAnimationContext.runAnimationGroup { ctx in
          ctx.duration = 0.16
          ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
          hintLabel.animator().alphaValue = 1
        }
      } else {
        hintLabel.alphaValue = 1
      }
    } else {
      hintLabel.alphaValue = 0
      hintLabel.isHidden = true
    }
  }

  override func layout() {
    super.layout()
    let textX: CGFloat = 28
    let textW = max(0, bounds.width - textX - 10)
    let textH: CGFloat = 16
    hintLabel.frame = CGRect(
      x: textX,
      y: floor((bounds.height - textH) / 2),
      width: textW,
      height: textH
    )
  }

  override func draw(_ dirtyRect: NSRect) {
    super.draw(dirtyRect)
    guard let ctx = NSGraphicsContext.current?.cgContext else { return }

    // 胶囊底板：深色半透明磨砂感 + 细腻高光描边（纯自绘圆角，规避 macOS 26/27 液态玻璃圆角残影）
    let outerRect = bounds.insetBy(dx: 0.5, dy: 0.5)
    let radius = min(MissionControlBadgePolicy.cornerRadius, outerRect.height / 2)
    let pillPath = CGPath(roundedRect: outerRect, cornerWidth: radius, cornerHeight: radius, transform: nil)

    ctx.saveGState()
    ctx.addPath(pillPath)
    ctx.clip()
    let colors = [
      CGColor(red: 0.14, green: 0.15, blue: 0.18, alpha: 0.88),
      CGColor(red: 0.08, green: 0.09, blue: 0.11, alpha: 0.90),
    ] as CFArray
    if let gradient = CGGradient(
      colorsSpace: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
      colors: colors,
      locations: [0, 1]
    ) {
      ctx.drawLinearGradient(
        gradient,
        start: CGPoint(x: outerRect.midX, y: outerRect.maxY),
        end: CGPoint(x: outerRect.midX, y: outerRect.minY),
        options: []
      )
    } else {
      ctx.setFillColor(CGColor(red: 0.10, green: 0.11, blue: 0.14, alpha: 0.88))
      ctx.fill(outerRect)
    }
    ctx.restoreGState()

    ctx.addPath(pillPath)
    ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.22))
    ctx.setLineWidth(1.0)
    ctx.strokePath()

    // 左侧圆形「×」关闭钮（未指上时低饱和玻璃圈，指针进入热区立即高亮珊瑚红）
    let closeRect = MissionControlBadgePolicy.closeButtonRect(in: bounds.size)
    ctx.addEllipse(in: closeRect)
    if isCloseHovered {
      ctx.setFillColor(CGColor(red: 1.0, green: 0.27, blue: 0.23, alpha: 0.96))
    } else {
      ctx.setFillColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.14))
    }
    ctx.fillPath()

    // 矢量「×」符号（1x/2x 均锐利对齐）
    let cx = closeRect.midX
    let cy = closeRect.midY
    let arm: CGFloat = 3.4
    ctx.saveGState()
    ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: isCloseHovered ? 1.0 : 0.90))
    ctx.setLineWidth(1.5)
    ctx.setLineCap(.round)
    ctx.move(to: CGPoint(x: cx - arm, y: cy - arm))
    ctx.addLine(to: CGPoint(x: cx + arm, y: cy + arm))
    ctx.move(to: CGPoint(x: cx + arm, y: cy - arm))
    ctx.addLine(to: CGPoint(x: cx - arm, y: cy + arm))
    ctx.strokePath()
    ctx.restoreGState()
  }
}
