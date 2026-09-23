// Copyright 2026 Toolbox. All rights reserved.
//
// HighlightView.swift
// 工具箱 MC 悬停指示 + 关窗按钮（职责拆分 2026-09-23）
//
// 两个视觉元素，职责不同：
// 1. **关窗按钮**（左上角红点，closeDotRect）：可点关闭 / 提示 ⌘W。钉在缩略图角上。
// 2. **悬停指示**（hoverDotRect，跟鼠标）：只回答「鼠标在哪个窗上」。不参与点击。
//
// 点击语义：覆盖窗 ignoresMouseEvents=true；关窗命中在
// HighlightOverlayManager.processCloseDotClick（CGEventTap），**只认 closeDotRect**。

import AppKit

/// MC 悬停指示 + 关窗按钮视图
class HighlightView: NSView {

  // MARK: - Configuration

  /// 关窗按钮直径（F-10：12 → 10）
  private let dotDiameter: CGFloat = 10

  /// 关窗按钮距左上角内边距
  private let dotInset: CGFloat = 8

  /// 悬停指示点直径（跟鼠标，略小于按钮）
  private let hoverDotDiameter: CGFloat = 8

  // MARK: - Hit Testing

  /// 关窗按钮区域（视图本地坐标）——唯一可点区域
  private(set) var closeDotRect: CGRect = .zero

  /// 悬停指示点区域（视图本地坐标）——**不可点**，仅视觉
  private(set) var hoverDotRect: CGRect = .zero

  /// 关窗按钮点击回调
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

  /// 仅关窗按钮捕获鼠标（hoverDot 不参与）；其余穿透到 MC
  override func hitTest(_ point: NSPoint) -> NSView? {
    if closeDotRect.insetBy(dx: -4, dy: -4).contains(point) {
      return self
    }
    return nil
  }

  // MARK: - Drawing

  /// 绘制：① 左上关窗按钮 ② 鼠标旁悬停指示
  /// - Parameter dirtyRect: 系统脏矩形
  /// - Note: 职责拆分（2026-09-23）：指示跟鼠标保证「认出必可见」；按钮钉角保证关窗可点。
  override func draw(_ dirtyRect: NSRect) {
    super.draw(dirtyRect)
    guard let ctx = NSGraphicsContext.current?.cgContext else { return }

    // —— ① 关窗按钮（左上角，可点）——
    let minSide = min(bounds.width, bounds.height)
    if minSide >= 3 {
      let diameter = min(dotDiameter, max(4, floor(minSide * 0.22)))
      let inset = max(1, min(dotInset, (minSide - diameter) / 2))
      let r = diameter / 2
      let center = CGPoint(x: bounds.minX + inset + r, y: bounds.maxY - inset - r)
      let dotRect = CGRect(x: center.x - r, y: center.y - r, width: diameter, height: diameter)
      closeDotRect = dotRect

      ctx.addEllipse(in: dotRect.insetBy(dx: -1.5, dy: -1.5))
      ctx.setFillColor(CGColor(red: 0.1, green: 0.1, blue: 0.12, alpha: 0.75))
      ctx.fillPath()
      ctx.addEllipse(in: dotRect)
      ctx.setFillColor(CGColor(red: 1.0, green: 0.36, blue: 0.33, alpha: 1.0))
      ctx.fillPath()
    } else {
      closeDotRect = .zero
    }

    // —— ② 悬停指示（跟鼠标，不可点）——
    // 鼠标转到本视图坐标；不在框内则不画（避免点飞出缩略图）
    let mouseWin = window?.mouseLocationOutsideOfEventStream
    if let mouseWin {
      let local = convert(mouseWin, from: nil)
      let hr = hoverDotDiameter / 2
      let hRect = CGRect(x: local.x - hr, y: local.y - hr, width: hoverDotDiameter, height: hoverDotDiameter)
      if bounds.insetBy(dx: -8, dy: -8).contains(local) {
        hoverDotRect = hRect
        ctx.addEllipse(in: hRect.insetBy(dx: -1.5, dy: -1.5))
        ctx.setFillColor(CGColor(red: 0.1, green: 0.1, blue: 0.12, alpha: 0.55))
        ctx.fillPath()
        ctx.addEllipse(in: hRect)
        ctx.setFillColor(CGColor(red: 1.0, green: 0.36, blue: 0.33, alpha: 0.9))
        ctx.fillPath()
      } else {
        // 鼠标不在 overlay 内：指示画在 overlay 内离鼠标最近处，保证「认出仍有反馈」
        let clamped = CGPoint(
          x: min(max(local.x, bounds.minX + hr), bounds.maxX - hr),
          y: min(max(local.y, bounds.minY + hr), bounds.maxY - hr)
        )
        hoverDotRect = CGRect(x: clamped.x - hr, y: clamped.y - hr, width: hoverDotDiameter, height: hoverDotDiameter)
        ctx.addEllipse(in: hoverDotRect)
        ctx.setFillColor(CGColor(red: 1.0, green: 0.36, blue: 0.33, alpha: 0.75))
        ctx.fillPath()
      }
    } else {
      hoverDotRect = .zero
    }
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
