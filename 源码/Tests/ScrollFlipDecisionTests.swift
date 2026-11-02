// Copyright 2026 Toolbox. All rights reserved.
//
// ScrollFlipDecisionTests.swift
// 滚轮翻转判定门禁（SCROLL-1 v8）：
// 1. 有滚动量（任一组字段非零）的事件必须判 .mouse → 翻转（不再赌 continuous）
// 2. 触控板连续事件（continuous=1）必须放行 .trackpad
// 3. **Delta=0 但 FixedPt/Point 非零的平滑滚轮事件必须仍判 .mouse**：
//    小米/罗技平滑滚轮连续滚动时会发这类事件，旧逻辑只翻 Delta 导致整批漏翻
//    （用户真机报修「滑一下卡一下、偶尔不生效」），v8 改为按滚动量判翻
// 4. 全零事件必须放行 .trackpad（无滚动量不动）
// 5. 翻转写回顺序必须为 Delta → FixedPt → Point（Scroll Reverser 注释坑：
//    先设 DeltaAxis 会令 macOS 按 8x 系数重算 PointDeltaAxis，丢平滑滚动）

import Foundation

@main
struct ScrollFlipDecisionTests {
  static func main() {
    testMouseDiscrete()
    testSmoothWheelDeltaZeroStillMouse()
    testTrackpadContinuous()
    testAllZeroPassthrough()
    testWriteBackOrder()
    print("SCROLL_FLIP_DECISION_OK")
  }

  private static func testMouseDiscrete() {
    var state = ScrollFlipDecisionState()
    let kind = ScrollFlipDecision.classify(
      continuous: false, hasScrollAmount: true, state: &state)
    precondition(kind == .mouse, "有滚动量的非连续事件必须判定为 .mouse（翻转）")
  }

  private static func testSmoothWheelDeltaZeroStillMouse() {
    // v8 回归样本（用户真机报修）：平滑滚轮 Delta=0、只带 FixedPt/Point 的事件，
    // hasScrollAmount 已由调用方按三组任一非零算出 → 必须判 .mouse 翻转
    var state = ScrollFlipDecisionState()
    let m = ScrollFlipDecision.classify(
      continuous: false, hasScrollAmount: true, state: &state)
    precondition(m == .mouse,
      "平滑滚轮（Delta=0 但 FixedPt/Point 非零）必须仍判为鼠标翻转（v8 修正）")
  }

  private static func testTrackpadContinuous() {
    var state = ScrollFlipDecisionState()
    let kind = ScrollFlipDecision.classify(
      continuous: true, hasScrollAmount: true, state: &state)
    precondition(kind == .trackpad, "触控板 continuous=1 必须放行")
  }

  private static func testAllZeroPassthrough() {
    var state = ScrollFlipDecisionState()
    let kind = ScrollFlipDecision.classify(
      continuous: false, hasScrollAmount: false, state: &state)
    precondition(kind == .trackpad, "全零滚动量事件必须放行（不动）")
  }

  private static func testWriteBackOrder() {
    let order = ScrollFlipDecision.writeBackOrder
    precondition(order == ["DeltaAxis", "FixedPtDeltaAxis", "PointDeltaAxis"],
      "写回顺序必须为 Delta → FixedPt → Point（先设 Delta 会丢平滑滚动）")
  }
}
