// Copyright 2026 Toolbox. All rights reserved.
//
// ScrollSmoothingEngine.swift
// 滚轮平滑与两段惯性引擎（纯逻辑，门禁钉死）
//
// 结合两轮真机实证进行优化：
// 1. 两段惯性阻尼：跟手期（inputAge < 0.15s）用较小 τ（52ms）保证拨动即走、不发粘；
//    松手进入惯性期后 τ 平滑拉长至 momentumTimeConstant（105ms，大缓冲下可拉伸至
//    170ms），形成约 350–450ms 的自然阻尼滑行，消除「机械刹停」感。
// 2. 离散首格像素保底：真机抓拍发现 macOS 26+ 对离散首格有时给出 d1=±1, p1=±1.00，
//    若直接取 p1 会令首格仅剩 3.6px；pixelDelta 对离散格（lines != 0）保底 |lines|×10px。
// 3. 杂散反向挂起验证去抖：高速甩动时即使物理编码器只回弹 1 齿，系统加速也会把它
//    放大为 d1=5；因此任意幅度、间隔 < 120ms 的突现反向都先挂起冻结，由同向确认丢弃。

import Foundation

/// 滚轮平滑与惯性引擎：缓冲 + 两段指数逼近 + 杂散反向去抖
struct ScrollSmoothingEngine {

  // MARK: - 惯性与平滑参数（门禁钉死）

  /// 跟手期基准时间常数 τ（秒）：手指连续拨动时用较小 τ 保证响应干脆不粘滞
  static let timeConstant: Double = 0.052
  /// 惯性期时间常数 τ（秒）：松手超过 continuationInterval 后切换为更柔顺的阻尼衰减，
  /// 3τ ≈ 315ms 自然滑行收尾，产生类似触控板/iScroll 的惯性感
  static let momentumTimeConstant: Double = 0.105
  /// 收尾宽限（秒）：缓冲排空后保持驱动的时长，期间新输入无缝续上
  static let settleGrace: Double = 0.25
  /// 排空判定阈值（像素）：降低至 0.08 令惯性尾部收得更细腻，无突兀刹停
  static let deadZone: Double = 0.08
  /// 缓冲上限（像素）：防失控累积
  static let bufferLimit: Double = 2400

  // MARK: - 速度自适应口径补偿

  static let slowInterval: Double = 0.12
  static let fastInterval: Double = 0.025
  static let maxGain: Double = 3.20
  static let slowEndGain: Double = 3.60
  static let gainRise: Double = 0.45
  static let intervalSmoothing: Double = 0.35

  // MARK: - 杂散反向去抖（挂起-验证）

  static let reversalHoldInterval: Double = 0.12
  static let reversalWindowFactor: Double = 1.4
  static let reversalWindowMin: Double = 0.12
  static let reversalWindowMax: Double = 1.10
  static let rhythmGate: Double = 1.2

  // MARK: - 大缓冲缓释

  static let stretchBuffer: Double = 200
  static let timeConstantStretchMax: Double = 2.0

  // MARK: - 状态

  private(set) var buffer: Double = 0
  private var lastDirection: Double = 0
  private var idleSeconds: Double = 0
  private var engaged: Bool = false
  private(set) var currentGain: Double = ScrollSmoothingEngine.slowEndGain
  private var smoothedInterval: Double?
  private(set) var pendingReversal: (pixels: Double, age: Double)?
  private var rhythmEMA: Double?
  private var lastCommittedInterval: Double?
  private(set) var frameSerial: Int64 = 0

  // MARK: - 像素提取与发布拆分

  /// 提取一次滚轮事件的像素等价量；
  /// 真机抓拍实证：macOS 26.5 对离散首格经常报告 d1=±1, p1=±1.00，因此当 lines != 0
  /// 时必须以 |lines|×10.0 为下限保底，否则慢滚首格会被压成不可见的 3.6px。
  static func pixelDelta(point: Double, fixed: Double, lines: Int64) -> Double {
    var candidate: Double
    if point != 0 {
      candidate = point
    } else if fixed != 0 {
      candidate = fixed
    } else {
      candidate = Double(lines) * 10.0
    }
    if lines != 0 {
      let minMagnitude = Double(abs(lines)) * 10.0
      if abs(candidate) < minMagnitude {
        candidate = lines > 0 ? minMagnitude : -minMagnitude
      }
    }
    return candidate
  }

  /// 拆分为整数像素（CGEvent 整数字段实际发布）与亚像素残差（回补下一帧，总位移零丢失）
  static func splitForPublish(_ value: Double) -> (delivered: Double, residue: Double) {
    guard value.isFinite else { return (0, 0) }
    let delivered = value.rounded(.towardZero)
    return (delivered, value - delivered)
  }

  /// 计算指定事件间隔下的附加口径增益
  static func gain(forInterval interval: Double?) -> Double {
    guard let interval, interval.isFinite, interval > 0 else {
      return slowEndGain
    }
    if interval >= slowInterval { return slowEndGain }
    if interval <= fastInterval { return maxGain }
    let t = (slowInterval - interval) / (slowInterval - fastInterval)
    let smooth = t * t * (3 - 2 * t)
    return slowEndGain + (maxGain - slowEndGain) * smooth
  }

  // MARK: - 输入

  @discardableResult
  mutating func ingest(pixels: Double, sinceLast interval: Double? = nil) -> Bool {
    guard pixels != 0, pixels.isFinite else { return false }
    var px = pixels
    let direction = px > 0 ? 1.0 : -1.0

    // 挂起-验证去抖：无论系统加速后幅值多大，只要活跃连滚 <120ms 内突现反向一律先挂起
    if let held = pendingReversal {
      let heldDir = held.pixels > 0 ? 1.0 : -1.0
      pendingReversal = nil
      if direction == heldDir {
        px = held.pixels + pixels
      }
      // 同向到来：杂散确认丢弃，本笔照常入库
    } else if engaged, lastDirection != 0, direction != lastDirection,
              interval.map({ $0 < Self.reversalHoldInterval }) == true
    {
      pendingReversal = (px, 0)
      idleSeconds = 0
      return false
    }

    if lastDirection != 0, direction != lastDirection {
      buffer = 0
    }
    lastDirection = direction
    idleSeconds = 0
    engaged = true
    let wasAsleep = buffer.magnitude < Self.deadZone

    if let iv = interval, iv.isFinite, iv > 0 {
      let capped = min(iv, Self.rhythmGate)
      rhythmEMA = rhythmEMA.map { $0 + (capped - $0) * Self.intervalSmoothing } ?? capped
      lastCommittedInterval = capped
    }

    var gainInterval = interval
    if let raw = interval {
      if raw >= Self.slowInterval {
        smoothedInterval = nil
        gainInterval = raw
      } else if let prev = smoothedInterval {
        let smoothed = prev + (raw - prev) * Self.intervalSmoothing
        smoothedInterval = smoothed
        gainInterval = smoothed
      } else {
        smoothedInterval = raw
        gainInterval = raw
      }
    } else {
      smoothedInterval = nil
    }

    let target = Self.gain(forInterval: gainInterval)
    if interval.map({ $0 >= Self.slowInterval }) != true {
      let lo = min(Self.slowEndGain, Self.maxGain)
      let hi = max(Self.slowEndGain, Self.maxGain)
      currentGain = min(max(currentGain + (target - currentGain) * Self.gainRise, lo), hi)
    } else {
      currentGain = target
    }

    let gained = px * currentGain
    buffer = min(max(buffer + gained, -Self.bufferLimit), Self.bufferLimit)
    return wasAsleep
  }

  func reversalVerifyWindow() -> Double {
    let base = max(rhythmEMA ?? 0, lastCommittedInterval ?? 0)
    guard base > 0 else { return Self.reversalWindowMin }
    return min(max(base * Self.reversalWindowFactor, Self.reversalWindowMin), Self.reversalWindowMax)
  }

  // MARK: - 帧驱动

  /// 生成一帧输出（像素）。
  /// - Parameters:
  ///   - dt: 距上一帧时间（秒）
  ///   - inputAge: 距上一次真实输入的时间（秒，决定当前处于跟手期还是惯性滑行期）
  mutating func step(dt: Double, inputAge: Double = 0) -> Double? {
    let delta = max(0, min(dt.isFinite ? dt : 0, 0.25))

    if var held = pendingReversal {
      held.age += delta
      if held.age < reversalVerifyWindow() {
        pendingReversal = held
        return nil
      }
      pendingReversal = nil
      lastDirection = held.pixels > 0 ? 1.0 : -1.0
      buffer = min(max(held.pixels * currentGain, -Self.bufferLimit), Self.bufferLimit)
      idleSeconds = 0
      engaged = true
    }

    if buffer.magnitude >= Self.deadZone {
      idleSeconds = 0
      return emitFrame(dt: delta, inputAge: inputAge)
    }
    if buffer.magnitude > 0 {
      let tail = buffer
      buffer = 0
      frameSerial += 1
      return tail
    }
    idleSeconds += delta
    if idleSeconds >= Self.settleGrace {
      lastDirection = 0
      engaged = false
      currentGain = Self.slowEndGain
      smoothedInterval = nil
    }
    return nil
  }

  var needsDrive: Bool {
    if pendingReversal != nil { return true }
    return engaged && (buffer.magnitude > 0 || idleSeconds < Self.settleGrace)
  }

  mutating func reset() {
    buffer = 0
    lastDirection = 0
    idleSeconds = 0
    engaged = false
    currentGain = Self.slowEndGain
    smoothedInterval = nil
    pendingReversal = nil
    rhythmEMA = nil
    lastCommittedInterval = nil
    frameSerial = 0
  }

  // MARK: - 内部

  private mutating func emitFrame(dt: Double, inputAge: Double) -> Double {
    // 1. 跟手期 → 惯性滑行期 τ 平滑过渡（0.08s ~ 0.16s 之间过渡，避免切换瞬间速度突变）
    let baseTau: Double
    if inputAge <= 0.08 {
      baseTau = Self.timeConstant
    } else if inputAge >= ScrollGesturePhaseSequencer.continuationInterval {
      baseTau = Self.momentumTimeConstant
    } else {
      let t = (inputAge - 0.08) / (ScrollGesturePhaseSequencer.continuationInterval - 0.08)
      let s = t * t * (3 - 2 * t)
      baseTau = Self.timeConstant + (Self.momentumTimeConstant - Self.timeConstant) * s
    }

    // 2. 大缓冲缓释
    let stretch: Double
    if buffer.magnitude <= Self.stretchBuffer {
      stretch = 1.0
    } else {
      let t = min(1.0, (buffer.magnitude - Self.stretchBuffer) / Self.stretchBuffer)
      let s = t * t * (3 - 2 * t)
      stretch = 1.0 + (Self.timeConstantStretchMax - 1.0) * s
    }

    let effectiveTau = baseTau * stretch
    let approach = 1 - exp(-dt / effectiveTau)
    let sign: Double = buffer >= 0 ? 1.0 : -1.0
    var delta = buffer.magnitude * approach
    if delta < Self.deadZone { delta = Self.deadZone }
    delta = min(delta, buffer.magnitude)
    buffer = buffer > 0 ? buffer - delta : buffer + delta
    frameSerial += 1
    return sign * delta
  }
}
