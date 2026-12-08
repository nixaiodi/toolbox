// Copyright 2026 Toolbox. All rights reserved.
//
// ClotheslineLayoutPolicyTests.swift
// 晾衣绳 Pin 分区、容量淘汰、分页加载与视口裁剪纯逻辑门禁

import CoreGraphics
import Foundation

private func assertEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String) {
  if actual != expected {
    fputs("FAIL: \(message) — expected \(expected), got \(actual)\n", stderr)
    exit(1)
  }
}

private func assertTrue(_ cond: Bool, _ message: String) {
  if !cond {
    fputs("FAIL: \(message)\n", stderr)
    exit(1)
  }
}

@main
enum ClotheslineLayoutPolicyTests {
  static func main() {
    // 1. 抛物线对称性：两端高、中间垂度最大
    let width: CGFloat = 1440
    let leftY = ClotheslineLayoutPolicy.ropeY(x: 0, width: width)
    let midY = ClotheslineLayoutPolicy.ropeY(x: width / 2, width: width)
    let rightY = ClotheslineLayoutPolicy.ropeY(x: width, width: width)
    assertEqual(leftY, ClotheslineLayoutPolicy.ropeTop, "左端点应贴合 ropeTop")
    assertEqual(rightY, ClotheslineLayoutPolicy.ropeTop, "右端点应贴合 ropeTop")
    assertTrue(midY > leftY, "绳索中段应自然下垂")

    // 2. Pin 固定条目置左，超限只淘汰最旧未 Pin 条目
    let t0 = Date(timeIntervalSince1970: 100)
    let idPin = UUID()
    let idOld1 = UUID()
    let idOld2 = UUID()
    let idNew = UUID()

    let input = [
      ClotheslineSlotItem(id: idOld1, isPinned: false, createdAt: t0),
      ClotheslineSlotItem(id: idPin, isPinned: true, createdAt: t0.addingTimeInterval(1)),
      ClotheslineSlotItem(id: idOld2, isPinned: false, createdAt: t0.addingTimeInterval(2)),
      ClotheslineSlotItem(id: idNew, isPinned: false, createdAt: t0.addingTimeInterval(3)),
    ]

    let result = ClotheslineLayoutPolicy.normalizeAndPrune(items: input, maxItems: 3)
    assertEqual(result.kept.map(\.id), [idPin, idOld2, idNew], "Pin 条目必须排在最左且不被淘汰")
    assertEqual(result.evictedIDs, [idOld1], "应仅淘汰最旧未 Pin 条目")

    // 3. 当全部都是 Pin 条目且超出上限时，不强行删除 Pin 项
    let allPinned = [
      ClotheslineSlotItem(id: idPin, isPinned: true, createdAt: t0),
      ClotheslineSlotItem(id: idOld1, isPinned: true, createdAt: t0.addingTimeInterval(1)),
    ]
    let pinOverflow = ClotheslineLayoutPolicy.normalizeAndPrune(items: allPinned, maxItems: 1)
    assertEqual(pinOverflow.kept.count, 2, "已 Pin 条目不应被自动挤掉")
    assertEqual(pinOverflow.evictedIDs, [], "不应淘汰任何 Pin 条目")

    // 4. 分页加载：120 条非 Pin + 2 条 Pin，默认加载 50 条，余 70 条；再加 50 条至 100，余 20 条
    var many: [ClotheslineSlotItem] = [
      ClotheslineSlotItem(id: UUID(), isPinned: true, createdAt: t0),
      ClotheslineSlotItem(id: UUID(), isPinned: true, createdAt: t0.addingTimeInterval(1)),
    ]
    for i in 0..<120 {
      many.append(ClotheslineSlotItem(id: UUID(), isPinned: false, createdAt: t0.addingTimeInterval(Double(10 + i))))
    }
    let page1 = ClotheslineLayoutPolicy.pageSlice(items: many, loadedLimit: 50, isSearching: false)
    assertEqual(page1.visibleItems.count, 52, "2 条 Pin + 50 条最新历史")
    assertEqual(page1.hiddenOlderCount, 70, "应剩余 70 条更早历史未加载")
    assertEqual(page1.visibleItems.last?.id, many.last?.id, "分页必须包含最新条目")

    let page2 = ClotheslineLayoutPolicy.pageSlice(items: many, loadedLimit: 100, isSearching: false)
    assertEqual(page2.visibleItems.count, 102, "加载更多后应为 2 条 Pin + 100 条历史")
    assertEqual(page2.hiddenOlderCount, 20, "应剩余 20 条未加载")

    let searchPage = ClotheslineLayoutPolicy.pageSlice(items: many, loadedLimit: 50, isSearching: true)
    assertEqual(searchPage.visibleItems.count, 122, "搜索态应覆盖全部条目")
    assertEqual(searchPage.hiddenOlderCount, 0, "搜索态不展示加载更多")

    // 5. 视口裁剪：100 条历史在 1440pt 屏上只渲染约十张，绝不全量实例化
    let rendered = ClotheslineLayoutPolicy.visibleRenderIndices(
      count: 100,
      width: 1440,
      visibleCount: 7,
      scrollOffset: 0,
      pinnedCount: 2
    )
    assertTrue(rendered.count <= 12, "视口裁剪应将渲染卡片控制在可见缓冲区内，实测 \(rendered.count)")
    assertTrue(rendered.contains(99), "应包含最新条目")

    // 6. 滚轮方向映射：触控板右滑 +X 看旧（>0），鼠标下滚 -Y 看旧（>0）
    assertTrue(
      ClotheslineLayoutPolicy.horizontalScrollDelta(deltaX: 20, deltaY: 0, hasPreciseDeltas: true) > 0,
      "触控板双指右滑应增加 scrollOffset 拉出旧卡片"
    )
    assertTrue(
      ClotheslineLayoutPolicy.horizontalScrollDelta(deltaX: 0, deltaY: -1, hasPreciseDeltas: false) > 0,
      "鼠标向下滚轮应增加 scrollOffset 拉出旧卡片"
    )

    print("CLOTHESLINE_LAYOUT_POLICY_OK")
  }
}
