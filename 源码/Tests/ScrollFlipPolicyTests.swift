// Copyright 2026 Toolbox. All rights reserved.
//
// ScrollFlipPolicyTests.swift
// 纯方向反转核心策略与编码器回弹去抖门禁（SCROLL-PURE-1）

import Foundation

@main
struct ScrollFlipPolicyTests {

  static func main() {
    testDeviceAttributionPriority()
    testUnknownFallbackToContinuous()
    testWriteBackOrderContract()
    testNormalContinuousFlipNeverBlocked()
    testBounceSuppressedAndRecovered()
    testFastIntentionalReversalAllowedFromSecondTick()
    testDeliberateSlowReversalZeroLatency()
    testHighSpeedMultiTickReversalNotSuppressed()
    testBounceFilterCanBeDisabled()
    testHorizontalScrollAlwaysFlippedWithoutVerticalStatePollution()
    print("ScrollFlipPolicyTests: 全部通过")
  }

  private static func makeEvent(
    source: ScrollDeviceSource = .mouse,
    continuous: Bool = false,
    delta1: Int64 = 0,
    delta2: Int64 = 0,
    fixed1: Double = 0,
    fixed2: Double = 0,
    point1: Double = 0,
    point2: Double = 0,
    t: TimeInterval = 10.0
  ) -> ScrollEventSnapshot {
    ScrollEventSnapshot(
      deviceSource: source,
      isContinuous: continuous,
      delta1: delta1,
      delta2: delta2,
      fixed1: fixed1,
      fixed2: fixed2,
      point1: point1,
      point2: point2,
      timestamp: t
    )
  }

  /// 硬件归因优先：鼠标即使发 continuous=1 仍翻；触控板即使发 continuous=0 仍放行
  private static func testDeviceAttributionPriority() {
    var state = ScrollFlipPolicyState()
    let smoothMouse = makeEvent(source: .mouse, continuous: true, delta1: 0, fixed1: 0.5, point1: 6.0, t: 1.0)
    precondition(ScrollFlipPolicy.evaluate(smoothMouse, state: &state) == .flip, "硬件识别为鼠标时即使 continuous=1 也必须翻转")

    let weirdTrackpad = makeEvent(source: .trackpad, continuous: false, delta1: 1, point1: 10.0, t: 1.1)
    precondition(ScrollFlipPolicy.evaluate(weirdTrackpad, state: &state) == .passthrough, "硬件识别为触控板时必须原样放行")
  }

  /// 未知硬件归因时回退至 isContinuous，全零事件放行
  private static func testUnknownFallbackToContinuous() {
    var state = ScrollFlipPolicyState()
    let unknownTrackpad = makeEvent(source: .unknown, continuous: true, delta1: 1, point1: 10.0, t: 1.0)
    precondition(ScrollFlipPolicy.evaluate(unknownTrackpad, state: &state) == .passthrough)

    let unknownZero = makeEvent(source: .unknown, continuous: false, delta1: 0, point1: 0, t: 1.1)
    precondition(ScrollFlipPolicy.evaluate(unknownZero, state: &state) == .passthrough)

    let unknownMouse = makeEvent(source: .unknown, continuous: false, delta1: 0, fixed1: -0.5, point1: -5.0, t: 1.2)
    precondition(ScrollFlipPolicy.evaluate(unknownMouse, state: &state) == .flip, "Delta=0 但带 FixedPt/Point 的鼠标事件不能漏翻")
  }

  /// 写回顺序契约钉死：必须先 Delta 再 FixedPt 再 Point
  private static func testWriteBackOrderContract() {
    precondition(
      ScrollFlipPolicy.writeBackOrder == ["DeltaAxis", "FixedPtDeltaAxis", "PointDeltaAxis"],
      "写回字段顺序不得改动，否则破坏系统平滑/小数滚轮流"
    )
  }

  /// 连续同向快速滚动（20ms / 50ms / 200ms 间隔）绝不能误拦截
  private static func testNormalContinuousFlipNeverBlocked() {
    var state = ScrollFlipPolicyState()
    let times: [TimeInterval] = [10.00, 10.02, 10.07, 10.27, 10.30]
    for t in times {
      let ev = makeEvent(source: .mouse, delta1: -1, fixed1: -1.0, point1: -10.0, t: t)
      precondition(ScrollFlipPolicy.evaluate(ev, state: &state) == .flip)
    }
  }

  /// 向下连续滚动中 50ms 混入 1 格编码器物理回弹杂散 → 抑制，紧接着恢复同向 → 无缝继续
  private static func testBounceSuppressedAndRecovered() {
    var state = ScrollFlipPolicyState()
    precondition(ScrollFlipPolicy.evaluate(makeEvent(delta1: -1, fixed1: -1, point1: -10, t: 10.00), state: &state) == .flip)
    precondition(ScrollFlipPolicy.evaluate(makeEvent(delta1: -1, fixed1: -1, point1: -10, t: 10.05), state: &state) == .flip)

    // 50ms 后编码器回弹 1 格反向脉冲
    let bounce = makeEvent(delta1: 1, fixed1: 1, point1: 10, t: 10.10)
    precondition(ScrollFlipPolicy.evaluate(bounce, state: &state) == .suppressBounce, "85ms 内孤立单格回弹必须抑制")

    // 紧接着恢复向下滚动
    let nextForward = makeEvent(delta1: -1, fixed1: -1, point1: -10, t: 10.15)
    precondition(ScrollFlipPolicy.evaluate(nextForward, state: &state) == .flip, "回弹之后恢复同向必须无缝翻转")
  }

  /// 用户极快换向连滚 2 格：第 1 格被暂时怀疑为回弹后，第 2 格立即正常翻转放行
  private static func testFastIntentionalReversalAllowedFromSecondTick() {
    var state = ScrollFlipPolicyState()
    precondition(ScrollFlipPolicy.evaluate(makeEvent(delta1: -1, fixed1: -1, point1: -10, t: 10.00), state: &state) == .flip)
    // 第 1 格反向在 40ms 内到达，暂抑制
    precondition(ScrollFlipPolicy.evaluate(makeEvent(delta1: 1, fixed1: 1, point1: 10, t: 10.04), state: &state) == .suppressBounce)
    // 45ms 后用户连续发出第 2 格反向 → 确认有意换向，立即翻转
    precondition(ScrollFlipPolicy.evaluate(makeEvent(delta1: 1, fixed1: 1, point1: 10, t: 10.085), state: &state) == .flip)
    // 第 3 格继续翻转
    precondition(ScrollFlipPolicy.evaluate(makeEvent(delta1: 1, fixed1: 1, point1: 10, t: 10.13), state: &state) == .flip)
  }

  /// 停顿 >= 85ms 后刻意单格反向回改 → 零迟滞立即翻转
  private static func testDeliberateSlowReversalZeroLatency() {
    var state = ScrollFlipPolicyState()
    precondition(ScrollFlipPolicy.evaluate(makeEvent(delta1: -1, fixed1: -1, point1: -10, t: 10.00), state: &state) == .flip)
    let deliberateBack = makeEvent(delta1: 1, fixed1: 1, point1: 10, t: 10.10)
    precondition(ScrollFlipPolicy.evaluate(deliberateBack, state: &state) == .flip, "间隔 >= 85ms 的正常反向回改不得被吞")
  }

  /// 高速甩动产生多格（|delta1| >= 2）反向 → 不视为编码器微振，立即翻转
  private static func testHighSpeedMultiTickReversalNotSuppressed() {
    var state = ScrollFlipPolicyState()
    precondition(ScrollFlipPolicy.evaluate(makeEvent(delta1: -2, fixed1: -2, point1: -20, t: 10.00), state: &state) == .flip)
    let fastReverse = makeEvent(delta1: 3, fixed1: 3, point1: 30, t: 10.04)
    precondition(ScrollFlipPolicy.evaluate(fastReverse, state: &state) == .flip)
  }

  /// 关闭去抖逃生门时，所有反向一律原样翻转
  private static func testBounceFilterCanBeDisabled() {
    var state = ScrollFlipPolicyState()
    precondition(ScrollFlipPolicy.evaluate(makeEvent(delta1: -1, t: 10.00), bounceFilterEnabled: false, state: &state) == .flip)
    precondition(ScrollFlipPolicy.evaluate(makeEvent(delta1: 1, t: 10.03), bounceFilterEnabled: false, state: &state) == .flip)
  }

  /// 横向滚轮正常翻转，且不污染垂直轴会话历史
  private static func testHorizontalScrollAlwaysFlippedWithoutVerticalStatePollution() {
    var state = ScrollFlipPolicyState()
    precondition(ScrollFlipPolicy.evaluate(makeEvent(delta1: -1, t: 10.00), state: &state) == .flip)
    precondition(ScrollFlipPolicy.evaluate(makeEvent(delta2: 1, t: 10.02), state: &state) == .flip)
    precondition(ScrollFlipPolicy.evaluate(makeEvent(delta2: -1, t: 10.04), state: &state) == .flip)
    precondition(state.lastVerticalSign == -1)
  }
}
