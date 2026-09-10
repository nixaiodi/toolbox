// Copyright 2026 Toolbox. All rights reserved.
//
// WindowBackingScale.swift
// 按目标屏幕同步窗口（含子视图）的 layer 渲染倍率。
//
// 为什么必须显式做（2026-09-10 实测，2x 内建屏 ↔ 1x Redmi 外接屏）：
// NSWindow 的 layer.contentsScale 在窗口创建/首次显示时确定，之后把窗口移到
// **另一块缩放比不同的显示器**时 AppKit 不会更新它——
//   实验：窗口先在 2x 内建屏显示（contentsScale=2.0），移到 1x Redmi 后
//   contentsScale 仍为 2.0，连 display() 都不纠正。
// 结果：内容按 2 倍像素渲染再被缩回 1x 显示 → 线条/文字发虚、清晰度下降。
// 这正是「排列三条线悬停放大后在外接屏上模糊、在内建屏圆润」的根因。
//
// 用法：在**把窗口摆到某块屏上**的那一刻调用（setFrame 之后、display 之前），
// 因为窗口只会由我们自己在这些位置移动。

import AppKit

enum WindowBackingScale {

  /// 按屏幕的 backingScaleFactor 同步窗口内容视图及其已有 layer 的子视图。
  static func apply(_ window: NSWindow, for screen: NSScreen?) {
    guard let screen else { return }
    apply(window, scale: screen.backingScaleFactor)
  }

  /// 按显式倍率同步（调用点已经有 screen 时优先用上面的重载）。
  static func apply(_ window: NSWindow, scale: CGFloat) {
    guard scale > 0, let root = window.contentView else { return }
    apply(root, scale: scale, isRoot: true)
  }

  private static func apply(_ view: NSView, scale: CGFloat, isRoot: Bool = false) {
    // 根视图强制 layer-backed：AppKit 会在首次 display 时才建 layer，并且可能
    // 用错误的倍率初始化（实测在 1x 屏上也会建出 contentsScale=2.0）；
    // 子视图不强制，避免改变它们原本的绘制路径。
    if isRoot || view.layer != nil || view.wantsLayer {
      view.wantsLayer = true
      if let layer = view.layer, layer.contentsScale != scale {
        layer.contentsScale = scale
      }
    }
    for sub in view.subviews {
      apply(sub, scale: scale)
    }
  }
}
