// Copyright 2026 Toolbox. All rights reserved.
//
// ScrollFlipDecisionTests.swift
// 滚轮翻转判定门禁（SCROLL-1 v5.1）：
// 1. 鼠标滚轮（continuous=0）必须判定为 .mouse → 翻转
// 2. 触控板（continuous=1）必须判定为 .trackpad → 放行
// 3. **momentum/scrollPhase 非 0 的 continuous=0 事件必须仍判为 .mouse**：
//    部分鼠标（小米/罗技等带平滑滚轮或驱动合成）也带非零 phase 值，
//    v5.0 曾按 phase 放行导致鼠标滚轮整批漏翻（用户真机报修
//    「滑动滚轮方向不生效」），v5.1 收紧为 continuous 单判
// 4. 翻转写回顺序必须为 Delta → FixedPt → Point（Scroll Reverser 注释坑：
//    先设 DeltaAxis 会令 macOS 按 8x 系数重算 PointDeltaAxis，丢平滑滚动）

import Foundation

@main
struct ScrollFlipDecisionTests {
  static func main() {
    testMouseDiscrete()
    testMouseWithPhaseStillMouse()
    testTrackpadContinuous()
    testWriteBackOrder()
    print("SCROLL_FLIP_DECISION_OK")
  }

  private static func testMouseDiscrete() {
    var state = ScrollFlipDecisionState()
    let kind = ScrollFlipDecision.classify(
      continuous: false, momentumPhase: 0, scrollPhase: 0, state: &state)
    precondition(kind == .mouse, "鼠标离散滚轮必须判定为 .mouse（翻转）")
  }

  private static func testMouseWithPhaseStillMouse() {
    // v5.1 回归样本（用户真机报修）：鼠标滚轮事件带非零 momentum/scrollPhase
    // （小米/罗技平滑滚轮驱动合成），必须仍判为 .mouse 翻转，不得按 phase 放行
    var state = ScrollFlipDecisionState()
    let m1 = ScrollFlipDecision.classify(
      continuous: false, momentumPhase: 2.0, scrollPhase: 0, state: &state)
    precondition(m1 == .mouse, "momentumPhase != 0 且 continuous=0 必须仍判为鼠标（v5.1 修正）")
    let m2 = ScrollFlipDecision.classify(
      continuous: false, momentumPhase: 0, scrollPhase: 1.0, state: &state)
    precondition(m2 == .mouse, "scrollPhase != 0 且 continuous=0 必须仍判为鼠标（v5.1 修正）")
    let m3 = ScrollFlipDecision.classify(
      continuous: false, momentumPhase: 3.0, scrollPhase: 2.0, state: &state)
    precondition(m3 == .mouse, "双 phase 非 0 且 continuous=0 必须仍判为鼠标（v5.1 修正）")
  }

  private static func testTrackpadContinuous() {
    var state = ScrollFlipDecisionState()
    let kind = ScrollFlipDecision.classify(
      continuous: true, momentumPhase: 0, scrollPhase: 0, state: &state)
    precondition(kind == .trackpad, "触控板 continuous=1 必须放行")
  }

  private static func testWriteBackOrder() {
    let order = ScrollFlipDecision.writeBackOrder
    precondition(order == ["DeltaAxis", "FixedPtDeltaAxis", "PointDeltaAxis"],
      "写回顺序必须为 Delta → FixedPt → Point（先设 Delta 会丢平滑滚动）")
  }
}
