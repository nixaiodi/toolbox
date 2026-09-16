// Copyright 2026 Toolbox. All rights reserved.
//
// HighlightView.swift
// 工具箱 MC 悬停指示：仅左上角红色关闭点（F-10 李工裁定：不再压暗背景）
//
// 不绘制边框（与 MC 自带高亮冲突）。仅：
// - 左上角小红点（直径 10px），提示可按 ⌘W 关闭
// 无压暗、无动画。
//
// 点击语义（F-10）：覆盖窗 ignoresMouseEvents=true 全穿透，本视图的
// hitTest/mouseDown 正常情况下不再收到事件；红点命中由
// HighlightOverlayManager.processCloseDotClick 在 CGEventTap 层处理
// （先于窗口分发，穿透不误伤）。保留视图侧路径仅作兜底。

import AppKit

/// MC 悬停指示视图
class HighlightView: NSView {

  // MARK: - Configuration

  /// 红点直径（F-10：12 → 10，缩小一点）
  private let dotDiameter: CGFloat = 10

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

    // F-10：不再绘制 8% 压暗背景，仅保留红点

    // P-7：小缩略图防裁剪——内边距自适应收缩；框体比红点还小则整个不画
    //（MC 内部动画期 AX 会报中间态小 frame，固定 8pt 内边距会把红点裁掉一半）
    let minSide = min(bounds.width, bounds.height)
    guard minSide >= dotDiameter + 2 else {
      closeDotRect = .zero
      return
    }
    let inset = max(1, min(dotInset, (minSide - dotDiameter) / 2))

    // 左上角红点
    let r = dotDiameter / 2
    let center = CGPoint(x: bounds.minX + inset + r, y: bounds.maxY - inset - r)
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
