// Copyright 2026 Toolbox. All rights reserved.
//
// ScrollSmoothingEngineTests.swift
// 滚轮平滑引擎门禁（SCROLL-2）：钉死引擎的数值契约。
// 1. 同向输入必须累积进缓冲；反向输入必须清空重定向（零迟滞）
// 2. 指数逼近契约：每帧消费剩余量的 1 - e^(-dt/τ)，总消费不得越过目标
// 3. 帧率无关契约：同一真实时长下，60Hz 与 120Hz 的消耗进度一致（±5%）
// 4. 排空收尾契约：小尾巴一次补完；宽限 250ms 内保持驱动，超时宣告休眠
// 5. reset 必须清空全部状态；异常 dt 必须被钳制
// 6. 帧方向契约：输出符号必须与缓冲方向一致，绝不反向输出
// 7. 加速曲线契约（v9.1）：慢滚增益 1.0、快甩 maxGain、区间中点 smoothstep(0.5)=0.5、
//    nil/异常间隔不放大；增益作用于入库且排空总量分毫不差；反向同样按增益重定向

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
    print("SCROLL_SMOOTHING_ENGINE_OK")
  }

  // 1. 同向累积
  private static func testIngestAccumulates() {
    var e = ScrollSmoothingEngine()
    e.ingest(pixels: 10)
    e.ingest(pixels: 5)
    precondition(abs(e.testBuffer - 15) < 1e-9, "同向输入必须累积：10+5=15")
  }

  // 2. 反向清零重定向
  private static func testReverseResetsImmediately() {
    var e = ScrollSmoothingEngine()
    e.ingest(pixels: 10)
    e.ingest(pixels: -3)
    precondition(abs(e.testBuffer - (-3)) < 1e-9,
      "反向输入必须清空旧余量后重定向：+10 后 -3 → buffer=-3")
  }

  // 3. 指数逼近：首帧消费比例 = 1 - e^(-dt/τ)
  private static func testExponentialApproachContract() {
    var e = ScrollSmoothingEngine()
    e.ingest(pixels: 100)
    let dt = 1.0 / 60.0
    let first = e.step(dt: dt)!
    let expected = 100 * (1 - exp(-dt / ScrollSmoothingEngine.timeConstant))
    precondition(abs(first - expected) < 0.01,
      "首帧消费量必须等于 100×(1-e^(-dt/τ))：got \(first), want \(expected)")
  }

  // 4. 不越过目标：逐帧消费总和 + 剩余 = 初始量，且永不反向
  private static func testNoOvershoot() {
    var e = ScrollSmoothingEngine()
    e.ingest(pixels: 100)
    var consumed = 0.0
    var guardFrames = 0
    while e.needsDrive, guardFrames < 600 {
      if let f = e.step(dt: 1.0 / 60.0) {
        precondition(f > 0, "正向缓冲期间不得输出负帧")
        consumed += f
        let remaining = e.testBuffer
        precondition(abs(consumed + remaining - 100) < 1e-6,
          "消费+剩余必须恒等于目标：got \(consumed + remaining)")
      }
      guardFrames += 1
    }
    precondition(abs(consumed - 100) < 0.5, "排空后总消费必须等于目标：got \(consumed)")
  }

  // 5. 帧率无关：同一真实时长，60Hz 与 120Hz 进度一致
  private static func testFrameRateIndependence() {
    func run(hz: Double) -> Double {
      var e = ScrollSmoothingEngine()
      e.ingest(pixels: 100)
      let dt = 1.0 / hz
      let frames = Int(0.135 * hz)   // 3τ
      for _ in 0..<frames { _ = e.step(dt: dt) }
      return e.testBuffer
    }
    let r60 = run(hz: 60), r120 = run(hz: 120)
    precondition(abs(r60 - r120) < 5.0,
      "3τ 后剩余量必须帧率无关（±5%）：60Hz=\(r60), 120Hz=\(r120)")
    precondition(r60 < 6, "3τ ≈ 135ms 必须走完 95%（剩余 <5px）：got \(r60)")
  }

  // 6. 小尾巴一次补完
  private static func testTailFlush() {
    var e = ScrollSmoothingEngine()
    e.ingest(pixels: 0.05)          // 低于死区
    let f = e.step(dt: 1.0 / 60.0)
    precondition(f != nil && abs(f! - 0.05) < 1e-9, "低于死区的余量必须一次补完")
    precondition(e.testBuffer == 0, "补完后缓冲必须清零")
  }

  // 7. 宽限期与休眠：排空后 250ms 内保持驱动，超时 needsDrive=false
  private static func testSettleGraceAndSleep() {
    var e = ScrollSmoothingEngine()
    e.ingest(pixels: 1)
    var t = 0.0
    let dt = 1.0 / 60.0
    while e.needsDrive, t < 2.0 {
      _ = e.step(dt: dt)
      t += dt
    }
    precondition(t >= ScrollSmoothingEngine.settleGrace - dt - 1e-9,
      "休眠前必须走完 \(ScrollSmoothingEngine.settleGrace)s 宽限：got \(t)s")
    precondition(!e.needsDrive, "宽限结束后必须宣告休眠（宿主停显示链接）")
    // 休眠后再输入：必须唤醒
    let woke = e.ingest(pixels: 5)
    precondition(woke && e.needsDrive, "休眠后新输入必须重新唤醒引擎")
  }

  // 8. reset 清空全部状态
  private static func testReset() {
    var e = ScrollSmoothingEngine()
    e.ingest(pixels: 50)
    _ = e.step(dt: 0.01)
    e.reset()
    precondition(e.testBuffer == 0 && !e.needsDrive, "reset 后必须完全休眠")
  }

  // 9. 异常 dt 钳制：单帧最多按 250ms 计算，NaN 安全
  private static func testDtClamp() {
    var e = ScrollSmoothingEngine()
    e.ingest(pixels: 100)
    let f1 = e.step(dt: 10)          // 超大 dt → 按 0.25s 算
    let capped = 100 * (1 - exp(-0.25 / ScrollSmoothingEngine.timeConstant))
    precondition(abs(f1! - min(capped, 100)) < 0.01, "超大 dt 必须钳到 250ms")
    e.reset()
    e.ingest(pixels: 100)
    let f2 = e.step(dt: .nan)
    precondition(f2 != nil && f2!.isFinite, "NaN dt 不得产生 NaN 输出")
  }

  // 10. 输出符号与缓冲方向一致
  private static func testOutputSignMatchesBuffer() {
    var e = ScrollSmoothingEngine()
    e.ingest(pixels: -40)
    var guardFrames = 0
    while e.needsDrive, guardFrames < 600 {
      if let f = e.step(dt: 1.0 / 60.0) {
        precondition(f < 0, "负向缓冲期间不得输出正帧")
      }
      guardFrames += 1
    }
  }

  // 11. 加速曲线（v9.1）：慢滚不放大、快甩到顶、中间 smoothstep、异常值不放大
  private static func testGainCurve() {
    precondition(ScrollSmoothingEngine.gain(forInterval: 5) == 1.0, "慢滚（间隔≥120ms）必须不放大")
    precondition(ScrollSmoothingEngine.gain(forInterval: 0.20) == 1.0, "0.20s 间隔必须不放大")
    precondition(ScrollSmoothingEngine.gain(forInterval: nil) == 1.0, "首事件（无间隔）不得放大")
    precondition(ScrollSmoothingEngine.gain(forInterval: .nan) == 1.0, "NaN 间隔不得放大")
    precondition(ScrollSmoothingEngine.gain(forInterval: -1) == 1.0, "负间隔不得放大")
    precondition(ScrollSmoothingEngine.gain(forInterval: 0.010) == ScrollSmoothingEngine.maxGain,
      "快甩（间隔≤25ms）必须到 maxGain")
    // 区间中点：t=0.5 → smoothstep(0.5)=0.5 → gain = 1 + (maxGain-1)*0.5
    let mid = (ScrollSmoothingEngine.slowInterval + ScrollSmoothingEngine.fastInterval) / 2
    let want = 1 + (ScrollSmoothingEngine.maxGain - 1) * 0.5
    precondition(abs(ScrollSmoothingEngine.gain(forInterval: mid) - want) < 1e-9,
      "区间中点增益必须等于 smoothstep(0.5)：got \(ScrollSmoothingEngine.gain(forInterval: mid)), want \(want)")
    // 单调：间隔越小增益越大（越快越放大）
    let a = ScrollSmoothingEngine.gain(forInterval: 0.100)
    let b = ScrollSmoothingEngine.gain(forInterval: 0.080)
    let c = ScrollSmoothingEngine.gain(forInterval: 0.060)
    precondition(a < b && b < c, "增益必须随间隔收窄单调上升：\(a) < \(b) < \(c)")
    precondition(ScrollSmoothingEngine.maxGain > 1.0, "maxGain 必须大于 1（否则加速失效）")
  }

  // 12. 增益入库 + 排空：快甩三连 10px×3 倍 = 90px，排空必须分毫不差
  private static func testGainIngestAndDrain() {
    var e = ScrollSmoothingEngine()
    e.ingest(pixels: 10, sinceLast: 0.010)
    e.ingest(pixels: 10, sinceLast: 0.010)
    e.ingest(pixels: 10, sinceLast: 0.010)
    let want = 30 * ScrollSmoothingEngine.maxGain
    precondition(abs(e.testBuffer - want) < 1e-9,
      "快甩三连必须按 \(ScrollSmoothingEngine.maxGain) 倍入库：got \(e.testBuffer), want \(want)")
    var consumed = 0.0
    var guardFrames = 0
    while e.needsDrive, guardFrames < 1200 {
      if let f = e.step(dt: 1.0 / 60.0) { consumed += f }
      guardFrames += 1
    }
    precondition(abs(consumed - want) < 0.5, "加速后的总量必须完整排空：got \(consumed), want \(want)")
  }

  // 13. 反向时同样按增益重定向（旧余量立即作废）
  private static func testReverseWithGain() {
    var e = ScrollSmoothingEngine()
    e.ingest(pixels: 10, sinceLast: 0.010)
    precondition(abs(e.testBuffer - 10 * ScrollSmoothingEngine.maxGain) < 1e-9,
      "快甩正向入库必须放大")
    e.ingest(pixels: -4, sinceLast: 0.010)
    let want = -4 * ScrollSmoothingEngine.maxGain
    precondition(abs(e.testBuffer - want) < 1e-9,
      "反向快甩必须清旧余量后按增益重定向：got \(e.testBuffer), want \(want)")
  }
}

// MARK: - 门禁专用只读口

extension ScrollSmoothingEngine {
  /// 仅测试可见：当前缓冲余量
  fileprivate var testBuffer: Double { buffer }
}
