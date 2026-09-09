// Copyright 2026 Toolbox. All rights reserved.
//
// EdgeDockColorIndex.swift
// 吸附窗口配色索引分配。
//
// 2026-09-09 审查项 P1-9：原先用「同边缘现有会话个数」当索引
// （`let colorIndex = edgeSessions.count`）。解除吸附中间一个再吸附新窗口时
// 会撞号（例如 edge 上原有 0/1，取回 0 后新窗口又拿到 1），两条线同色；
// 且 updateOverlayForEdge 用 max(colorIndex) 决定 overlay 落在哪块屏，
// 撞号会让这个选择变得不确定。
//
// 这里改为「最小未占用索引」：同一边缘内索引唯一，配色稳定可区分。

import Foundation

enum EdgeDockColorIndex {

  /// 在同一边缘已占用的索引集合中取最小未占用值（从 0 开始）。
  /// - Parameter used: 同一边缘上仍然吸附着的会话所用索引。
  static func next(used: Set<Int>) -> Int {
    var index = 0
    while used.contains(index) { index += 1 }
    return index
  }
}
