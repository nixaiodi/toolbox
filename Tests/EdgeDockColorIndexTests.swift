// Copyright 2026 Toolbox. All rights reserved.
//
// EdgeDockColorIndexTests.swift
// 保护 EdgeDock v2 配色契约：同边缘应用级索引唯一 + 一应用一色 + 最小空位回收。
//
// 回归场景：
// 1. edge 上原有索引 {0,1}，取回中间那个（剩 {1}）再吸附**新应用** → 必须回收 0。
// 2. 同 bundle 已有色 2 → 同应用第二个窗口必须继续用 2，不得占用新号。

import Foundation

@main
struct EdgeDockColorIndexTests {
  static func main() {
    // 最小空位（无同 bundle 会话）
    precondition(EdgeDockColorIndex.next(used: []) == 0, "空集合必须从 0 开始")
    precondition(EdgeDockColorIndex.next(used: [0, 1, 2]) == 3, "连续占用必须取下一个空位")
    precondition(EdgeDockColorIndex.next(used: [1]) == 0, "取回中间会话后必须回收最小空位（P1-9 回归）")
    precondition(EdgeDockColorIndex.next(used: [0, 2]) == 1, "空洞必须被填补")
    precondition(EdgeDockColorIndex.next(used: [0, 1, 2, 3, 4, 5]) == 6, "超过调色板数量仍继续递增（取模上色）")
    precondition(EdgeDockColorIndex.next(used: [5]) == 0, "只剩高位占用时必须回收 0")

    // 一应用一色：同 bundle 命中已有索引时直接复用，不占用新号
    precondition(
      EdgeDockColorIndex.next(used: [0, 1], existingIndexForBundle: 2) == 2,
      "同应用已有索引必须复用"
    )
    precondition(
      EdgeDockColorIndex.next(used: [], existingIndexForBundle: 0) == 0,
      "同应用已有 0 时不得改号"
    )
    // existing 优先于 used 冲突扫描（used 应由调用方排除同 bundle）
    precondition(
      EdgeDockColorIndex.next(used: [2], existingIndexForBundle: 2) == 2,
      "existing 优先：调用方负责从 used 中排除同 bundle"
    )

    // 应用级唯一：连续为「不同应用」分配 6 次应恰好占满 0..<6
    var used = Set<Int>()
    for _ in 0..<6 {
      let index = EdgeDockColorIndex.next(used: used)
      precondition(!used.contains(index), "分配结果不得与已占用索引重复")
      used.insert(index)
    }
    precondition(used == Set(0..<6), "连续分配 6 次应恰好占满 0..<6")

    print("EDGE_DOCK_COLOR_INDEX_OK")
  }
}
