// Copyright 2026 Toolbox. All rights reserved.
//
// ScrollSmoothingEngine.swift
// 滚轮平滑引擎（纯逻辑，SCROLL-2）：对标 Mos ScrollPoster / Mac Mouse Fix。
// 滚轮的离散行数不再直接写回，而是积分成连续滚动目标（buffer），
// 由宿主的显示链接（CVDisplayLink，仅滚动期间运行）按屏幕刷新节拍
// 逐帧逼近目标并产出补帧量，宿主把每帧量作为连续滚动事件发布。
//
// 低功耗（对齐 R1 红线）：
//   - 引擎本身没有 Timer/线程/Run Loop，也没有常驻状态机；驱动者永远是
//     宿主的显示链接回调，而显示链接只在滚动期间 Start，缓冲排空后 Stop。
//     不滚动时：零 CPU、零唤醒、零内存增长（tap 本身是被动端口）。
//   - 这与宪法允许的「交互期轮询」（拖拽 30ms / hover 100ms）同级：
//     平滑帧生成只存在于「正在滚动」这个交互期内。
//
// 手感设计（时间基，帧率无关，ProMotion 120Hz 与 60Hz 手感一致）：
//   - 指数逼近：每帧消费剩余量的 1 - e^(-dt/τ)，τ=45ms → 约 135ms 走完 95%，
//     快速连滚时缓冲持续补充不丢内容，慢滚单格也丝滑走完。
//   - 反向零迟滞：反向输入立即清空缓冲重定向，绝不带旧方向余量输出。
//   - 排空收尾：缓冲见底后先发完小尾巴，再给 250ms 宽限（期间再来输入
//     无缝续上），超时宣告休眠 → 宿主停显示链接。
//
// 纯逻辑无副作用：宿主串行调用（tap 线程 ingest、显示链接线程 step 需各自
// 持锁后调用），门禁 ScrollSmoothingEngineTests 钉死全部数值契约。

import Foundation

/// 滚轮平滑引擎：缓冲 + 指数逼近 + 收尾宽限。
struct ScrollSmoothingEngine {

  // MARK: - 可调参数（数值契约，门禁钉死）

  /// 时间常数 τ（秒）：每帧消费剩余量的 1 - e^(-dt/τ)。
  /// 3τ ≈ 135ms 走完 95%，是「跟手但不生硬」的常用区间。
  static let timeConstant: Double = 0.045
  /// 收尾宽限（秒）：缓冲排空后保持驱动的时长，期间新输入无缝续上。
  static let settleGrace: Double = 0.25
  /// 排空判定阈值（像素）：剩余量低于此值视为已到目标。
  static let deadZone: Double = 0.1
  /// 缓冲上限（像素）：防失控输入无限累积。快速连滚单事件可达 100+px，
  /// 上限 2000px 约等于 20 格刻度，正常操作不可能触顶。
  static let bufferLimit: Double = 2000

  // MARK: - 状态

  /// 未送达的滚动目标（像素，正负号即方向）
  private(set) var buffer: Double = 0
  /// 上一事件方向（+1/-1/0），用于反向检测
  private var lastDirection: Double = 0
  /// 已连续无输出的秒数（用于宽限/休眠判定）
  private var idleSeconds: Double = 0
  /// 是否处于活跃滚动会话（排空后的宽限期也算；宽限结束即休眠）
  private var engaged: Bool = false
  /// 引擎产出帧的序号（诊断用）
  private(set) var frameSerial: Int64 = 0

  // MARK: - 输入（真实滚轮事件，tap 线程调用）

  /// 喂入一次真实滚轮事件的滚动量（像素，可带小数，符号即方向）。
  /// 反向输入立即清缓冲重定向。
  /// - Returns: 若引擎此前处于休眠、被本次输入唤醒，返回 true。
  @discardableResult
  mutating func ingest(pixels: Double) -> Bool {
    guard pixels != 0, pixels.isFinite else { return false }
    let direction = pixels > 0 ? 1.0 : -1.0
    if lastDirection != 0, direction != lastDirection {
      buffer = 0                       // 反向：旧余量立即作废，转向零迟滞
    }
    lastDirection = direction
    idleSeconds = 0
    engaged = true
    let wasAsleep = buffer.magnitude < Self.deadZone
    buffer = min(max(buffer + pixels, -Self.bufferLimit), Self.bufferLimit)
    return wasAsleep
  }

  // MARK: - 帧驱动（显示链接回调线程调用）

  /// 生成一帧输出（像素）。返回 nil 表示本帧无输出。
  /// - Parameter dt: 距上一帧的时间（秒）。
  mutating func step(dt: Double) -> Double? {
    let delta = max(0, min(dt.isFinite ? dt : 0, 0.25))   // 卡顿保护：单帧最多 250ms

    if buffer.magnitude >= Self.deadZone {
      idleSeconds = 0
      return emitFrame(dt: delta)
    }
    // 余量不足一帧：一次性补完小尾巴（保持总量精确），随后进入宽限期
    if buffer.magnitude > 0 {
      let tail = buffer
      buffer = 0
      frameSerial += 1
      return tail
    }
    // 已排空：宽限期内静默驱动（新输入无需重启），超时宣告休眠
    idleSeconds += delta
    if idleSeconds >= Self.settleGrace {
      lastDirection = 0
      engaged = false
    }
    return nil
  }

  /// 引擎是否仍需显示链接驱动（有余量，或尚在宽限期）。
  /// 宿主以此决定 Stop 时机：false 即停表归零功耗，滚轮事件再来自动重启。
  var needsDrive: Bool {
    engaged && (buffer.magnitude > 0 || idleSeconds < Self.settleGrace)
  }

  /// 外部要求立即中止（开关关闭/睡眠/触控板接管）：清空全部状态。
  mutating func reset() {
    buffer = 0
    lastDirection = 0
    idleSeconds = 0
    engaged = false
    frameSerial = 0
  }

  // MARK: - 内部

  /// 出帧：指数逼近 + 排空收尾。
  private mutating func emitFrame(dt: Double) -> Double {
    let approach = 1 - exp(-dt / Self.timeConstant)
    var delta = buffer.magnitude * approach
    if delta < Self.deadZone { delta = Self.deadZone }    // 保证推进，不死等
    delta = min(delta, buffer.magnitude)
    buffer = buffer > 0 ? buffer - delta : buffer + delta
    frameSerial += 1
    return buffer >= 0 ? delta : -delta
  }
}
