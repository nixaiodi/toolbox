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
// 2026-09-16 EdgeDock v2：一应用一色。同一 bundleID 的多个窗口共用同一
// 索引；不同应用在同边缘内仍取最小未占用索引（应用级唯一 + 空位回收）。

import Foundation

enum EdgeDockColorIndex {

  /// 为「同边缘、同一应用」分配配色索引。
  /// - Parameters:
  ///   - used: 同边缘上**其它应用**已占用的索引集合（不含同 bundle）。
  ///   - existingIndexForBundle: 同边缘同 bundle 已有会话时的索引，命中则直接复用。
  static func next(used: Set<Int>, existingIndexForBundle: Int?) -> Int {
    if let existing = existingIndexForBundle { return existing }
    var index = 0
    while used.contains(index) { index += 1 }
    return index
  }

  /// 兼容入口：无同 bundle 会话时的最小空位分配（应用级唯一）。
  static func next(used: Set<Int>) -> Int {
    next(used: used, existingIndexForBundle: nil)
  }
}
