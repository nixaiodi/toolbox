// Copyright 2026 Toolbox. All rights reserved.
//
// EdgeDockColorIndexTests.swift
// 保护 P1-9 的配色索引分配契约：同一边缘内索引唯一，且优先回收最小空位。
//
// 回归场景：edge 上原有索引 {0,1}，用户取回中间那个（剩 {1}）再吸附新窗口。
// 旧实现用「现有会话个数」当索引 → 新窗口拿到 1，与仍然存在的 1 撞号（同色）。

import Foundation

@main
struct EdgeDockColorIndexTests {
  static func main() {
    precondition(EdgeDockColorIndex.next(used: []) == 0, "空集合必须从 0 开始")
    precondition(EdgeDockColorIndex.next(used: [0, 1, 2]) == 3, "连续占用必须取下一个空位")
    precondition(EdgeDockColorIndex.next(used: [1]) == 0, "取回中间会话后必须回收最小空位（P1-9 回归）")
    precondition(EdgeDockColorIndex.next(used: [0, 2]) == 1, "空洞必须被填补")
    precondition(EdgeDockColorIndex.next(used: [0, 1, 2, 3, 4, 5]) == 6, "超过调色板数量仍继续递增（取模上色）")
    precondition(EdgeDockColorIndex.next(used: [5]) == 0, "只剩高位占用时必须回收 0")

    // 唯一性：连续分配 6 次应恰好占满 0..<6，且任何一次都不与已占用重复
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
