// Copyright 2026 Toolbox. All rights reserved.
//
// ScrollGesturePhaseTests.swift
// 合成滚动手势相位门禁：钉死 Tracking / Momentum 两段相位序列契约。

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

  private static func testFirstFrameBegins() {
    var s = ScrollGesturePhaseSequencer()
    let out = s.frames(dy: 10, inputAge: 0.01, needed: true)
    precondition(out.count == 1)
    precondition(scroll(out[0]) == 1 && momentum(out[0]) == 0 && dy(out[0]) == 10)
    precondition(s.gesture == .tracking)
  }

  private static func testOngoingFramesChanged() {
    var s = ScrollGesturePhaseSequencer()
    _ = s.frames(dy: 10, inputAge: 0.01, needed: true)
    let out = s.frames(dy: 8, inputAge: 0.016, needed: true)
    precondition(out.count == 1 && scroll(out[0]) == 2)
    precondition(s.gesture == .tracking)
  }

  private static func testTrackingToMomentum() {
    var s = ScrollGesturePhaseSequencer()
    _ = s.frames(dy: 10, inputAge: 0.01, needed: true)
    let out = s.frames(
      dy: 4,
      inputAge: ScrollGesturePhaseSequencer.continuationInterval + 0.02,
      needed: true
    )
    precondition(out.count == 2)
    precondition(scroll(out[0]) == 4 && momentum(out[0]) == 0 && dy(out[0]) == 0)
    precondition(scroll(out[1]) == 0 && momentum(out[1]) == 1 && dy(out[1]) == 4)
    precondition(s.gesture == .momentum)
  }

  private static func testMomentumInterruptedByNewInput() {
    var s = ScrollGesturePhaseSequencer()
    _ = s.frames(dy: 10, inputAge: 0.01, needed: true)
    _ = s.frames(dy: 4, inputAge: 0.30, needed: true)
    let out = s.frames(dy: 6, inputAge: 0.005, needed: true)
    precondition(out.count == 2)
    precondition(scroll(out[0]) == 0 && momentum(out[0]) == 3)
    precondition(scroll(out[1]) == 1 && momentum(out[1]) == 0)
    precondition(s.gesture == .tracking)
  }

  private static func testFinishClosesTracking() {
    var s = ScrollGesturePhaseSequencer()
    _ = s.frames(dy: 10, inputAge: 0.01, needed: true)
    let out = s.frames(dy: nil, inputAge: 0.30, needed: false)
    precondition(out.count == 1)
    precondition(scroll(out[0]) == 4 && momentum(out[0]) == 0 && dy(out[0]) == 0)
    precondition(s.gesture == .idle)
  }

  private static func testFinishClosesMomentum() {
    var s = ScrollGesturePhaseSequencer()
    _ = s.frames(dy: 10, inputAge: 0.01, needed: true)
    _ = s.frames(dy: 4, inputAge: 0.30, needed: true)
    let out = s.frames(dy: nil, inputAge: 0.40, needed: false)
    precondition(out.count == 1)
    precondition(scroll(out[0]) == 0 && momentum(out[0]) == 3)
    precondition(s.gesture == .idle)
  }

  private static func testRestartAfterFinishBeginsAgain() {
    var s = ScrollGesturePhaseSequencer()
    _ = s.frames(dy: 10, inputAge: 0.01, needed: true)
    _ = s.frames(dy: nil, inputAge: 0.30, needed: false)
    let out = s.frames(dy: 7, inputAge: 0.02, needed: true)
    precondition(out.count == 1 && scroll(out[0]) == 1)
  }

  private static func testNoFrameWhenIdleAndFinished() {
    var s = ScrollGesturePhaseSequencer()
    let out = s.frames(dy: nil, inputAge: .infinity, needed: false)
    precondition(out.isEmpty)
  }

  private static func testSingleTickBeginsAndEnds() {
    var s = ScrollGesturePhaseSequencer()
    let out = s.frames(dy: 10, inputAge: 0.01, needed: false)
    precondition(out.count == 2)
    precondition(scroll(out[0]) == 1 && scroll(out[1]) == 4 && s.gesture == .idle)
  }

  private static func testReset() {
    var s = ScrollGesturePhaseSequencer()
    _ = s.frames(dy: 10, inputAge: 0.01, needed: true)
    s.reset()
    precondition(s.gesture == .idle)
    let out = s.frames(dy: 3, inputAge: 0.01, needed: true)
    precondition(out.count == 1 && scroll(out[0]) == 1)
  }
}
