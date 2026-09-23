// Copyright 2026 Toolbox. All rights reserved.
//
// HighlightView.swift
// 工具箱 MC 关窗按钮（2026-09-23 用户裁定：只保留窗口角红点）
//
// 职责：
// - **关窗按钮**（左上角红点，closeDotRect）：可点关闭 / 提示 ⌘W。钉在缩略图角上。
// - **不要**鼠标旁指示点（用户 2026-09-23：打开 MC 鼠标上不需要小红点）。
//
// 点击语义：覆盖窗 ignoresMouseEvents=true；关窗命中在
// HighlightOverlayManager.processCloseDotClick（CGEventTap），只认 closeDotRect。

import AppKit

/// MC 关窗按钮视图（缩略图左上角红点）
class HighlightView: NSView {

  // MARK: - Configuration

  /// 关窗按钮直径（F-10：12 → 10）
  private let dotDiameter: CGFloat = 10

  /// 关窗按钮距左上角内边距
  private let dotInset: CGFloat = 8

  // MARK: - Hit Testing

  /// 关窗按钮区域（视图本地坐标）——唯一可点区域
  private(set) var closeDotRect: CGRect = .zero

  /// 关窗按钮点击回调
  var onCloseClick: (() -> Void)?

  // MARK: - Init

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
    layer?.actions = [
      "bounds": NSNull(), "position": NSNull(),
      "backgroundColor": NSNull(), "opacity": NSNull(),
    ]
  }

  required init?(coder: NSCoder) {
    super.init(coder: coder)
    wantsLayer = true
    layer?.actions = [
      "bounds": NSNull(), "position": NSNull(),
      "backgroundColor": NSNull(), "opacity": NSNull(),
    ]
  }

  // MARK: - Hit Testing

  /// 仅关窗按钮捕获鼠标；其余穿透到 MC
  override func hitTest(_ point: NSPoint) -> NSView? {
    if closeDotRect.insetBy(dx: -4, dy: -4).contains(point) {
      return self
    }
    return nil
  }

  // MARK: - Drawing

  /// 绘制：仅左上角关窗按钮（无鼠标指示点）。
  override func draw(_ dirtyRect: NSRect) {
    super.draw(dirtyRect)
    guard let ctx = NSGraphicsContext.current?.cgContext else { return }

    let minSide = min(bounds.width, bounds.height)
    guard minSide >= 3 else {
      closeDotRect = .zero
      return
    }
    let diameter = min(dotDiameter, max(4, floor(minSide * 0.22)))
    let inset = max(1, min(dotInset, (minSide - diameter) / 2))
    let r = diameter / 2
    let center = CGPoint(x: bounds.minX + inset + r, y: bounds.maxY - inset - r)
    let dotRect = CGRect(x: center.x - r, y: center.y - r, width: diameter, height: diameter)
    closeDotRect = dotRect

    // 深色底圈（亮色缩略图上也可辨）
    ctx.addEllipse(in: dotRect.insetBy(dx: -1.5, dy: -1.5))
    ctx.setFillColor(CGColor(red: 0.1, green: 0.1, blue: 0.12, alpha: 0.75))
    ctx.fillPath()
    // 红色实心圆
    ctx.addEllipse(in: dotRect)
    ctx.setFillColor(CGColor(red: 1.0, green: 0.36, blue: 0.33, alpha: 1.0))
    ctx.fillPath()
  }

  // MARK: - Mouse Events

  /// 兜底关窗点击（正常由 CGEventTap 走 closeDotRect）
  override func mouseDown(with event: NSEvent) {
    let pt = convert(event.locationInWindow, from: nil)
    if closeDotRect.insetBy(dx: -4, dy: -4).contains(pt) {
      onCloseClick?()
    }
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsDisplay = true
  }
}