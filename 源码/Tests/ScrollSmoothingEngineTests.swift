// Copyright 2026 Toolbox. All rights reserved.
//
// ScrollSmoothingEngineTests.swift
// 滚轮平滑与两段惯性引擎门禁：钉死数值契约、两段阻尼、真机高速回弹去抖与首格保底。

import Foundation

@main
struct ScrollSmoothingEngineTests {
  static func main() {
    testIngestAccumulates()
    testReverseResetsImmediately()
    testExponentialApproachContract()
    testNoOvershoot()
    testFrameRateIndependence()
    testTailFlush()
    testSettleGraceAndSleep()
    testReset()
    testDtClamp()
    testOutputSignMatchesBuffer()
    testGainCurve()
    testGainIngestAndDrain()
    testReverseWithGain()
    testGainRampsGradually()
    testSlowClickDoesNotInheritFastGain()
    testStretchReducesPeakVelocity()
    testStretchKeepsTotalExact()
    testIntervalSmoothingDampsJitter()
    testPublishSplitConservesTotal()
    testStrayReversalDropped()
    testDoubleReversalCommitsMerged()
    testRhythmReversalImmediate()
    testHoldTimeoutCommits()
    testHoldKeepsDriveAlive()
    testResetClearsHold()
    testWindowFollowsRegimeSwitch()
    testHighSpeedAcceleratedBounceDropped()
    testDiscreteFirstTickPixelFloor()
    testTwoStageMomentumDamping()
    print("SCROLL_SMOOTHING_ENGINE_OK")
  }

  private static func testIngestAccumulates() {
    var e = ScrollSmoothingEngine()
    let slow = ScrollSmoothingEngine.slowEndGain
    e.ingest(pixels: 10)
    e.ingest(pixels: 5)
    precondition(abs(e.testBuffer - 15 * slow) < 1e-9)
  }

  private static func testReverseResetsImmediately() {
    var e = ScrollSmoothingEngine()
    let slow = ScrollSmoothingEngine.slowEndGain
    e.ingest(pixels: 10)
    e.ingest(pixels: -3)
    precondition(abs(e.testBuffer - (-3 * slow)) < 1e-9)
  }

  private static func testExponentialApproachContract() {
    var e = ScrollSmoothingEngine()
    // 40 * 3.6 = 144 <= stretchBuffer(200)，纯跟手基准 τ
    e.ingest(pixels: 40)
    let dt = 1.0 / 60.0
    let first = e.step(dt: dt, inputAge: 0.01)!
    let target = 40 * ScrollSmoothingEngine.slowEndGain
    let expected = target * (1 - exp(-dt / ScrollSmoothingEngine.timeConstant))
    precondition(abs(first - expected) < 0.01, "got \(first), want \(expected)")
  }

  private static func testNoOvershoot() {
    var e = ScrollSmoothingEngine()
    e.ingest(pixels: 100)
    var consumed = 0.0
    var guardFrames = 0
    while e.needsDrive, guardFrames < 800 {
      if let f = e.step(dt: 1.0 / 60.0, inputAge: 0.01) {
        precondition(f > 0, "正向缓冲期间不得输出负帧")
        consumed += f
        precondition(abs(consumed + e.testBuffer - 100 * ScrollSmoothingEngine.slowEndGain) < 1e-6)
      }
      guardFrames += 1
    }
    precondition(abs(consumed - 100 * ScrollSmoothingEngine.slowEndGain) < 0.5)
  }

  private static func testFrameRateIndependence() {
    func run(hz: Double) -> Double {
      var e = ScrollSmoothingEngine()
      e.ingest(pixels: 40)
      let dt = 1.0 / hz
      let frames = Int(3.0 * ScrollSmoothingEngine.timeConstant * hz)
      for _ in 0..<frames { _ = e.step(dt: dt, inputAge: 0.01) }
      return e.testBuffer
    }
    let r60 = run(hz: 60), r120 = run(hz: 120)
    precondition(abs(r60 - r120) < 5.0, "60Hz=\(r60), 120Hz=\(r120)")
    precondition(r60 < 40 * ScrollSmoothingEngine.slowEndGain * 0.08)
  }

  private static func testTailFlush() {
    var e = ScrollSmoothingEngine()
    e.ingest(pixels: 0.02)   // × 3.6 = 0.072 < deadZone(0.08)
    let f = e.step(dt: 1.0 / 60.0)
    let tail = 0.02 * ScrollSmoothingEngine.slowEndGain
    precondition(f != nil && abs(f! - tail) < 1e-9)
    precondition(e.testBuffer == 0)
  }

  private static func testSettleGraceAndSleep() {
    var e = ScrollSmoothingEngine()
    e.ingest(pixels: 1)
    var t = 0.0
    let dt = 1.0 / 60.0
    while e.needsDrive, t < 3.0 {
      _ = e.step(dt: dt, inputAge: t)
      t += dt
    }
    precondition(t >= ScrollSmoothingEngine.settleGrace - dt - 1e-9)
    precondition(!e.needsDrive)
    let woke = e.ingest(pixels: 5)
    precondition(woke && e.needsDrive)
  }

  private static func testReset() {
    var e = ScrollSmoothingEngine()
    e.ingest(pixels: 50)
    _ = e.step(dt: 0.01)
    e.reset()
    precondition(e.testBuffer == 0 && !e.needsDrive)
  }

  private static func testDtClamp() {
    var e = ScrollSmoothingEngine()
    e.ingest(pixels: 40)
    let f1 = e.step(dt: 10, inputAge: 0.01)
    let total = 40 * ScrollSmoothingEngine.slowEndGain
    let capped = total * (1 - exp(-0.25 / ScrollSmoothingEngine.timeConstant))
    precondition(abs(f1! - min(capped, total)) < 0.01)
    e.reset()
    e.ingest(pixels: 100)
    let f2 = e.step(dt: .nan)
    precondition(f2 != nil && f2!.isFinite)
  }

  private static func testOutputSignMatchesBuffer() {
    var e = ScrollSmoothingEngine()
    e.ingest(pixels: -40)
    var guardFrames = 0
    while e.needsDrive, guardFrames < 800 {
      if let f = e.step(dt: 1.0 / 60.0) {
        precondition(f < 0, "负向缓冲期间不得输出正帧")
      }
      guardFrames += 1
    }
  }

  private static func testGainCurve() {
    let slow = ScrollSmoothingEngine.slowEndGain
    precondition(ScrollSmoothingEngine.gain(forInterval: 5) == slow)
    precondition(ScrollSmoothingEngine.gain(forInterval: 0.20) == slow)
    precondition(ScrollSmoothingEngine.gain(forInterval: nil) == slow)
    precondition(ScrollSmoothingEngine.gain(forInterval: .nan) == slow)
    precondition(ScrollSmoothingEngine.gain(forInterval: -1) == slow)
    precondition(ScrollSmoothingEngine.gain(forInterval: 0.010) == ScrollSmoothingEngine.maxGain)
    let mid = (ScrollSmoothingEngine.slowInterval + ScrollSmoothingEngine.fastInterval) / 2
    let want = ScrollSmoothingEngine.slowEndGain
      + (ScrollSmoothingEngine.maxGain - ScrollSmoothingEngine.slowEndGain) * 0.5
    precondition(abs(ScrollSmoothingEngine.gain(forInterval: mid) - want) < 1e-9)
    let a = ScrollSmoothingEngine.gain(forInterval: 0.100)
    let b = ScrollSmoothingEngine.gain(forInterval: 0.080)
    let c = ScrollSmoothingEngine.gain(forInterval: 0.060)
    precondition(a > b && b > c)
    precondition(ScrollSmoothingEngine.slowEndGain > ScrollSmoothingEngine.maxGain)
  }

  private static func testGainIngestAndDrain() {
    var e = ScrollSmoothingEngine()
    var expectedSum = 0.0
    var g = ScrollSmoothingEngine.slowEndGain
    for _ in 0..<3 {
      g = g + (ScrollSmoothingEngine.maxGain - g) * ScrollSmoothingEngine.gainRise
      expectedSum += 10 * g
    }
    e.ingest(pixels: 10, sinceLast: 0.010)
    e.ingest(pixels: 10, sinceLast: 0.010)
    e.ingest(pixels: 10, sinceLast: 0.010)
    precondition(abs(e.testBuffer - expectedSum) < 1e-9)
    var consumed = 0.0
    var guardFrames = 0
    while e.needsDrive, guardFrames < 1200 {
      if let f = e.step(dt: 1.0 / 60.0) { consumed += f }
      guardFrames += 1
    }
    precondition(abs(consumed - expectedSum) < 0.5)
  }

  private static func testReverseWithGain() {
    var e = ScrollSmoothingEngine()
    let g1 = ScrollSmoothingEngine.slowEndGain
      + (ScrollSmoothingEngine.maxGain - ScrollSmoothingEngine.slowEndGain) * ScrollSmoothingEngine.gainRise
    e.ingest(pixels: 10, sinceLast: 0.010)
    precondition(abs(e.testBuffer - 10 * g1) < 1e-9)
    e.ingest(pixels: -4, sinceLast: 0.010)
    precondition(e.testPending == -4 && abs(e.testBuffer - 10 * g1) < 1e-9)
    let g2 = g1 + (ScrollSmoothingEngine.maxGain - g1) * ScrollSmoothingEngine.gainRise
    e.ingest(pixels: -4, sinceLast: 0.010)
    let want = -8 * g2
    precondition(e.testPending == nil && abs(e.testBuffer - want) < 1e-9)
  }

  private static func testGainRampsGradually() {
    var e = ScrollSmoothingEngine()
    var last = e.currentGain
    precondition(last == ScrollSmoothingEngine.slowEndGain)
    for _ in 0..<6 {
      e.ingest(pixels: 10, sinceLast: 0.010)
      let now = e.currentGain
      precondition(now <= last + 1e-9)
      precondition(now >= ScrollSmoothingEngine.maxGain - 1e-9)
      last = now
    }
    precondition(abs(last - ScrollSmoothingEngine.maxGain) < 0.05)
  }

  private static func testSlowClickDoesNotInheritFastGain() {
    var e = ScrollSmoothingEngine()
    for _ in 0..<5 { e.ingest(pixels: 10, sinceLast: 0.010) }
    let before = e.testBuffer
    e.ingest(pixels: 10, sinceLast: ScrollSmoothingEngine.slowInterval + 0.05)
    precondition(e.currentGain == ScrollSmoothingEngine.slowEndGain)
    precondition(abs(e.testBuffer - (before + 10 * ScrollSmoothingEngine.slowEndGain)) < 1e-9)
  }

  private static func testStretchReducesPeakVelocity() {
    var e = ScrollSmoothingEngine()
    e.ingest(pixels: 900, sinceLast: 0.010)
    let buffer0 = e.testBuffer
    precondition(buffer0 > ScrollSmoothingEngine.stretchBuffer * 2)
    let dt = 1.0 / 60.0
    let first = e.step(dt: dt, inputAge: 0.01)!
    let fixedTauFirst = buffer0 * (1 - exp(-dt / ScrollSmoothingEngine.timeConstant))
    precondition(first < fixedTauFirst * 0.7)

    var small = ScrollSmoothingEngine()
    small.ingest(pixels: ScrollSmoothingEngine.stretchBuffer / ScrollSmoothingEngine.slowEndGain)
    let bufferSmall = small.testBuffer
    let want = bufferSmall * (1 - exp(-dt / ScrollSmoothingEngine.timeConstant))
    let got = small.step(dt: dt, inputAge: 0.01)!
    precondition(abs(got - want) < 0.01)
  }

  private static func testStretchKeepsTotalExact() {
    func drain(hz: Double, seconds: Double) -> (consumed: Double, remaining: Double) {
      var e = ScrollSmoothingEngine()
      e.ingest(pixels: 900, sinceLast: 0.010)
      let dt = 1.0 / hz
      var consumed = 0.0
      let frames = Int(seconds * hz)
      for _ in 0..<frames {
        if let f = e.step(dt: dt, inputAge: 0.01) { consumed += f }
      }
      return (consumed, e.testBuffer)
    }
    let r60 = drain(hz: 60, seconds: 0.30)
    let r120 = drain(hz: 120, seconds: 0.30)
    precondition(abs(r60.remaining - r120.remaining) < max(5.0, r60.remaining * 0.05))

    var e = ScrollSmoothingEngine()
    e.ingest(pixels: 900, sinceLast: 0.010)
    let total = e.testBuffer
    var consumed = 0.0
    var frames = 0
    while e.needsDrive, frames < 2000 {
      if let f = e.step(dt: 1.0 / 60.0, inputAge: 0.01) { consumed += f }
      frames += 1
    }
    precondition(abs(consumed - total) < 0.5)
  }

  private static func testIntervalSmoothingDampsJitter() {
    var e = ScrollSmoothingEngine()
    let intervals = [0.020, 0.060, 0.020, 0.060]
    var gains: [Double] = []
    for iv in intervals {
      e.ingest(pixels: 10, sinceLast: iv)
      gains.append(e.currentGain)
    }
    for i in 1..<gains.count {
      precondition(gains[i] <= gains[i - 1] + 1e-9)
    }
    precondition(abs(gains.last! - ScrollSmoothingEngine.maxGain) < 0.15)
    precondition(gains.allSatisfy { $0 >= ScrollSmoothingEngine.maxGain && $0 <= ScrollSmoothingEngine.slowEndGain })
  }

  private static func testPublishSplitConservesTotal() {
    let inputs: [Double] = [1.7, 2.3, 0.4, 3.9, 0.15, 5.05, -2.65, -0.8, 12.34, 0.06]
    var pending = 0.0
    var sent = 0.0
    for v in inputs {
      pending += v
      let (delivered, residue) = ScrollSmoothingEngine.splitForPublish(pending)
      sent += delivered
      pending = residue
      precondition(abs(pending) < 1 && delivered == delivered.rounded(.towardZero))
    }
    let input = inputs.reduce(0, +)
    precondition(abs(sent + pending - input) < 1e-9)
    let nan = ScrollSmoothingEngine.splitForPublish(.nan)
    precondition(nan.delivered == 0 && nan.residue == 0)
  }

  private static func testStrayReversalDropped() {
    var e = ScrollSmoothingEngine()
    let slow = ScrollSmoothingEngine.slowEndGain
    e.ingest(pixels: 10)
    e.ingest(pixels: 10, sinceLast: 0.5)
    e.ingest(pixels: 10, sinceLast: 0.5)
    precondition(abs(e.reversalVerifyWindow() - 0.70) < 1e-9)
    let woke = e.ingest(pixels: -10, sinceLast: 0.04)
    precondition(!woke && e.testPending == -10)
    for _ in 0..<10 {
      precondition(e.step(dt: 0.05) == nil)
    }
    precondition(e.needsDrive)
    e.ingest(pixels: 10, sinceLast: 0.46)
    precondition(e.testPending == nil && abs(e.testBuffer - 40 * slow) < 1e-9)
    var consumed = 0.0
    var frames = 0
    while e.needsDrive, frames < 2000 {
      if let f = e.step(dt: 1.0 / 60.0) {
        precondition(f > 0)
        consumed += f
      }
      frames += 1
    }
    precondition(abs(consumed - 40 * slow) < 0.5)
  }

  private static func testDoubleReversalCommitsMerged() {
    var e = ScrollSmoothingEngine()
    e.ingest(pixels: 10, sinceLast: 0.010)
    e.ingest(pixels: -4, sinceLast: 0.010)
    e.ingest(pixels: -6, sinceLast: 0.010)
    precondition(e.testPending == nil && e.testBuffer < 0)
  }

  private static func testRhythmReversalImmediate() {
    var e = ScrollSmoothingEngine()
    e.ingest(pixels: 10)
    e.ingest(pixels: -10, sinceLast: 0.30)
    precondition(e.testPending == nil)
    precondition(abs(e.testBuffer + 10 * ScrollSmoothingEngine.slowEndGain) < 1e-9)
  }

  private static func testHoldTimeoutCommits() {
    var e = ScrollSmoothingEngine()
    e.ingest(pixels: 10, sinceLast: 0.010)
    e.ingest(pixels: -10, sinceLast: 0.03)
    precondition(e.step(dt: 0.05) == nil)
    let f = e.step(dt: 0.08)
    precondition(f != nil && f! < 0 && e.testPending == nil && e.testBuffer < 0)
  }

  private static func testHoldKeepsDriveAlive() {
    var e = ScrollSmoothingEngine()
    e.ingest(pixels: 2, sinceLast: 0.05)
    var frames = 0
    while e.testBuffer > 0, frames < 300 { _ = e.step(dt: 1.0 / 60.0); frames += 1 }
    precondition(e.testBuffer == 0)
    e.ingest(pixels: -10, sinceLast: 0.04)
    precondition(e.testPending == -10 && e.needsDrive)
    e.ingest(pixels: 10, sinceLast: 0.40)
    precondition(e.testPending == nil && e.testBuffer > 0)
  }

  private static func testResetClearsHold() {
    var e = ScrollSmoothingEngine()
    e.ingest(pixels: 10, sinceLast: 0.01)
    e.ingest(pixels: -10, sinceLast: 0.01)
    e.reset()
    precondition(e.testPending == nil && e.testBuffer == 0 && !e.needsDrive)
  }

  private static func testWindowFollowsRegimeSwitch() {
    var e = ScrollSmoothingEngine()
    e.ingest(pixels: 10, sinceLast: 0.25)
    e.ingest(pixels: 10, sinceLast: 0.25)
    e.ingest(pixels: 10, sinceLast: 0.60)
    let w = e.reversalVerifyWindow()
    precondition(abs(w - 0.84) < 1e-9)
    e.ingest(pixels: -10, sinceLast: 0.05)
    for _ in 0..<12 {
      precondition(e.step(dt: 0.05) == nil)
    }
    e.ingest(pixels: 10, sinceLast: 0.60)
    precondition(e.testPending == nil && e.testBuffer > 0)
  }

  /// 真机实测回归（2026-12-07 日志 #909->#910(d1=5,p1=59,dt=7ms)->#911）：
  /// 高速甩动时系统把单齿物理回弹放大成 59px 反向事件，挂起-验证去抖必须在窗内拦截并在下笔同向到来时丢弃
  private static func testHighSpeedAcceleratedBounceDropped() {
    var e = ScrollSmoothingEngine()
    e.ingest(pixels: 13, sinceLast: 0.020)    // #908 (翻转为正)
    e.ingest(pixels: 52, sinceLast: 0.009)    // #909 (翻转为正)
    let woke = e.ingest(pixels: -59, sinceLast: 0.007)  // #910 高速加速后回弹
    precondition(!woke && e.testPending == -59, "高速放大回弹必须挂起冻结")
    precondition(e.step(dt: 0.016, inputAge: 0.016) == nil, "挂起期绝不输出反向帧")
    e.ingest(pixels: 47, sinceLast: 0.027)    // #911 27ms后恢复同向
    precondition(e.testPending == nil && e.testBuffer > 0, "同向恢复后必须丢弃整个59px杂散并保持原向")
  }

  /// 真机实测回归：macOS 26.5 对离散首格报 d1=±1, p1=±1.00，pixelDelta 必须保底 ±10px/格
  private static func testDiscreteFirstTickPixelFloor() {
    precondition(ScrollSmoothingEngine.pixelDelta(point: 1.0, fixed: 0.1, lines: 1) == 10.0)
    precondition(ScrollSmoothingEngine.pixelDelta(point: -1.0, fixed: -0.1, lines: -1) == -10.0)
    precondition(ScrollSmoothingEngine.pixelDelta(point: 83.0, fixed: 8.203, lines: 8) == 83.0)
    precondition(ScrollSmoothingEngine.pixelDelta(point: 3.5, fixed: 0.35, lines: 0) == 3.5)
  }

  /// 两段惯性阻尼契约：松手后惯性阶段（inputAge >= continuationInterval）单帧衰减比跟手阶段更柔和
  private static func testTwoStageMomentumDamping() {
    var tracking = ScrollSmoothingEngine()
    tracking.ingest(pixels: 40)
    let trackStep = tracking.step(dt: 1.0 / 60.0, inputAge: 0.02)!

    var momentum = ScrollSmoothingEngine()
    momentum.ingest(pixels: 40)
    let momentumStep = momentum.step(dt: 1.0 / 60.0, inputAge: 0.25)!

    precondition(momentumStep < trackStep, "惯性阶段单帧消费须低于跟手阶段以形成柔和滑行尾巴")
  }
}

extension ScrollSmoothingEngine {
  fileprivate var testBuffer: Double { buffer }
  fileprivate var testPending: Double? { pendingReversal?.pixels }
}
