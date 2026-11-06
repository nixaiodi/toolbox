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
// 7. 口径补偿曲线契约（v9.1 起源 / v9.7 定标）：慢滚/首事件/异常间隔增益 = 慢端保底
//    slowEndGain（3.60；2026-11-06 真机双探针标定：Safari 原生一格 ≈41px ÷ 原始
//    p1 ≈11px ≈ 3.7，门禁钉死保底一格 = 11×slowEndGain ∈ [36,45]px）、快甩 =
//    maxGain（3.2，v9.4 真机验收手感锁定）、曲线随间隔收窄单调下降、区间中点落在
//    smoothstep(0.5)=0.5 处；增益作用于入库且排空总量分毫不差；反向同样按增益重定向
// 8. 增益收敛与大缓冲缓释契约（v9.3 / v9.7）：增益从 slowEndGain 逐事件 EMA 收敛
//    （快甩单调降向 maxGain 且不越界）、独立慢滚一步回慢端保底（不继承快甩低档）；
//    大缓冲时等效 τ 拉长（峰值速度下降）、总量仍精确排空、帧率无关性不因缓释而破坏
// 9. 间隔平滑契约（v9.4 / v9.7）：事件间隔抖动（20ms/60ms 交替）时增益仍须单调收敛
//    到目标档，不得随单次间隔上下跳（那是用户感知的「速度发颤」）
// 10. 杂散反向去抖契约（v9.8，真机注入复现钉死）：活跃会话中快速到达（<120ms）的
//     反向必须挂起并冻结输出；验证窗（max(rhythmEMA, 最近间隔)×1.4，夹
//     [120,900]ms，取 max 消除节奏突变时 EMA 滞后）内同向到达 = 杂散丢弃（全程
//     零反向帧、总量守恒不含杂散量）；第二个反向到达 = 有意反向，合并立即提交
//     （快甩反向「立刻跟手」）；超时 = 按单格回改照发（绝不吞输入）；按用户节奏
//     到达的反向（≥120ms）仍立即提交（零迟滞契约原样保留）；挂起期间 needsDrive
//     恒 true（驱动不得停走导致挂起搁浅）；reset 清空挂起量与节奏估计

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
    print("SCROLL_SMOOTHING_ENGINE_OK")
  }

  // 1. 同向累积
  private static func testIngestAccumulates() {
    var e = ScrollSmoothingEngine()
    let slow = ScrollSmoothingEngine.slowEndGain   // v9.6：无间隔也按慢端基准入库
    e.ingest(pixels: 10)
    e.ingest(pixels: 5)
    precondition(abs(e.testBuffer - 15 * slow) < 1e-9,
      "同向输入必须累积：10+5=15 × slowEndGain（v9.6）= \(15 * slow)")
  }

  // 2. 反向清零重定向
  private static func testReverseResetsImmediately() {
    var e = ScrollSmoothingEngine()
    let slow = ScrollSmoothingEngine.slowEndGain
    e.ingest(pixels: 10)
    e.ingest(pixels: -3)
    precondition(abs(e.testBuffer - (-3 * slow)) < 1e-9,
      "反向输入必须清空旧余量后重定向：+10 后 -3 → buffer=-3×slowEndGain（v9.6）")
  }

  // 3. 指数逼近：首帧消费比例 = 1 - e^(-dt/τ)
  private static func testExponentialApproachContract() {
    var e = ScrollSmoothingEngine()
    // v9.7：50 × slowEndGain(3.60) = 180 ≤ stretchBuffer(240)，保证不触发缓释，纯指数逼近
    e.ingest(pixels: 50)
    let dt = 1.0 / 60.0
    let first = e.step(dt: dt)!
    let target = 50 * ScrollSmoothingEngine.slowEndGain   // v9.7：慢端保底入库
    let expected = target * (1 - exp(-dt / ScrollSmoothingEngine.timeConstant))
    precondition(abs(first - expected) < 0.01,
      "首帧消费量必须等于 入库量×(1-e^(-dt/τ))：got \(first), want \(expected)")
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
        precondition(abs(consumed + remaining - 100 * ScrollSmoothingEngine.slowEndGain) < 1e-6,
          "消费+剩余必须恒等于入库量：got \(consumed + remaining)")
      }
      guardFrames += 1
    }
    precondition(abs(consumed - 100 * ScrollSmoothingEngine.slowEndGain) < 0.5,
      "排空后总消费必须等于入库量：got \(consumed)")
  }

  // 5. 帧率无关：同一真实时长，60Hz 与 120Hz 进度一致
  private static func testFrameRateIndependence() {
    func run(hz: Double) -> Double {
      var e = ScrollSmoothingEngine()
      e.ingest(pixels: 50)   // v9.7：50×3.6=180 ≤ stretchBuffer，不触发缓释
      let dt = 1.0 / hz
      let frames = Int(0.135 * hz)   // 3τ
      for _ in 0..<frames { _ = e.step(dt: dt) }
      return e.testBuffer
    }
    let r60 = run(hz: 60), r120 = run(hz: 120)
    precondition(abs(r60 - r120) < 5.0,
      "3τ 后剩余量必须帧率无关（±5%）：60Hz=\(r60), 120Hz=\(r120)")
    precondition(r60 < 9 * ScrollSmoothingEngine.slowEndGain,
      "3τ ≈ 135ms 必须走完 95%（v9.7 入库量 180px，剩余 ≈9px < 32.4px）：got \(r60)")
  }

  // 6. 小尾巴一次补完
  private static func testTailFlush() {
    var e = ScrollSmoothingEngine()
    e.ingest(pixels: 0.02)          // ×slowEndGain(3.6)=0.072 仍低于死区 0.1（v9.7）
    let f = e.step(dt: 1.0 / 60.0)
    let tail = 0.02 * ScrollSmoothingEngine.slowEndGain   // v9.7：入库量含慢端保底
    precondition(f != nil && abs(f! - tail) < 1e-9,
      "低于死区的余量必须一次补完：got \(f!), want \(tail)")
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
    e.ingest(pixels: 40)             // v9.7：40×3.6=144 ≤ stretchBuffer，不触发缓释
    let f1 = e.step(dt: 10)          // 超大 dt → 按 0.25s 算
    let total = 40 * ScrollSmoothingEngine.slowEndGain
    let capped = total * (1 - exp(-0.25 / ScrollSmoothingEngine.timeConstant))
    precondition(abs(f1! - min(capped, total)) < 0.01, "超大 dt 必须钳到 250ms")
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

  // 11. 口径补偿曲线（v9.7）：慢滚/首事件/异常值按保底档、快甩按低档、中间递减 smoothstep
  private static func testGainCurve() {
    let slow = ScrollSmoothingEngine.slowEndGain
    precondition(ScrollSmoothingEngine.gain(forInterval: 5) == slow,
      "慢滚（间隔≥120ms）必须按慢端保底 slowEndGain（v9.7 最低档）")
    precondition(ScrollSmoothingEngine.gain(forInterval: 0.20) == slow, "0.20s 间隔必须按慢端保底")
    precondition(ScrollSmoothingEngine.gain(forInterval: nil) == slow,
      "首事件（无间隔）按慢端保底入库（v9.7）")
    precondition(ScrollSmoothingEngine.gain(forInterval: .nan) == slow, "NaN 间隔按慢端保底")
    precondition(ScrollSmoothingEngine.gain(forInterval: -1) == slow, "负间隔按慢端保底")
    precondition(ScrollSmoothingEngine.gain(forInterval: 0.010) == ScrollSmoothingEngine.maxGain,
      "快甩（间隔≤25ms）必须落到快端低档 maxGain（v9.4 真机验收手感，锁定）")
    // 区间中点：t=0.5 → smoothstep(0.5)=0.5 → gain = slow + (maxGain-slow)*0.5
    let mid = (ScrollSmoothingEngine.slowInterval + ScrollSmoothingEngine.fastInterval) / 2
    let want = ScrollSmoothingEngine.slowEndGain
      + (ScrollSmoothingEngine.maxGain - ScrollSmoothingEngine.slowEndGain) * 0.5
    precondition(abs(ScrollSmoothingEngine.gain(forInterval: mid) - want) < 1e-9,
      "区间中点增益必须落在 smoothstep(0.5)：got \(ScrollSmoothingEngine.gain(forInterval: mid)), want \(want)")
    // 单调下降（v9.7）：间隔越小（滚得越快）附加增益越低——系统官方加速已随事件带入
    let a = ScrollSmoothingEngine.gain(forInterval: 0.100)
    let b = ScrollSmoothingEngine.gain(forInterval: 0.080)
    let c = ScrollSmoothingEngine.gain(forInterval: 0.060)
    precondition(a > b && b > c, "增益必须随间隔收窄单调下降：\(a) > \(b) > \(c)")
    precondition(ScrollSmoothingEngine.slowEndGain > ScrollSmoothingEngine.maxGain,
      "慢端保底必须高于快端低档（官方加速在快端接管更多，附加层少补）")
    // 定标锚（2026-11-06 真机双探针实测，决策记录同日）：小米鼠标慢滚一格原始
    // p1≈11px；Safari 原生一格实测 ≈41px（离散行事件被应用按「行」放大），合成连续
    // 事件被按像素 1:1 消费 ⇒ 最低档保底一格 = 11×slowEndGain 必须对齐原生口径
    let perNotch = 11.0 * slow
    precondition(perNotch >= 36 && perNotch <= 45,
      "慢端保底一格位移必须落在原生口径 [36,45]px：got \(perNotch)")
  }

  // 12. 增益入库 + 排空：快甩连击按 EMA 逐级放大，排空必须分毫不差
  private static func testGainIngestAndDrain() {
    var e = ScrollSmoothingEngine()
    // EMA 期望序列：g1 = 1+(max-1)*rise，之后 g_{n+1} = g_n + (max-g_n)*rise
    var expectedSum = 0.0
    var g = ScrollSmoothingEngine.slowEndGain   // v9.6：从慢端基准起爬
    for _ in 0..<3 {
      g = g + (ScrollSmoothingEngine.maxGain - g) * ScrollSmoothingEngine.gainRise
      expectedSum += 10 * g
    }
    e.ingest(pixels: 10, sinceLast: 0.010)
    e.ingest(pixels: 10, sinceLast: 0.010)
    e.ingest(pixels: 10, sinceLast: 0.010)
    precondition(abs(e.testBuffer - expectedSum) < 1e-9,
      "快甩连击必须按增益 EMA 入库：got \(e.testBuffer), want \(expectedSum)")
    var consumed = 0.0
    var guardFrames = 0
    while e.needsDrive, guardFrames < 1200 {
      if let f = e.step(dt: 1.0 / 60.0) { consumed += f }
      guardFrames += 1
    }
    precondition(abs(consumed - expectedSum) < 0.5,
      "加速后的总量必须完整排空：got \(consumed), want \(expectedSum)")
  }

  // 13. 快甩反向（v9.8 去抖）：快速到达的反向先挂起不动缓冲，第二个反向合并按增益提交
  private static func testReverseWithGain() {
    var e = ScrollSmoothingEngine()
    let g1 = ScrollSmoothingEngine.slowEndGain
      + (ScrollSmoothingEngine.maxGain - ScrollSmoothingEngine.slowEndGain) * ScrollSmoothingEngine.gainRise
    e.ingest(pixels: 10, sinceLast: 0.010)
    precondition(abs(e.testBuffer - 10 * g1) < 1e-9,
      "快甩正向入库必须放大：got \(e.testBuffer)")
    // 第一个反向（间隔 10ms < reversalHoldInterval）：疑似杂散 → 挂起，缓冲分毫不动
    e.ingest(pixels: -4, sinceLast: 0.010)
    precondition(e.testPending == -4 && abs(e.testBuffer - 10 * g1) < 1e-9,
      "快速到达的反向必须先挂起（缓冲不变）：got buffer=\(e.testBuffer), pending=\(String(describing: e.testPending))")
    // 第二个反向：有意反向 → 旧余量清零，合并 -8 按 EMA 后增益入库
    let g2 = g1 + (ScrollSmoothingEngine.maxGain - g1) * ScrollSmoothingEngine.gainRise
    e.ingest(pixels: -4, sinceLast: 0.010)
    let want = -8 * g2
    precondition(e.testPending == nil && abs(e.testBuffer - want) < 1e-9,
      "有意反向必须清旧余量后合并提交：got \(e.testBuffer), want \(want)")
  }

  // 14. 快甩增益必须逐事件 EMA 收敛到快端低档，且任何时候不得越界（v9.7 向下收敛）
  private static func testGainRampsGradually() {
    var e = ScrollSmoothingEngine()
    var last = e.currentGain
    precondition(last == ScrollSmoothingEngine.slowEndGain,
      "初始增益必须是慢端保底 slowEndGain（v9.7）")
    for _ in 0..<6 {
      e.ingest(pixels: 10, sinceLast: 0.010)
      let now = e.currentGain
      precondition(now <= last + 1e-9, "快甩增益必须单调向下收敛：\(last) → \(now)")
      precondition(now >= ScrollSmoothingEngine.maxGain - 1e-9, "增益不得低于快端低档 maxGain")
      last = now
    }
    precondition(abs(last - ScrollSmoothingEngine.maxGain) < 0.05,
      "连续快甩 6 个事件后增益必须贴近快端低档：got \(last)")
  }

  // 15. 独立慢滚不得继承前一次快甩的低档（增益立即回慢端保底，v9.7）
  private static func testSlowClickDoesNotInheritFastGain() {
    var e = ScrollSmoothingEngine()
    for _ in 0..<5 { e.ingest(pixels: 10, sinceLast: 0.010) }
    precondition(e.currentGain > 2.5, "前置条件：快甩后增益已爬高")
    let before = e.testBuffer
    e.ingest(pixels: 10, sinceLast: ScrollSmoothingEngine.slowInterval + 0.05)
    precondition(e.currentGain == ScrollSmoothingEngine.slowEndGain,
      "独立慢滚必须把增益一步复位到慢端保底 slowEndGain（v9.7）：got \(e.currentGain)")
    precondition(abs(e.testBuffer - (before + 10 * ScrollSmoothingEngine.slowEndGain)) < 1e-9,
      "独立慢滚一格入库 10px × slowEndGain（不继承快甩放大，也不低于慢端基准）")
  }

  // 16. 大缓冲缓释：首帧速度必须明显低于固定 τ，小缓冲不受影响
  private static func testStretchReducesPeakVelocity() {
    var e = ScrollSmoothingEngine()
    e.ingest(pixels: 900, sinceLast: 0.010)
    let buffer0 = e.testBuffer
    precondition(buffer0 > ScrollSmoothingEngine.stretchBuffer * 2,
      "前置条件：快甩后缓冲必须远超缓释阈值")
    let dt = 1.0 / 60.0
    let first = e.step(dt: dt)!
    let fixedTauFirst = buffer0 * (1 - exp(-dt / ScrollSmoothingEngine.timeConstant))
    precondition(first < fixedTauFirst * 0.7,
      "大缓冲首帧速度必须明显下降（缓释生效）：got \(first), 固定τ would be \(fixedTauFirst)")

    // 小缓冲（≤ 阈值）必须仍然走基准 τ，慢滚手感不变
    var small = ScrollSmoothingEngine()
    // v9.6：入库量 = pixels × slowEndGain，这里反除，让缓冲恰好落在阈值上（不触发缓释）
    small.ingest(pixels: ScrollSmoothingEngine.stretchBuffer / ScrollSmoothingEngine.slowEndGain)
    let bufferSmall = small.testBuffer
    let want = bufferSmall * (1 - exp(-dt / ScrollSmoothingEngine.timeConstant))
    let got = small.step(dt: dt)!
    precondition(abs(got - want) < 0.01,
      "缓冲未超阈值时不得拉长 τ：got \(got), want \(want)")
  }

  // 17. 缓释不得破坏总量精确性，也不得破坏帧率无关性
  private static func testStretchKeepsTotalExact() {
    func drain(hz: Double, seconds: Double) -> (consumed: Double, remaining: Double) {
      var e = ScrollSmoothingEngine()
      e.ingest(pixels: 900, sinceLast: 0.010)
      let dt = 1.0 / hz
      var consumed = 0.0
      let frames = Int(seconds * hz)
      for _ in 0..<frames {
        if let f = e.step(dt: dt) { consumed += f }
      }
      return (consumed, e.testBuffer)
    }
    let r60 = drain(hz: 60, seconds: 0.30)
    let r120 = drain(hz: 120, seconds: 0.30)
    precondition(abs(r60.remaining - r120.remaining) < max(5.0, r60.remaining * 0.05),
      "缓释状态下 60/120Hz 的进度必须一致：60Hz 剩 \(r60.remaining), 120Hz 剩 \(r120.remaining)")

    // 完整排空：总量必须分毫不差
    var e = ScrollSmoothingEngine()
    e.ingest(pixels: 900, sinceLast: 0.010)
    let total = e.testBuffer
    var consumed = 0.0
    var frames = 0
    while e.needsDrive, frames < 2000 {
      if let f = e.step(dt: 1.0 / 60.0) { consumed += f }
      frames += 1
    }
    precondition(abs(consumed - total) < 0.5,
      "缓释后总量必须精确排空：got \(consumed), want \(total)")
  }

  // 18. 间隔抖动下增益必须单调收敛：20ms/60ms 交替时不得随单次间隔上下跳
  private static func testIntervalSmoothingDampsJitter() {
    var e = ScrollSmoothingEngine()
    let intervals = [0.020, 0.060, 0.020, 0.060]
    var gains: [Double] = []
    for iv in intervals {
      e.ingest(pixels: 10, sinceLast: iv)
      gains.append(e.currentGain)
    }
    for i in 1..<gains.count {
      precondition(gains[i] <= gains[i-1] + 1e-9,
        "间隔抖动时增益不得上下跳（v9.7 快端为低档，须单调向下收敛）：\(gains)")
    }
    precondition(abs(gains.last! - ScrollSmoothingEngine.maxGain) < 0.15,
      "抖动间隔下增益仍须收敛到快端低档附近：got \(gains.last!)")
    precondition(gains.allSatisfy { $0 >= ScrollSmoothingEngine.maxGain && $0 <= ScrollSmoothingEngine.slowEndGain },
      "增益任何时候不得越过两端档位")

    // 对照：若不做间隔平滑（直接用原始间隔查表），同样输入会让增益逐事件起伏
    var rawGains: [Double] = []
    for iv in intervals {
      rawGains.append(ScrollSmoothingEngine.gain(forInterval: iv))
    }
    precondition(rawGains.max()! - rawGains.min()! > 0.05,
      "对照组前提：原始间隔查表本身有明显起伏（说明平滑确实在起作用）")
  }

  // 19. 发布拆分契约（v9.6.1）：整数像素送出 + 亚像素残差回补，累计严格守恒。
  //     CGEvent 的 PointDelta 是整数字段，不拆分会把每帧小数截断丢掉（慢滚一格 ~20%）。
  static func testPublishSplitConservesTotal() {
    let inputs: [Double] = [1.7, 2.3, 0.4, 3.9, 0.15, 5.05, -2.65, -0.8, 12.34, 0.06]
    var pending = 0.0
    var sent = 0.0
    for v in inputs {
      pending += v
      let (delivered, residue) = ScrollSmoothingEngine.splitForPublish(pending)
      sent += delivered
      pending = residue
      precondition(abs(pending) < 1, "残差必须恒小于 1px：got \(pending)")
      precondition(delivered == delivered.rounded(.towardZero), "送出量必须是整数像素")
    }
    let input = inputs.reduce(0, +)
    precondition(abs(sent + pending - input) < 1e-9,
      "拆分后累计送出 + 残差必须等于输入总量：got \(sent + pending), want \(input)")
    // 非有限值不得进入待发布量
    let nan = ScrollSmoothingEngine.splitForPublish(.nan)
    precondition(nan.delivered == 0 && nan.residue == 0, "NaN 必须按 0 处理")
    let inf = ScrollSmoothingEngine.splitForPublish(.infinity)
    precondition(inf.delivered == 0 && inf.residue == 0, "∞ 必须按 0 处理")
  }

  // 20. 杂散去抖全链路（v9.8）：慢节奏流中单个快速反向 = 挂起 → 同向确认 → 丢弃，
  //     全程零反向帧、总量守恒不含杂散量；验证窗随节奏自适应（0.5s 节奏 → 0.65s 窗）
  private static func testStrayReversalDropped() {
    var e = ScrollSmoothingEngine()
    let slow = ScrollSmoothingEngine.slowEndGain
    e.ingest(pixels: 10)                     // 首事件（nil 间隔）：慢端保底入库
    e.ingest(pixels: 10, sinceLast: 0.5)     // 慢节奏同向：rhythmEMA = 0.5
    e.ingest(pixels: 10, sinceLast: 0.5)
    precondition(abs(e.testBuffer - 30 * slow) < 1e-9, "前置：三格同向按慢端保底入库")
    precondition(abs(e.reversalVerifyWindow() - 0.70) < 1e-9,
      "验证窗必须随节奏自适应（0.5×1.4=0.70s）：got \(e.reversalVerifyWindow())")
    // 杂散：40ms 快速到达的反向 → 挂起（返回 false ≠ 拒绝——宿主仍吞原始事件）
    let woke = e.ingest(pixels: -10, sinceLast: 0.04)
    precondition(!woke && e.testPending == -10 && abs(e.testBuffer - 30 * slow) < 1e-9,
      "杂散必须被挂起：缓冲不变、pending=\(String(describing: e.testPending))")
    // 验证窗内（0.5s < 0.70s 窗）：输出冻结，一帧都不发
    for i in 0..<10 {
      precondition(e.step(dt: 0.05) == nil, "挂起期间必须冻结输出（第 \(i) 帧）")
    }
    precondition(e.needsDrive, "挂起期间 needsDrive 必须为 true（驱动不得停走）")
    // 同向按节奏到达 → 杂散确认，挂起量整体丢弃
    e.ingest(pixels: 10, sinceLast: 0.46)
    precondition(e.testPending == nil, "同向确认后必须清空挂起")
    precondition(abs(e.testBuffer - 40 * slow) < 1e-9,
      "丢弃杂散后同向事件必须正常入库：want \(40 * slow), got \(e.testBuffer)")
    // 完整排空：永不出现反向帧，总量 = 40×slow（杂散贡献为零）
    var consumed = 0.0
    var frames = 0
    while e.needsDrive, frames < 2000 {
      if let f = e.step(dt: 1.0 / 60.0) {
        precondition(f > 0, "全程不得出现反向帧：got \(f)")
        consumed += f
      }
      frames += 1
    }
    precondition(abs(consumed - 40 * slow) < 0.5,
      "总量守恒不得包含杂散量：got \(consumed), want \(40 * slow)")
  }

  // 21. 第二个反向 = 有意反向：挂起量与本笔合并、立即提交（延迟 ≈ 一个事件间隔）
  private static func testDoubleReversalCommitsMerged() {
    var e = ScrollSmoothingEngine()
    e.ingest(pixels: 10, sinceLast: 0.010)
    e.ingest(pixels: -4, sinceLast: 0.010)              // 挂起
    precondition(e.testPending == -4)
    e.ingest(pixels: -6, sinceLast: 0.010)              // 又一反向 → 立即提交
    precondition(e.testPending == nil, "第二个反向必须立即提交（不再等待）")
    let g1 = ScrollSmoothingEngine.slowEndGain
      + (ScrollSmoothingEngine.maxGain - ScrollSmoothingEngine.slowEndGain) * ScrollSmoothingEngine.gainRise
    let g2 = g1 + (ScrollSmoothingEngine.maxGain - g1) * ScrollSmoothingEngine.gainRise
    precondition(abs(e.testBuffer - (-10 * g2)) < 1e-9,
      "合并提交量 = (挂起-4 + 本笔-6) × EMA 后增益，旧正向余量清零：got \(e.testBuffer)")
  }

  // 22. 按用户节奏到达的反向（≥ reversalHoldInterval）必须立即提交——零迟滞契约原样保留
  private static func testRhythmReversalImmediate() {
    var e = ScrollSmoothingEngine()
    e.ingest(pixels: 10)                                // buffer = 10×slow
    e.ingest(pixels: -10, sinceLast: 0.30)              // 节奏反向：不得挂起
    precondition(e.testPending == nil, "按节奏到达的反向不得挂起（慢滚单格回改零迟滞）")
    precondition(abs(e.testBuffer + 10 * ScrollSmoothingEngine.slowEndGain) < 1e-9,
      "节奏反向必须清旧余量并按慢端保底立即重定向：got \(e.testBuffer)")
  }

  // 23. 验证窗超时 = 单格回改：照发（绝不吞用户输入），提交当帧即输出新方向
  private static func testHoldTimeoutCommits() {
    var e = ScrollSmoothingEngine()
    e.ingest(pixels: 10, sinceLast: 0.010)              // rhythmEMA=0.01 → 窗取下限 0.12
    precondition(abs(e.reversalVerifyWindow() - ScrollSmoothingEngine.reversalWindowMin) < 1e-9,
      "快甩节奏下验证窗必须取下限")
    e.ingest(pixels: -10, sinceLast: 0.03)              // 挂起
    precondition(e.step(dt: 0.05) == nil, "窗内必须冻结输出")
    let f = e.step(dt: 0.08)                            // age 0.13 ≥ 0.12 → 超时提交并出帧
    precondition(f != nil && f! < 0,
      "超时后必须按单格回改提交并立即输出新方向：got \(String(describing: f))")
    precondition(e.testPending == nil && e.testBuffer < 0, "提交后缓冲必须为新方向")
  }

  // 24. 宽限期（缓冲已空）中的杂散同样挂起；needsDrive 保驱动不搁浅；丢弃后无缝续上
  private static func testHoldKeepsDriveAlive() {
    var e = ScrollSmoothingEngine()
    e.ingest(pixels: 2, sinceLast: 0.05)
    var frames = 0
    while e.testBuffer > 0, frames < 200 { _ = e.step(dt: 1.0 / 60.0); frames += 1 }
    precondition(e.testBuffer == 0, "前置：缓冲已排空（仍在宽限期内）")
    e.ingest(pixels: -10, sinceLast: 0.04)              // 宽限期杂散
    precondition(e.testPending == -10 && e.needsDrive,
      "挂起期间（缓冲为空也一样）needsDrive 必须为 true——驱动一停挂起量就搁浅")
    e.ingest(pixels: 10, sinceLast: 0.40)               // 同向确认 → 丢弃 + 无缝续上
    precondition(e.testPending == nil && e.testBuffer > 0, "丢弃后同向事件必须正常入库")
  }

  // 25. reset 必须清空挂起杂散与节奏估计
  private static func testResetClearsHold() {
    var e = ScrollSmoothingEngine()
    e.ingest(pixels: 10, sinceLast: 0.01)
    e.ingest(pixels: -10, sinceLast: 0.01)              // 挂起
    precondition(e.testPending != nil)
    e.reset()
    precondition(e.testPending == nil && e.testBuffer == 0 && !e.needsDrive,
      "reset 后必须完全休眠（含挂起量与节奏）")
  }

  // 26. 节奏快→慢突变：验证窗必须立即跟上最近间隔（max 消除 EMA 滞后）——
  //     慢速回弹的同向确认按新节奏到达，窗盖不住它杂散就会超时提交漏网
  //     （v9.8 首轮真机复现 s3 实测：EMA 滞后窗 0.35s < 确认 0.55s → 2/3 杂散漏网）
  private static func testWindowFollowsRegimeSwitch() {
    var e = ScrollSmoothingEngine()
    e.ingest(pixels: 10, sinceLast: 0.25)               // 快节奏建立 EMA
    e.ingest(pixels: 10, sinceLast: 0.25)
    e.ingest(pixels: 10, sinceLast: 0.60)               // 节奏突变到慢滚
    let w = e.reversalVerifyWindow()
    precondition(abs(w - 0.84) < 1e-9,
      "窗必须按最近间隔 0.60×1.4=0.84，不被 EMA 滞后拖小：got \(w)")
    e.ingest(pixels: -10, sinceLast: 0.05)              // 回弹 → 挂起
    precondition(e.testPending == -10)
    for i in 0..<12 {
      precondition(e.step(dt: 0.05) == nil, "0.60s < 0.84s 窗：仍须冻结（帧 \(i)）")
    }
    e.ingest(pixels: 10, sinceLast: 0.60)               // 新节奏确认 → 丢弃
    precondition(e.testPending == nil && e.testBuffer > 0,
      "慢节奏回弹必须在窗内被丢弃（零反向像素）")
  }

}

// MARK: - 门禁专用只读口

extension ScrollSmoothingEngine {
  /// 仅测试可见：当前缓冲余量
  fileprivate var testBuffer: Double { buffer }
  /// 仅测试可见：挂起中的杂散量（v9.8）
  fileprivate var testPending: Double? { pendingReversal?.pixels }
}
