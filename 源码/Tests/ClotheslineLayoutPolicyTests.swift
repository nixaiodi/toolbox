// Copyright 2026 Toolbox. All rights reserved.
//
// ClotheslineLayoutPolicyTests.swift
// 晾衣绳 Pin 分区、容量淘汰与抛物线几何纯逻辑门禁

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

    print("CLOTHESLINE_LAYOUT_POLICY_OK")
  }
}
