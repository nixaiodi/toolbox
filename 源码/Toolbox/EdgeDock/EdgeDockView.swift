// Copyright 2026 Toolbox. All rights reserved.
//
// EdgeDockView.swift
// EdgeDock overlay window and all visual components
//
// EDGE-HIT-1（2026-10-22 李工报修）：吸附成功后线条的命中区域此前是**整个
// overlay 窗口**（40pt 宽 × 整个屏幕高度），点哪都能取回、极易误触。现在拆两层：
//   · 视觉层 EdgeDockOverlayWindow：40pt 宽 × 屏高，**全程 ignoresMouseEvents**
//     （只画线条/图标/名称，鼠标事件一律穿透给下层应用）；
//   · 命中层 EdgeDockHitStripWindow：贴屏幕边缘的 1pt 宽条，高度只覆盖线条条本体，
//     只有这里接收 hover/点击。几何唯一真源 = EdgeDockStripGeometry（门禁保护）。

import AppKit
import CoreGraphics

// MARK: - Color Palette

enum EdgeDockColors {
  static let lineColors: [(r: CGFloat, g: CGFloat, b: CGFloat)] = [
    (0.000, 0.478, 1.000),  // Apple Blue #007AFF
    (0.353, 0.784, 0.980),  // Apple Cyan #5AC8FA
    (1.000, 0.231, 0.188),  // Apple Red/Coral #FF3B30
    (0.204, 0.780, 0.349),  // Apple Green #34C759
    (1.000, 0.584, 0.000),  // Apple Orange #FF9500
    (0.686, 0.322, 0.871),  // Apple Purple #AF52DE
  ]
  /// 按索引取色（回绕）。
  ///
  /// ⚠ BUG-10（2026-09-20）：此处**必须**用 `abs` 归一，不能写成
  /// `lineColors[index % lineColors.count]`——Swift 的 `%` 对负数取余结果
  /// 跟随被除数符号（`-1 % 6 == -1`），会直接数组越界崩在绘制路径上。
  /// 上游 `EdgeDockPersistedSession` 的解码钳位是第一道防线，这里是最后一道：
  /// 任何调用方（含未来新增的）传负值都不应让应用崩溃。
  static func nsColor(at index: Int) -> NSColor {
    let count = lineColors.count
    guard count > 0 else { return ToolboxGlassTheme.accentBlue }   // 调色板被改空时的兜底，不崩
    let wrapped = ((index % count) + count) % count
    let c = lineColors[wrapped]
    return NSColor(srgbRed: c.r, green: c.g, blue: c.b, alpha: 1.0)
  }
}

// MARK: - Docked Window Entry

struct DockedWindowEntry {
  let pid: pid_t
  let windowID: CGWindowID
  let axElement: AXUIElement
  let bundleID: String
  let appName: String
  let windowTitle: String
  let savedFrame: NSRect
  let preDockFrame: NSRect?
  let edge: String
  let screenID: String
  let colorIndex: Int
  var isLocked: Bool = false
  var id: String { "\(pid)_\(windowID)" }
}

// MARK: - EdgeDockOverlayWindow

class EdgeDockOverlayWindow: NSWindow {

  enum Mode { case hidden, lineStrip }

  var currentMode: Mode = .hidden
  var associatedScreen: NSScreen?
  var associatedEdge: String = "left"

  var onLineHover: ((DockedWindowEntry) -> Void)?
  var onLineUnhover: ((DockedWindowEntry) -> Void)?
  var onLineClicked: ((DockedWindowEntry) -> Void)?

  // Internal
  private var stripView: NSView?
  private var lineViews: [EdgeDockLineView] = []
  private var hoveredLineIndex: Int?

  static let overlayWidth: CGFloat = 40

  var isOverlayVisible: Bool { currentMode != .hidden }

  // EDGE-HIT-1：贴边 1pt 命中条（视觉层全程 ignoresMouseEvents，只有它接收鼠标）
  private var hitStrip: EdgeDockHitStripWindow?

  // MARK: - Init

  init(edge: String) {
    let w = EdgeDockOverlayWindow.overlayWidth
    super.init(contentRect: NSRect(x: 0, y: 0, width: w, height: 100),
               styleMask: .borderless, backing: .buffered, defer: false)

    associatedEdge = edge
    isOpaque = false
    backgroundColor = NSColor.black.withAlphaComponent(0.001) // ensures mouse delivery
    hasShadow = false
    // EDGE-MC-1：必须 > 19，避开 MC 覆盖窗判据（2...19）
    level = NSWindow.Level(rawValue: EdgeDockWindowLevels.overlay)
    isMovableByWindowBackground = false
    collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
    ignoresMouseEvents = true
    acceptsMouseMovedEvents = true

    let cv = NSView(frame: NSRect(x: 0, y: 0, width: w, height: 100))
    cv.wantsLayer = true
    cv.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.001).cgColor
    self.contentView = cv

    orderOut(nil)
  }

  // MARK: - Position

  func positionOnScreen(_ screen: NSScreen, edge: String) {
    let f = screen.frame
    let w = EdgeDockOverlayWindow.overlayWidth
    let x = (edge == "left") ? f.minX : (f.maxX - w)
    setFrame(NSRect(x: x, y: f.minY, width: w, height: f.height), display: false)
    // 先同步 layer 渲染倍率再重绘：跨屏移动后 AppKit 不更新 contentsScale，
    // 在 1x 外接屏上会把 3px 线条画成"2 倍渲染再缩回"的发虚效果
    WindowBackingScale.apply(self, for: screen)
    display()
  }

  // MARK: - Line Strip

  func showLineStrip(entries: [DockedWindowEntry], edge: String, screen: NSScreen) {
    associatedEdge = edge
    associatedScreen = screen
    positionOnScreen(screen, edge: edge)
    // 视觉层全程不接收鼠标：hover/点击只走贴边 1pt 命中条（EDGE-HIT-1）
    ignoresMouseEvents = true
    orderFrontRegardless()

    guard let cv = self.contentView else { return }
    if currentMode == .lineStrip, stripView != nil, !lineViews.isEmpty {
      let existingIDs = Set(lineViews.map(\.entry.id))
      let incomingIDs = Set(entries.map(\.id))
      // 集合未变：保持现状（命中条仍要按新屏幕/新数量重新落位）
      if incomingIDs == existingIDs {
        currentMode = .lineStrip
        installHitStrip(edge: edge, screen: screen, count: entries.count)
        return
      }
      // v2：有增删都重建——移除中间窗口后剩余线条自动收紧补位
      // （旧逻辑只原地删行，frame 保留导致条带中间留空洞，2026-09-17 李工反馈）
    }
    hoveredLineIndex = nil
    for sv in contentView?.subviews ?? [] { sv.removeFromSuperview() }
    stripView = nil
    lineViews.removeAll()

    buildLineStrip(entries: entries, in: cv)
    installHitStrip(edge: edge, screen: screen, count: entries.count)

    currentMode = .lineStrip

    Logger.debug("showLineStrip: built \(entries.count) lines, edge=\(edge)", module: "EdgeDockUI")
  }

  /// 脉冲指定窗口对应的线条（MC 悬停吸附窗口时使用）
  func pulseLine(for windowID: CGWindowID) {
    for lineView in lineViews where lineView.entry.windowID == windowID {
      lineView.pulse()
      return
    }
  }

  /// 更新指定窗口对应线条的锁定状态（原地刷新，不重排版）。
  func setLineLocked(_ locked: Bool, for windowID: CGWindowID) {
    for lv in lineViews where lv.entry.windowID == windowID {
      lv.setLocked(locked)
      return
    }
  }

  func hideOverlay() {
    hoveredLineIndex = nil
    hideHitStrip()
    currentMode = .hidden
    stripView?.removeFromSuperview(); stripView = nil; lineViews.removeAll()
    orderOut(nil)
  }

  private func buildLineStrip(entries: [DockedWindowEntry], in container: NSView) {
    hoveredLineIndex = nil
    stripView?.removeFromSuperview(); stripView = nil
    lineViews.removeAll()

    let totalH = EdgeDockStripGeometry.totalHeight(count: entries.count)
    let stripContainer = NSView()
    stripContainer.wantsLayer = true

    for (i, entry) in entries.enumerated() {
      let lv = EdgeDockLineView(entry: entry, edge: associatedEdge, color: EdgeDockColors.nsColor(at: entry.colorIndex))
      let yPos = EdgeDockStripGeometry.lineOriginY(index: i, count: entries.count)
      lv.frame = NSRect(x: 0, y: yPos, width: EdgeDockOverlayWindow.overlayWidth,
                        height: EdgeDockStripGeometry.lineHeight)
      stripContainer.addSubview(lv)
      lineViews.append(lv)
    }

    let stripY = EdgeDockStripGeometry.stripOriginY(screenHeight: frame.height, count: entries.count)
    stripContainer.frame = NSRect(x: 0, y: stripY, width: EdgeDockOverlayWindow.overlayWidth, height: totalH)
    stripContainer.alphaValue = 0
    container.addSubview(stripContainer)
    self.stripView = stripContainer

    NSAnimationContext.runAnimationGroup { ctx in
      ctx.duration = 0.25
      stripContainer.animator().alphaValue = 1
    }
  }

  // MARK: - Hover Management

  private func updateHoveredLine(index: Int?) {
    guard index != hoveredLineIndex else { return }
    let previous = hoveredLineIndex
    if let old = previous, old < lineViews.count {
      lineViews[old].setHovered(false)
    }
    if let new = index, new < lineViews.count {
      // 先拷贝 entry 并更新 hoveredLineIndex：onLineHover 可能触发死会话清理
      // 进而清空/重建 lineViews 并复位 hoveredLineIndex，回调后绝不再下标访问 lineViews
      let targetView = lineViews[new]
      let entry = targetView.entry
      hoveredLineIndex = index
      targetView.setHovered(true)
      onLineHover?(entry)
      Logger.debug("Hover → \(entry.appName)", module: "EdgeDockUI")
    } else if let old = previous, old < lineViews.count {
      let entry = lineViews[old].entry
      hoveredLineIndex = nil
      onLineUnhover?(entry)
      Logger.debug("Hover → none (unhover)", module: "EdgeDockUI")
    } else {
      hoveredLineIndex = index
    }
  }

  // MARK: - Hit Strip (EDGE-HIT-1)

  /// 贴屏幕边缘 1pt 命中条：只有它能被鼠标命中，视觉层全程穿透。
  /// 高度只覆盖线条条本体（条间间距是死区），纵向由 EdgeDockStripGeometry 映射到具体线条。
  private func installHitStrip(edge: String, screen: NSScreen, count: Int) {
    guard count > 0 else { hideHitStrip(); return }
    let width = EdgeDockStripGeometry.hitWidth
    let totalH = EdgeDockStripGeometry.totalHeight(count: count)
    let x = (edge == "left") ? screen.frame.minX : (screen.frame.maxX - width)
    let y = screen.frame.minY
      + EdgeDockStripGeometry.stripOriginY(screenHeight: screen.frame.height, count: count)
    let strip = hitStrip ?? EdgeDockHitStripWindow()
    hitStrip = strip
    strip.setCallbacks(
      onHover: { [weak self] index in self?.updateHoveredLine(index: index) },
      onClick: { [weak self] index in
        guard let self, index >= 0, index < self.lineViews.count else { return }
        let entry = self.lineViews[index].entry
        Logger.debug("Hit strip click: line[\(index)] app=\(entry.appName)", module: "EdgeDockUI")
        self.onLineClicked?(entry)
      }
    )
    strip.update(frame: NSRect(x: x, y: y, width: width, height: totalH), count: count)
    strip.orderFrontRegardless()
  }

  private func hideHitStrip() {
    hitStrip?.orderOut(nil)
    hitStrip?.resetHover()
  }
}

// MARK: - EdgeDockLineView

class EdgeDockLineView: NSView {
  var entry: DockedWindowEntry
  let edge: String
  let color: NSColor
  private let barLayer = CALayer()
  private var iconView: NSView?
  private var labelView: NSView?
  private var lockIconLayer: CALayer?
  private var isHovered = false

  init(entry: DockedWindowEntry, edge: String, color: NSColor) {
    self.entry = entry; self.edge = edge; self.color = color
    super.init(frame: NSRect(x: 0, y: 0, width: 40, height: EdgeDockStripGeometry.lineHeight))
    wantsLayer = true; setupViews()
  }
  required init?(coder: NSCoder) { return nil }

  private func setupViews() {
    let isLeft = (edge == "left")
    let barW: CGFloat = 8; let barH: CGFloat = 44
    let barX: CGFloat = isLeft ? 0 : (40 - barW)
    let barY = (EdgeDockStripGeometry.lineHeight - barH) / 2

    barLayer.frame = CGRect(x: barX, y: barY, width: barW, height: barH)
    barLayer.cornerRadius = 2
    barLayer.maskedCorners = isLeft
      ? [.layerMaxXMinYCorner, .layerMaxXMaxYCorner]
      : [.layerMinXMinYCorner, .layerMinXMaxYCorner]
    layer?.addSublayer(barLayer)

    if entry.isLocked {
      // Locked: 自适应灰条 + 0.5pt 发丝描边（防止浅色壁纸背景隐身）
      barLayer.backgroundColor = NSColor(srgbRed: 0.48, green: 0.50, blue: 0.56, alpha: 0.44).cgColor
      barLayer.borderWidth = 0.5
      barLayer.borderColor = ToolboxGlassTheme.panelBorder.cgColor
      
      let lockSize: CGFloat = 14
      let lockX = isLeft ? (barW + 3) : (barX - lockSize - 3)
      let lockY = (EdgeDockStripGeometry.lineHeight - lockSize) / 2
      let lockLayer = CALayer()
      lockLayer.frame = CGRect(x: lockX, y: lockY, width: lockSize, height: lockSize)
      
      // Draw lock icon on layer
      let lockImage = drawLockIconForLayer(size: NSSize(width: lockSize, height: lockSize))
      lockLayer.contents = lockImage
      lockLayer.opacity = 0.78
      layer?.addSublayer(lockLayer)
      lockIconLayer = lockLayer
    } else {
      // Normal: colored bar
      barLayer.backgroundColor = color.cgColor
      barLayer.borderWidth = 0
      
      // Icon
      let iconSize: CGFloat = 22
      let iconX: CGFloat = isLeft ? (barW + 2) : (barX - iconSize - 2)
      let icon = NSView(frame: NSRect(x: iconX, y: (EdgeDockStripGeometry.lineHeight - iconSize) / 2, width: iconSize, height: iconSize))
      icon.wantsLayer = true; icon.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.08).cgColor
      icon.layer?.cornerRadius = 5; icon.alphaValue = 0; addSubview(icon); iconView = icon
      if let app = NSRunningApplication(processIdentifier: entry.pid), let url = app.bundleURL {
        let iv = NSImageView(frame: NSRect(x: 2, y: 2, width: 18, height: 18))
        iv.image = NSWorkspace.shared.icon(forFile: url.path)
        iv.imageScaling = .scaleProportionallyUpOrDown; icon.addSubview(iv)
      }

      // Label capsule with 7pt horizontal padding
      let label = NSTextField(labelWithString: entry.appName)
      label.font = .systemFont(ofSize: 12, weight: .medium)
      label.textColor = ToolboxGlassTheme.labelPrimary
      label.isBordered = false; label.isEditable = false; label.drawsBackground = false; label.lineBreakMode = .byClipping
      label.sizeToFit()
      let padH: CGFloat = 7
      let padV: CGFloat = 3
      let pillW = label.frame.width + padH * 2
      let pillH = label.frame.height + padV * 2
      let pillX: CGFloat = isLeft ? 32 : -(pillW + 5)
      let pillY: CGFloat = (EdgeDockStripGeometry.lineHeight - pillH) / 2
      let pill = ToolboxGlassView(
        frame: NSRect(x: pillX, y: pillY, width: pillW, height: pillH),
        cornerRadius: pillH / 2,
        style: .regular,
        interactive: false
      )
      label.frame.origin = NSPoint(x: padH, y: padV)
      pill.contentHost.addSubview(label)
      pill.alphaValue = 0
      addSubview(pill)
      labelView = pill
    }
  }
  
  private func drawLockIconForLayer(size: NSSize) -> NSImage {
    let img = NSImage(size: size)
    img.lockFocus()
    guard let ctx = NSGraphicsContext.current?.cgContext else { img.unlockFocus(); return img }
    
    ctx.translateBy(x: 0, y: size.height)
    ctx.scaleBy(x: size.width / 14.0, y: -size.height / 14.0)
    
    ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 0.85)
    let body = CGPath(roundedRect: CGRect(x: 3, y: 6.5, width: 8, height: 5.5),
                       cornerWidth: 2.75, cornerHeight: 2.75, transform: nil)
    ctx.addPath(body)
    ctx.fillPath()
    
    ctx.setStrokeColor(red: 1, green: 1, blue: 1, alpha: 0.85)
    ctx.setLineWidth(1.6)
    ctx.setLineCap(.round)
    
    let shackle = CGMutablePath()
    shackle.move(to: CGPoint(x: 4.5, y: 6.5))
    shackle.addLine(to: CGPoint(x: 4.5, y: 4.5))
    shackle.addCurve(to: CGPoint(x: 9.5, y: 4.5),
                     control1: CGPoint(x: 4.5, y: 1.5),
                     control2: CGPoint(x: 9.5, y: 1.5))
    shackle.addLine(to: CGPoint(x: 9.5, y: 6.5))
    ctx.addPath(shackle)
    ctx.strokePath()
    
    ctx.setFillColor(red: 0, green: 0, blue: 0, alpha: 0.8)
    ctx.addEllipse(in: CGRect(x: 6.1, y: 8.3, width: 1.8, height: 1.8))
    ctx.fillPath()
    
    img.unlockFocus()
    return img
  }

  func setLocked(_ locked: Bool) {
    guard entry.isLocked != locked else { return }
    entry.isLocked = locked
    rebuildAppearance()
  }

  private func rebuildAppearance() {
    for sv in subviews { sv.removeFromSuperview() }
    if let sublayers = layer?.sublayers { for sl in sublayers { sl.removeFromSuperlayer() } }
    lockIconLayer = nil; iconView = nil; labelView = nil; isHovered = false
    setupViews()
  }

  func setHovered(_ hovered: Bool) {
    // Don't allow hover effects for locked entries
    guard !entry.isLocked else { return }
    
    guard hovered != isHovered else { return }
    isHovered = hovered
    let isLeft = (edge == "left")
    CATransaction.begin(); CATransaction.setAnimationDuration(0.25)
    CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeInEaseOut))
    if hovered {
      barLayer.frame = CGRect(x: isLeft ? 0 : (40 - 10), y: (EdgeDockStripGeometry.lineHeight - 50) / 2, width: 10, height: 50)
      barLayer.shadowColor = color.cgColor; barLayer.shadowRadius = 7; barLayer.shadowOpacity = 0.6
      NSAnimationContext.runAnimationGroup { c in c.duration = 0.2; iconView?.animator().alphaValue = 1; labelView?.animator().alphaValue = 1 }
    } else {
      barLayer.frame = CGRect(x: isLeft ? 0 : (40 - 8), y: (EdgeDockStripGeometry.lineHeight - 44) / 2, width: 8, height: 44)
      barLayer.shadowColor = nil; barLayer.shadowRadius = 0; barLayer.shadowOpacity = 0
      NSAnimationContext.runAnimationGroup { c in c.duration = 0.2; iconView?.animator().alphaValue = 0; labelView?.animator().alphaValue = 0 }
    }
    CATransaction.commit()
  }

  /// 一次脉冲动画：透明度快速闪烁，用于 MC 悬停提示
  func pulse() {
    guard !entry.isLocked else { return }
    let pulse = CABasicAnimation(keyPath: "opacity")
    pulse.fromValue = barLayer.presentation()?.opacity ?? 1.0
    pulse.toValue = 0.25
    pulse.duration = 0.15
    pulse.timingFunction = CAMediaTimingFunction(name: .easeOut)
    pulse.autoreverses = true
    pulse.repeatCount = 1
    barLayer.add(pulse, forKey: "pulse")
  }
}

// MARK: - Peek Color Border

class EdgeDockPeekBorder: NSWindow {
  init(frame: NSRect, color: NSColor) {
    super.init(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
    isOpaque = false; backgroundColor = .clear; hasShadow = false
    level = NSWindow.Level(rawValue: EdgeDockWindowLevels.peekBorder)
    ignoresMouseEvents = true; collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    let v = NSView(frame: NSRect(origin: .zero, size: frame.size))
    v.wantsLayer = true; v.layer?.backgroundColor = color.cgColor; v.layer?.cornerRadius = 1.5
    contentView = v; orderFrontRegardless()
  }
}

// MARK: - Hit Strip Window (EDGE-HIT-1)

/// 贴屏幕边缘的 1pt 命中条。
///
/// 视觉 overlay 全程 ignoresMouseEvents，鼠标事件只由这个小窗口接收：
/// 因此「只有紧贴屏幕边缘」才能 hover/点击线条；40pt 宽的不可见区域不再吞点击
/// （点击穿透给下层应用）。1pt 宽窗口的事件投递已用离线探针实测
/// （mouseEntered / mouseMoved / mouseDown 均正常），见 2026-10-22 决策记录。
final class EdgeDockHitStripWindow: NSWindow {

  private let hitView: EdgeDockHitStripView

  init() {
    hitView = EdgeDockHitStripView(frame: .zero)
    super.init(
      contentRect: NSRect(x: 0, y: 0, width: EdgeDockStripGeometry.hitWidth, height: 1),
      styleMask: .borderless,
      backing: .buffered,
      defer: false
    )
    isOpaque = false
    backgroundColor = .clear
    hasShadow = false
    // 比视觉 overlay 高一级：命中永远由贴边条决定，不依赖显示顺序
    // EDGE-MC-1：必须 > 19，避开 MC 覆盖窗判据（2...19）
    level = NSWindow.Level(rawValue: EdgeDockWindowLevels.hitStrip)
    ignoresMouseEvents = false
    acceptsMouseMovedEvents = true
    collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
    contentView = hitView
    orderOut(nil)
  }

  func setCallbacks(onHover: @escaping (Int?) -> Void, onClick: @escaping (Int) -> Void) {
    hitView.onHover = onHover
    hitView.onClick = onClick
  }

  /// 落位并静默复位 hover（重建条带时不得残留旧索引）。
  func update(frame: NSRect, count: Int) {
    hitView.lineCount = count
    hitView.resetHover()
    setFrame(frame, display: false)
    hitView.frame = NSRect(origin: .zero, size: frame.size)
  }

  func resetHover() {
    hitView.resetHover()
  }
}

/// 1pt 宽命中条的视图：把纵向坐标映射成线条索引（几何见 EdgeDockStripGeometry）。
private final class EdgeDockHitStripView: NSView {

  var lineCount: Int = 0
  var onHover: ((Int?) -> Void)?
  var onClick: ((Int) -> Void)?
  private var hoveredIndex: Int?

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    for area in trackingAreas { removeTrackingArea(area) }
    addTrackingArea(NSTrackingArea(
      rect: .zero,
      options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
      owner: self,
      userInfo: nil
    ))
  }

  override func mouseEntered(with event: NSEvent) {
    updateHover(at: convert(event.locationInWindow, from: nil))
  }

  override func mouseMoved(with event: NSEvent) {
    updateHover(at: convert(event.locationInWindow, from: nil))
  }

  override func mouseExited(with event: NSEvent) {
    setHovered(nil)
  }

  override func mouseDown(with event: NSEvent) {
    if let index = index(at: convert(event.locationInWindow, from: nil)) {
      onClick?(index)
    }
  }

  /// 重建条带时静默复位（不触发 onHover，避免重建瞬间误 peek）。
  func resetHover() {
    hoveredIndex = nil
  }

  private func updateHover(at point: NSPoint) {
    setHovered(index(at: point))
  }

  private func index(at point: NSPoint) -> Int? {
    EdgeDockStripGeometry.lineIndex(atLocalY: point.y, count: lineCount)
  }

  private func setHovered(_ index: Int?) {
    guard index != hoveredIndex else { return }
    hoveredIndex = index
    onHover?(index)
  }
}
