// Copyright 2026 Toolbox. All rights reserved.
//
// HighlightView.swift
// 工具箱 悬停高亮框 + 红色关闭按钮
//
// macOS 27 起 MC 缩略图由 WindowManager 渲染，关闭后剩余窗口会重排。
// 本视图绘制：
// - 圆角高亮边框（跟随缩略图，2px）
// - 左上角单个红色圆形关闭按钮（✕）
// 不再绘制黄/绿最小化/最大化按钮；悬停切换时无动画，直接跳变。

import AppKit

/// 悬停高亮框 + 红色关闭按钮
class HighlightView: NSView {

  // MARK: - Configuration

  /// 关闭按钮直径
  private let btnDiameter: CGFloat = 16

  /// 按钮距左上角的内边距
  private let btnInset: CGFloat = 6

  /// 高亮边框线宽
  private let borderLineWidth: CGFloat = 2.5

  // MARK: - Hit Testing

  /// 关闭按钮区域（视图本地坐标），供 hitTest / CGEvent 命中检测使用
  private(set) var closeButtonRect: CGRect = .zero

  /// 点击回调（仅关闭）
  var onCloseClick: (() -> Void)?

  // MARK: - Init

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
    layer?.masksToBounds = false
  }

  required init?(coder: NSCoder) {
    super.init(coder: coder)
    wantsLayer = true
    layer?.masksToBounds = false
  }

  override func viewDidMoveToSuperview() {
    super.viewDidMoveToSuperview()
    superview?.wantsLayer = true
    superview?.layer?.masksToBounds = false
  }

  // MARK: - Hit Testing

  /// 仅在关闭按钮区域内捕获鼠标事件，其余区域穿透到 MC
  override func hitTest(_ point: NSPoint) -> NSView? {
    let expanded = closeButtonRect.insetBy(dx: -4, dy: -4)
    if expanded.contains(point) {
      return self
    }
    return nil
  }

  // MARK: - Drawing

  override func draw(_ dirtyRect: NSRect) {
    super.draw(dirtyRect)

    guard let context = NSGraphicsContext.current?.cgContext else { return }

    // --- 1. 高亮边框（圆角矩形，贴合缩略图） ---
    // 边框画在 bounds 内侧，radius 与 MC 缩略图圆角接近
    let borderInset = borderLineWidth / 2
    let borderRect = bounds.insetBy(dx: borderInset, dy: borderInset)
    let cornerRadius: CGFloat = 10

    let borderPath = CGPath(
      roundedRect: borderRect,
      cornerWidth: cornerRadius,
      cornerHeight: cornerRadius,
      transform: nil
    )
    context.addPath(borderPath)
    context.setStrokeColor(NSColor.systemBlue.withAlphaComponent(0.95).cgColor)
    context.setLineWidth(borderLineWidth)
    context.strokePath()

    // 外侧微光（半透明加粗，增强在暗色 MC 背景上的可见度）
    context.addPath(borderPath)
    context.setStrokeColor(NSColor.systemBlue.withAlphaComponent(0.25).cgColor)
    context.setLineWidth(borderLineWidth + 3)
    context.strokePath()

    // --- 2. 红色关闭按钮（左上角） ---
    let btnR = btnDiameter / 2
    let btnCenter = CGPoint(
      x: bounds.minX + btnInset + btnR,
      y: bounds.maxY - btnInset - btnR
    )
    let btnRect = CGRect(
      x: btnCenter.x - btnR,
      y: btnCenter.y - btnR,
      width: btnDiameter,
      height: btnDiameter
    )
    closeButtonRect = btnRect

    // 按钮背景（深色半透明，确保在亮/暗缩略图上都可见）
    context.addEllipse(in: btnRect)
    context.setFillColor(red: 0.08, green: 0.08, blue: 0.1, alpha: 0.78)
    context.fillPath()

    // 红色圆点
    let dotRect = btnRect.insetBy(dx: 2, dy: 2)
    context.addEllipse(in: dotRect)
    context.setFillColor(red: 1.0, green: 0.36, blue: 0.33, alpha: 1.0)
    context.fillPath()

    // 红色圆点渐变（左上亮 → 右下暗）
    context.saveGState()
    context.addEllipse(in: dotRect)
    context.clip()
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let colors = [
      CGColor(red: 1.0, green: 0.42, blue: 0.38, alpha: 1),
      CGColor(red: 0.82, green: 0.22, blue: 0.20, alpha: 1),
    ] as CFArray
    if let gradient = CGGradient(colorsSpace: colorSpace, colors: colors, locations: [0, 1]) {
      context.drawLinearGradient(
        gradient,
        start: CGPoint(x: btnCenter.x - btnR, y: btnCenter.y + btnR),
        end: CGPoint(x: btnCenter.x + btnR, y: btnCenter.y - btnR),
        options: []
      )
    }
    context.restoreGState()

    // 白色 ✕ 标记
    let xSize = btnDiameter * 0.28
    context.setStrokeColor(NSColor.white.withAlphaComponent(0.95).cgColor)
    context.setLineWidth(1.8)
    context.setLineCap(.round)
    context.move(to: CGPoint(x: btnCenter.x - xSize, y: btnCenter.y + xSize))
    context.addLine(to: CGPoint(x: btnCenter.x + xSize, y: btnCenter.y - xSize))
    context.move(to: CGPoint(x: btnCenter.x + xSize, y: btnCenter.y + xSize))
    context.addLine(to: CGPoint(x: btnCenter.x - xSize, y: btnCenter.y - xSize))
    context.strokePath()
  }

  // MARK: - Mouse Events

  override func mouseDown(with event: NSEvent) {
    let point = convert(event.locationInWindow, from: nil)
    let expanded = closeButtonRect.insetBy(dx: -4, dy: -4)
    if expanded.contains(point) {
      Logger.debug("Close button clicked", module: "Badge")
      onCloseClick?()
    }
  }

  // MARK: - Appearance Change

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsDisplay = true
  }
}
