// Copyright 2026 Toolbox. All rights reserved.
//
// EdgeDockStripGeometry.swift
// EdgeDock 线条条几何：视觉排版与贴边命中条共用的唯一真源。
//
// EDGE-HIT-1（2026-10-22 李工报修）：吸附成功后线条的命中区此前就是整个
// overlay 窗口——40pt 宽 × 整个屏幕高度，点哪都能取回/误触。新契约：
//   · 只有紧贴屏幕边缘的 1pt 宽命中条接收鼠标；
//   · 纵向只认线条本体（58pt/条，条间 4pt 间距是死区）；
//   · 命中条之外，鼠标事件全部穿透给下层应用（视觉 overlay 全程忽略鼠标）。
// 「点在哪条线上」与「线画在哪」必须同源，所以两边都从本文件取几何。

import CoreGraphics

enum EdgeDockStripGeometry {

  /// 单条线条高度（与 EdgeDockLineView 的排版一致）。
  static let lineHeight: CGFloat = 58
  /// 相邻线条间距（死区：落在间距里不算命中任何线条）。
  static let lineGap: CGFloat = 4
  /// 命中条宽度：必须紧贴屏幕边缘才可操作（李工 2026-10-22 指定 1px）。
  static let hitWidth: CGFloat = 1

  /// 线条条总高度；0 条时为 0。
  static func totalHeight(count: Int) -> CGFloat {
    guard count > 0 else { return 0 }
    return CGFloat(count) * lineHeight + CGFloat(count - 1) * lineGap
  }

  /// 第 index 条线条在条带内的纵向起点（底部原点；index 0 = 最上面一条）。
  static func lineOriginY(index: Int, count: Int) -> CGFloat {
    totalHeight(count: count) - CGFloat(index + 1) * lineHeight - CGFloat(index) * lineGap
  }

  /// 条带内某点（底部原点）命中的线条索引；落在间距/越界 → nil。
  static func lineIndex(atLocalY y: CGFloat, count: Int) -> Int? {
    guard count > 0, y >= 0, y < totalHeight(count: count) else { return nil }
    for index in 0..<count {
      let origin = lineOriginY(index: index, count: count)
      if y >= origin && y < origin + lineHeight { return index }
    }
    return nil
  }

  /// 线条条在屏幕内的纵向原点（AppKit 底部原点，屏幕内居中）。
  static func stripOriginY(screenHeight: CGFloat, count: Int) -> CGFloat {
    (screenHeight - totalHeight(count: count)) / 2
  }
}
