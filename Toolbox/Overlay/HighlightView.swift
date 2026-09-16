// Copyright 2026 Toolbox. All rights reserved.
//
// HighlightView.swift
// 工具箱 MC 悬停指示：轻微压暗 + 左上角红色关闭点
//
// 不绘制边框（与 MC 自带高亮冲突）。仅：
// - 整个缩略图区域 8% 黑色半透明压暗（轻微高亮感）
// - 左上角小红点（直径 12px），提示可按 ⌘W 关闭
// 无任何动画。

import AppKit

/// MC 悬停指示视图
class HighlightView: NSView {

  // MARK: - Configuration

  /// 红点直径
  private let dotDiameter: CGFloat = 12

  /// 红点距左上角内边距
  private let dotInset: CGFloat = 8

  // MARK: - Hit Testing

  /// 红点区域（视图本地坐标），供 hitTest / CGEvent 命中检测
  private(set) var closeDotRect: CGRect = .zero

  /// 点击回调
  var onCloseClick: (() -> Void)?

  // MARK: - Init

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
    // 禁用隐式动画，保证 setFrame/orderFront 时零动画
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

  /// 仅红点区域捕获鼠标，其余穿透到 MC
  override func hitTest(_ point: NSPoint) -> NSView? {
    if closeDotRect.insetBy(dx: -4, dy: -4).contains(point) {
      return self
    }
    return nil
  }

  // MARK: - Drawing

  override func draw(_ dirtyRect: NSRect) {
    super.draw(dirtyRect)
    guard let ctx = NSGraphicsContext.current?.cgContext else { return }

    // 1. 轻微压暗（8% 黑），给"已悬停"的感知，无边框
    ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 0.08))
    ctx.fill(bounds)

    // 2. 左上角红点
    let r = dotDiameter / 2
    let center = CGPoint(x: bounds.minX + dotInset + r, y: bounds.maxY - dotInset - r)
    let dotRect = CGRect(x: center.x - r, y: center.y - r, width: dotDiameter, height: dotDiameter)
    closeDotRect = dotRect

    // 深色底圈（保证亮色缩略图上也可见）
    ctx.addEllipse(in: dotRect.insetBy(dx: -1.5, dy: -1.5))
    ctx.setFillColor(CGColor(red: 0.1, green: 0.1, blue: 0.12, alpha: 0.75))
    ctx.fillPath()

    // 红色实心圆
    ctx.addEllipse(in: dotRect)
    ctx.setFillColor(CGColor(red: 1.0, green: 0.36, blue: 0.33, alpha: 1.0))
    ctx.fillPath()
  }

  // MARK: - Mouse Events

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
