// Copyright 2026 Toolbox. All rights reserved.
//
// ScrollGesturePhaseTests.swift
// 合成滚动手势相位门禁（SCROLL-2 v9.2）：钉死相位序列契约。
// 1. 手势首帧必须是 1（开始），后续帧是 2（进行中），末帧必须是 4（结束）
// 2. 输入停止超过 continuationInterval 后必须从跟随转惯性（4 结束 + 1 惯性开始）
// 3. 惯性期间来新输入必须收惯性（3）再开新手势（1）
// 4. 引擎收尾时必须把手势收干净（跟随发 4 / 惯性发 3），不得留下未结束的手势
// 5. 收尾后再来输入必须重新以 1 开头（不得沿用旧相位）
// 6. 无补帧量时不得凭空产生位移事件；空闲态收尾不得产生任何事件

import Foundation

@main
struct ScrollGesturePhaseTests {
  static func main() {
    testFirstFrameBegins()
    testOngoingFramesChanged()
    testTrackingToMomentum()
    testMomentumInterruptedByNewInput()
    testFinishClosesTracking()
    testFinishClosesMomentum()
    testRestartAfterFinishBeginsAgain()
    testNoFrameWhenIdleAndFinished()
    testSingleTickBeginsAndEnds()
    testReset()
    print("SCROLL_GESTURE_PHASE_OK")
  }

  // 工具：断言相位值
  private static func scroll(_ f: ScrollGesturePhaseSequencer.Frame) -> Double {
    switch f {
    case let .frame(_, s, _): return s
    case let .phase(s, _): return s
    }
  }
  private static func momentum(_ f: ScrollGesturePhaseSequencer.Frame) -> Double {
    switch f {
    case let .frame(_, _, m): return m
    case let .phase(_, m): return m
    }
  }
  private static func dy(_ f: ScrollGesturePhaseSequencer.Frame) -> Double {
    switch f {
    case let .frame(d, _, _): return d
    case .phase: return 0
    }
  }

  // 1. 首帧：idle → began
  private static func testFirstFrameBegins() {
    var s = ScrollGesturePhaseSequencer()
    let out = s.frames(dy: 10, inputAge: 0.01, needed: true)
    precondition(out.count == 1, "首帧只应产出一帧事件：got \(out.count)")
    precondition(scroll(out[0]) == 1, "手势首帧必须是 1（began）")
    precondition(momentum(out[0]) == 0, "跟随阶段不设惯性相位")
    precondition(dy(out[0]) == 10, "首帧必须携带滚动量")
    precondition(s.gesture == .tracking, "首帧后必须进入 tracking")
  }

  // 2. 手势延续：仍是 changed，不得重复 began
  private static func testOngoingFramesChanged() {
    var s = ScrollGesturePhaseSequencer()
    _ = s.frames(dy: 10, inputAge: 0.01, needed: true)
    let out = s.frames(dy: 8, inputAge: 0.016, needed: true)
    precondition(out.count == 1 && scroll(out[0]) == 2, "同手势后续帧必须是 2（changed）")
    precondition(s.gesture == .tracking, "延续中阶段不变")
  }

  // 3. 输入停止：先 4（结束跟随）再 1（惯性开始）
  private static func testTrackingToMomentum() {
    var s = ScrollGesturePhaseSequencer()
    _ = s.frames(dy: 10, inputAge: 0.01, needed: true)
    let out = s.frames(dy: 4, inputAge: ScrollGesturePhaseSequencer.continuationInterval + 0.02, needed: true)
    precondition(out.count == 2, "转惯性必须产出「结束跟随 + 惯性首帧」两帧：got \(out.count)")
    precondition(scroll(out[0]) == 4 && momentum(out[0]) == 0 && dy(out[0]) == 0,
      "第一帧必须是零位移的 4（跟随结束），应用据此释放弹性回弹")
    precondition(scroll(out[1]) == 0 && momentum(out[1]) == 1 && dy(out[1]) == 4,
      "第二帧必须是 1（惯性开始）并携带滚动量")
    precondition(s.gesture == .momentum, "之后进入 momentum")
  }

  // 4. 惯性进行中 + 新输入：先 3（结束惯性）再 1（新手势）
  private static func testMomentumInterruptedByNewInput() {
    var s = ScrollGesturePhaseSequencer()
    _ = s.frames(dy: 10, inputAge: 0.01, needed: true)
    _ = s.frames(dy: 4, inputAge: 0.30, needed: true)          // 转入惯性
    let out = s.frames(dy: 6, inputAge: 0.005, needed: true)   // 用户又滚了
    precondition(out.count == 2, "打断惯性必须产出两帧：got \(out.count)")
    precondition(scroll(out[0]) == 0 && momentum(out[0]) == 3, "先结束惯性（3）")
    precondition(scroll(out[1]) == 1 && momentum(out[1]) == 0, "再开新手势（1）")
    precondition(s.gesture == .tracking, "打断后回到 tracking")
  }

  // 5. 收尾：跟踪中收尾必须补 4
  private static func testFinishClosesTracking() {
    var s = ScrollGesturePhaseSequencer()
    _ = s.frames(dy: 10, inputAge: 0.01, needed: true)
    let out = s.frames(dy: nil, inputAge: 0.30, needed: false)
    precondition(out.count == 1, "收尾只产出一帧相位标记：got \(out.count)")
    precondition(scroll(out[0]) == 4 && momentum(out[0]) == 0 && dy(out[0]) == 0,
      "跟踪中收尾必须发零位移的 4（跟随结束）")
    precondition(s.gesture == .idle, "收尾后必须回到 idle")
  }

  // 6. 收尾：惯性中收尾必须补 3
  private static func testFinishClosesMomentum() {
    var s = ScrollGesturePhaseSequencer()
    _ = s.frames(dy: 10, inputAge: 0.01, needed: true)
    _ = s.frames(dy: 4, inputAge: 0.30, needed: true)
    let out = s.frames(dy: nil, inputAge: 0.40, needed: false)
    precondition(out.count == 1, "收尾只产出一帧：got \(out.count)")
    precondition(scroll(out[0]) == 0 && momentum(out[0]) == 3, "惯性中收尾必须发 3（惯性结束）")
    precondition(s.gesture == .idle, "收尾后必须回到 idle")
  }

  // 7. 收尾后重新开始：必须重新以 1 开头
  private static func testRestartAfterFinishBeginsAgain() {
    var s = ScrollGesturePhaseSequencer()
    _ = s.frames(dy: 10, inputAge: 0.01, needed: true)
    _ = s.frames(dy: nil, inputAge: 0.30, needed: false)
    let out = s.frames(dy: 7, inputAge: 0.02, needed: true)
    precondition(out.count == 1 && scroll(out[0]) == 1, "新手势必须重新以 1（began）开头")
  }

  // 8. 空闲且无补帧量：不得凭空产事件
  private static func testNoFrameWhenIdleAndFinished() {
    var s = ScrollGesturePhaseSequencer()
    let out = s.frames(dy: nil, inputAge: .infinity, needed: false)
    precondition(out.isEmpty, "空闲 + 无补帧 + 收尾不得产出任何事件")
  }

  // 9. 单格拉满：同一次调用里 began + ended 都要发出（手感不能留悬空手势）
  private static func testSingleTickBeginsAndEnds() {
    var s = ScrollGesturePhaseSequencer()
    let out = s.frames(dy: 10, inputAge: 0.01, needed: false)
    precondition(out.count == 2, "首帧即收尾必须产出两帧：got \(out.count)")
    precondition(scroll(out[0]) == 1, "先开始")
    precondition(scroll(out[1]) == 4, "再结束")
    precondition(s.gesture == .idle, "收干净后回到 idle")
  }

  // 10. reset：任何阶段都能清空
  private static func testReset() {
    var s = ScrollGesturePhaseSequencer()
    _ = s.frames(dy: 10, inputAge: 0.01, needed: true)
    s.reset()
    precondition(s.gesture == .idle, "reset 必须回到 idle")
    let out = s.frames(dy: 3, inputAge: 0.01, needed: true)
    precondition(out.count == 1 && scroll(out[0]) == 1, "reset 后首帧必须重新以 1 开头")
  }
}
