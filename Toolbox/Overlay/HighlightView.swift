// Copyright 2026 Toolbox. All rights reserved.
//
// HighlightView.swift
// 工具箱 悬停指示标记绘制视图
//
// 在 MC 缩略图的左上角绘制 macOS 风格交通灯关闭标记：
// - 磨砂胶囊形深色半透明背景
// - 红/黄/绿三圆点，红色（关闭）高亮，黄绿暗淡
// - 渐变填充 + 细边框，模拟 macOS 原生窗口控件
// - 自动跟随系统外观适配深色/浅色模式

import AppKit

/// 悬停指示标记绘制视图 — macOS 交通灯风格
class HighlightView: NSView {

  // MARK: - Configuration

  /// 圆点直径
  private let dotDiameter: CGFloat = 14

  /// 圆点间距
  private let dotGap: CGFloat = 6

  /// 胶囊内边距
  private let padH: CGFloat = 7
  private let padV: CGFloat = 5

  /// 胶囊超出窗口边缘的距离（正值 = 整体在外侧）
  private let outsideOffset: CGFloat = 2

  // MARK: - Badge Hit Testing

  /// 胶囊区域（视图本地坐标），供 hitTest 使用
  private(set) var capsuleRect: CGRect = .zero

  /// 点击回调：0=红(关闭), 1=黄(最小化), 2=绿(最大化)
  var onDotClick: ((Int) -> Void)?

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

  /// 仅在交通灯胶囊区域内捕获鼠标事件，其余区域返回 nil 让事件穿透到下层窗口（MC）
  override func hitTest(_ point: NSPoint) -> NSView? {
    let expanded = capsuleRect.insetBy(dx: -4, dy: -4)
    if expanded.contains(point) {
      return self
    }
    return nil
  }

  // MARK: - Drawing

  override func draw(_ dirtyRect: NSRect) {
    super.draw(dirtyRect)

    guard let context = NSGraphicsContext.current?.cgContext else { return }

    let dotR = dotDiameter / 2

    // 内容宽度：3 个圆点 + 2 个间距
    let contentW = 3 * dotDiameter + 2 * dotGap
    let capW = contentW + 2 * padH
    let capH = dotDiameter + 2 * padV
    let capRadius = capH / 2

    // 胶囊定位：左上角，部分超出窗口边缘
    let capX = bounds.minX + outsideOffset
    let capY = bounds.maxY - capH - outsideOffset
    let capRect = CGRect(x: capX, y: capY, width: capW, height: capH)
    capsuleRect = capRect  // 记录位置供 hitTest 使用

    // 1. 胶囊深色背景（高不透明度，确保在暗色 MC 背景上可见）
    let capsulePath = CGPath(roundedRect: capRect, cornerWidth: capRadius, cornerHeight: capRadius, transform: nil)
    context.addPath(capsulePath)
    context.setFillColor(red: 0.08, green: 0.08, blue: 0.1, alpha: 0.72)
    context.fillPath()

    // 胶囊边框（更明显）
    context.addPath(capsulePath)
    context.setStrokeColor(red: 1, green: 1, blue: 1, alpha: 0.22)
    context.setLineWidth(0.8)
    context.strokePath()

    // 2. 绘制三个交通灯圆点
    let dotConfigs: [(topR: CGFloat, topG: CGFloat, topB: CGFloat,
                      botR: CGFloat, botG: CGFloat, botB: CGFloat,
                      borderR: CGFloat, borderG: CGFloat, borderB: CGFloat, borderA: CGFloat,
                      alpha: CGFloat)] = [
      // 红色（关闭）— 全亮
      (1.0, 0.38, 0.35,
       0.82, 0.22, 0.20,
       0.6, 0.12, 0.12, 0.7,
       1.0),
      // 黄色（最小化）— 暗淡
      (1.0, 0.76, 0.20,
       0.85, 0.60, 0.12,
       0.55, 0.40, 0.08, 0.6,
       0.5),
      // 绿色（最大化）— 暗淡
      (0.20, 0.80, 0.28,
       0.12, 0.60, 0.18,
       0.10, 0.42, 0.14, 0.6,
       0.5),
    ]

    let colorSpace = CGColorSpaceCreateDeviceRGB()

    for (i, c) in dotConfigs.enumerated() {
      let dotX = capX + padH + CGFloat(i) * (dotDiameter + dotGap) + dotR
      let dotY = capY + padV + dotR
      let dotRect = CGRect(x: dotX - dotR, y: dotY - dotR, width: dotDiameter, height: dotDiameter)

      context.saveGState()
      context.setAlpha(c.alpha)

      // 裁剪到圆形
      context.addEllipse(in: dotRect)
      context.clip()

      // 对角线性渐变（左上亮 → 右下暗）
      let colors = [
        CGColor(red: c.topR, green: c.topG, blue: c.topB, alpha: 1),
        CGColor(red: c.botR, green: c.botG, blue: c.botB, alpha: 1),
      ] as CFArray
      if let gradient = CGGradient(colorsSpace: colorSpace, colors: colors, locations: [0, 1]) {
        let top = CGPoint(x: dotX - dotR, y: dotY + dotR)
        let bottom = CGPoint(x: dotX + dotR, y: dotY - dotR)
        context.drawLinearGradient(gradient, start: top, end: bottom, options: [])
      }

      context.restoreGState()

      // 圆点边框
      context.saveGState()
      context.setAlpha(c.alpha)
      context.addEllipse(in: dotRect)
      context.setStrokeColor(red: c.borderR, green: c.borderG, blue: c.borderB, alpha: c.borderA)
      context.setLineWidth(0.8)
      context.strokePath()
      context.restoreGState()
    }
  }

  // MARK: - Mouse Events

  override func mouseDown(with event: NSEvent) {
    let point = convert(event.locationInWindow, from: nil)

    // 检测点击了哪个圆点
    for i in 0..<3 {
      let dotX = capsuleRect.minX + padH + CGFloat(i) * (dotDiameter + dotGap) + dotDiameter / 2
      let dotY = capsuleRect.minY + padV + dotDiameter / 2
      let dx = point.x - dotX
      let dy = point.y - dotY
      // 点击区域稍微放大一点（+3px），更容易点中
      if dx * dx + dy * dy <= (dotDiameter / 2 + 3) * (dotDiameter / 2 + 3) {
        Logger.debug("Badge dot clicked: \(i) (0=close, 1=minimize, 2=maximize)", module: "Badge")
        onDotClick?(i)
        return
      }
    }
  }

  // MARK: - Appearance Change

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsDisplay = true
  }
}
