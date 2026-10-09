// Copyright 2026 Toolbox. All rights reserved.
//
// ScrollFlipDecisionTests.swift
// 滚轮翻转判定门禁（SCROLL-1 v5）：
// 1. 鼠标滚轮（continuous=0，无 phase）必须判定为 .mouse → 翻转
// 2. 触控板（continuous=1 或带 momentum/scroll phase）必须判定为 .trackpad → 放行
// 3. 两路都无法判定时沿用上一次结果（治「偶尔某一下没翻过来」）
// 4. 翻转写回顺序必须为 Delta → FixedPt → Point（Scroll Reverser 注释坑：
//    先设 DeltaAxis 会令 macOS 按 8x 系数重算 PointDeltaAxis，丢平滑滚动）

import Foundation

@main
struct ScrollFlipDecisionTests {
  static func main() {
    testMouseDiscrete()
    testTrackpadContinuous()
    testTrackpadMomentumPhase()
    testTrackpadScrollPhase()
    testUndecidableCarriesLast()
    testWriteBackOrder()
    print("SCROLL_FLIP_DECISION_OK")
  }

  private static func testMouseDiscrete() {
    var state = ScrollFlipDecisionState()
    let kind = ScrollFlipDecision.classify(
      continuous: false, momentumPhase: 0, scrollPhase: 0, state: &state)
    precondition(kind == .mouse, "鼠标离散滚轮必须判定为 .mouse（翻转）")
  }

  private static func testTrackpadContinuous() {
    var state = ScrollFlipDecisionState()
    let kind = ScrollFlipDecision.classify(
      continuous: true, momentumPhase: 0, scrollPhase: 0, state: &state)
    precondition(kind == .trackpad, "触控板 continuous=1 必须放行")
    // 判定后 lastEventWasMouse 必须被更新为 false
    let next = ScrollFlipDecision.classify(
      continuous: false, momentumPhase: 0, scrollPhase: 0, state: &state)
    precondition(next == .trackpad, "触控板之后信息不足事件应沿用 trackpad，不得误翻")
  }

  private static func testTrackpadMomentumPhase() {
    var state = ScrollFlipDecisionState(lastEventWasMouse: true)
    let kind = ScrollFlipDecision.classify(
      continuous: false, momentumPhase: 2.0, scrollPhase: 0, state: &state)
    precondition(kind == .trackpad, "momentumPhase != 0 必须判定为触控板（即使 continuous=0）")
  }

  private static func testTrackpadScrollPhase() {
    var state = ScrollFlipDecisionState(lastEventWasMouse: true)
    let kind = ScrollFlipDecision.classify(
      continuous: false, momentumPhase: 0, scrollPhase: 1.0, state: &state)
    precondition(kind == .trackpad, "scrollPhase != 0 必须判定为触控板（即使 continuous=0）")
  }

  private static func testUndecidableCarriesLast() {
    // 上一次是鼠标：信息不足沿用 .mouse（翻转不中断）
    var mouseState = ScrollFlipDecisionState(lastEventWasMouse: true)
    let m = ScrollFlipDecision.classify(
      continuous: false, momentumPhase: 0, scrollPhase: 0, state: &mouseState)
    precondition(m == .mouse, "信息不足必须沿用上一次 .mouse")

    // 上一次是触控板：信息不足沿用 .trackpad
    var padState = ScrollFlipDecisionState(lastEventWasMouse: false)
    let t = ScrollFlipDecision.classify(
      continuous: false, momentumPhase: 0, scrollPhase: 0, state: &padState)
    precondition(t == .trackpad, "信息不足必须沿用上一次 .trackpad")
  }

  private static func testWriteBackOrder() {
    let order = ScrollFlipDecision.writeBackOrder
    precondition(order == ["DeltaAxis", "FixedPtDeltaAxis", "PointDeltaAxis"],
      "写回顺序必须为 Delta → FixedPt → Point（先设 Delta 会丢平滑滚动）")
  }
}
