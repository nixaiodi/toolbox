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
//   - 速度自适应加速（v9.1）：v9 拦截事件自产像素流后，macOS 对滚轮事件自带的
//     「滚动加速」被丢掉——快甩时内容反而比透传时走得少，且输出节奏与甩速无关。
//     现按真实事件间隔恢复加速曲线（对标 Mac Mouse Fix 的「点击频率→增速」）：
//     慢滚（间隔≥slowInterval）按慢端基准 slowEndGain 入库（v9.6：用户反馈慢滚每格
//     走得不够远，慢端一格基准 +35%）；快甩（间隔≤fastInterval）增益 maxGain；中间
//     smoothstep 平滑过渡。增益作用在入库前，排空总量分毫不差。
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

  // MARK: - 速度自适应加速（v9.1，数值契约，门禁钉死）

  /// 慢滚判定阈值（秒）：事件间隔 ≥ 此值视为慢滚/单次点击，增益取慢端基准
  /// slowEndGain（v9.6），不再额外放大。
  /// 慢滚一格约 150–400ms，120ms 以内已经是明显连续滚动。
  static let slowInterval: Double = 0.12
  /// 快甩判定阈值（秒）：事件间隔 ≤ 此值视为快速甩轮，增益达到 maxGain。
  /// 快甩时事件间隔通常 8–20ms。
  static let fastInterval: Double = 0.025
  /// 最大增益（倍）：快甩时入库量放大的上限。对标 macOS 滚轮加速在高速端的
  /// 放大倍数（约 2–3 倍），取 3.0；嫌快滚太冲调小、嫌不够再调大。
  static let maxGain: Double = 3.2
  /// 慢端基准增益（v9.6 / v9.6.1，数值契约，门禁钉死）：慢滚一格的放大倍数。
  /// macOS 官方加速在慢端已经收敛（慢滚 1 行 ≈ 11px，一格就是一格），用户反馈
  /// 「慢速档每格再走多一点」。
  /// v9.6.1 定 1.10：同轮修掉了发布层丢量（splitForPublish 残差回补），慢端本身
  /// 就回到 100%，再 +10% 正是用户要的「再高一点点」；1.35 叠在守恒修复上会变成
  /// +71%，过冲。快速段仍到 maxGain 不变。首事件/异常间隔（无间隔、NaN、负值）
  /// 同样按本基准入库：宁可给慢端的默认力度，也不放大到快端。
  static let slowEndGain: Double = 1.10
  /// 增益爬升系数（v9.3）：每个真实事件向目标增益收敛的比例（EMA）。
  /// 1.0 = 一步到顶（v9.1 的老行为）：快甩第一格就 ×3，缓冲阶跳 → 输出速度毛刺，
  /// 60Hz 下每帧步长忽大忽小 = 用户说的「快速滑动卡顿感」。取 0.35 让增益在
  /// 3–4 个事件（约 40–60ms）内平滑爬到顶，速度曲线连续。
  static let gainRise: Double = 0.45
  /// 间隔平滑系数（v9.4）：事件间隔先做 EMA（0.65 旧 + 0.35 新）再查增益曲线。
  /// 鼠标事件间隔本身抖动（8/20/9/25ms），用单次间隔算增益 → 增益逐事件抖动
  /// → 输出速度发抖；平滑后增益只随趋势变化。
  static let intervalSmoothing: Double = 0.35

  // MARK: - 大缓冲缓释（v9.3，数值契约，门禁钉死）

  /// 触发放大的缓冲量（像素）：≥ 此值开始拉长等效 τ，模拟自然惯性滑行。
  static let stretchBuffer: Double = 240
  /// 等效 τ 放大上限：0.045 × 2.2 ≈ 99ms。快甩峰值缓冲 ~900px 时首帧速度
  /// 从 20px/ms 降到 ~9px/ms，避免「一步一大跳」的顿挫（总量契约不变）。
  static let timeConstantStretchMax: Double = 2.2

  // MARK: - 状态

  /// 未送达的滚动目标（像素，正负号即方向）
  private(set) var buffer: Double = 0
  /// 上一事件方向（+1/-1/0），用于反向检测
  private var lastDirection: Double = 0
  /// 已连续无输出的秒数（用于宽限/休眠判定）
  private var idleSeconds: Double = 0
  /// 是否处于活跃滚动会话（排空后的宽限期也算；宽限结束即休眠）
  private var engaged: Bool = false
  /// 当前生效的加速增益（EMA 后的值，v9.3）：逐事件爬升，避免速度阶跳。
  /// 默认值/复位值 = 慢端基准 slowEndGain（v9.6）：慢滚一格也该拿到这一档力度。
  private(set) var currentGain: Double = ScrollSmoothingEngine.slowEndGain
  /// 平滑后的事件间隔（v9.4，EMA）：nil = 尚无样本/已因独立慢滚清空
  private var smoothedInterval: Double?
  /// 引擎产出帧的序号（诊断用）
  private(set) var frameSerial: Int64 = 0

  // MARK: - 输入（真实滚轮事件，tap 线程调用）

  /// 喂入一次真实滚轮事件的滚动量（像素，可带小数，符号即方向）。
  /// 反向输入立即清缓冲重定向。
  /// - Parameters:
  ///   - pixels: 像素量（符号即方向）
  ///   - sinceLast: 距上一次真实滚轮事件的间隔（秒）；nil（本会话首事件/异常值）
  ///     按慢滚处理，增益 slowEndGain（v9.6）。加速增益作用在入库前，缓冲总量随之放大，
  ///     但排空契约不变（消费+剩余恒等于入库总量）。
  /// - Returns: 若引擎此前处于休眠、被本次输入唤醒，返回 true。
  @discardableResult
  mutating func ingest(pixels: Double, sinceLast interval: Double? = nil) -> Bool {
    guard pixels != 0, pixels.isFinite else { return false }
    let direction = pixels > 0 ? 1.0 : -1.0
    if lastDirection != 0, direction != lastDirection {
      buffer = 0                       // 反向：旧余量立即作废，转向零迟滞
    }
    lastDirection = direction
    idleSeconds = 0
    engaged = true
    let wasAsleep = buffer.magnitude < Self.deadZone
    // 间隔先做 EMA 平滑（v9.4）：鼠标事件间隔天然抖动（8/20/9/25ms 这种），
    // 直接拿最后一段算增益 → 增益逐事件抖 → 输出速度发抖（"不够细腻"）。
    // 独立慢滚（间隔 ≥ slowInterval）不算进来，清掉平滑状态直接按慢端基准。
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
    // 增益 EMA（v9.3）：目标增益一步跳 3 倍会让缓冲阶跳 → 输出速度毛刺（卡顿感）。
    // 同一次快速滚动内逐事件爬升；间隔 ≥ slowInterval 视为新的独立滚动，
    // 增益回落到慢端基准 slowEndGain（v9.6）重新爬（单独一格慢滚绝不带着快甩的放大）。
    let target = Self.gain(forInterval: gainInterval)
    if target <= Self.slowEndGain {
      currentGain = Self.slowEndGain
    } else if interval.map({ $0 >= Self.slowInterval }) == true {
      currentGain = target
    } else {
      currentGain = min(Self.maxGain,
        currentGain + (target - currentGain) * Self.gainRise)
    }
    let gained = pixels * currentGain
    buffer = min(max(buffer + gained, -Self.bufferLimit), Self.bufferLimit)
    return wasAsleep
  }

  // MARK: - 加速曲线（v9.1；慢端基准 v9.6）

  /// 按事件间隔取加速增益：慢滚 slowEndGain → 快甩 maxGain，中间 smoothstep 平滑过渡。
  /// nil / 非有限值一律按 slowEndGain 处理（首事件、时钟异常按慢端基准，不放大到快端）。
  static func gain(forInterval interval: Double?) -> Double {
    guard let interval, interval.isFinite, interval >= 0 else { return Self.slowEndGain }
    if interval >= Self.slowInterval { return Self.slowEndGain }
    if interval <= Self.fastInterval { return Self.maxGain }
    let t = (Self.slowInterval - interval) / (Self.slowInterval - Self.fastInterval)
    let s = t * t * (3 - 2 * t)        // smoothstep：端点导数为零，过渡不突兀
    return Self.slowEndGain + (Self.maxGain - Self.slowEndGain) * s
  }

  // MARK: - 发布量拆分（v9.6.1，数值契约，门禁钉死）

  /// 把待发布量拆成「整数像素实际送出」与「亚像素残差」。
  /// CGEvent 的 PointDeltaAxis1 是整数字段：直接写带小数的量会被截断，且截断掉的部分
  /// 随发布消失 → 慢滚一格只产出几帧，累计丢掉约 20%（真机实测：10 格应 130px，
  /// 实际只滚出 ~100px，这正是用户反馈「慢的时候距离不够」的根因之一）。
  /// 处理：只送整数，余数由宿主回补进下一帧的待发布量，保证累计送出严格等于引擎
  /// 累计产出。非有限值一律按 0 处理（不得把 NaN 灌进待发布量）。
  static func splitForPublish(_ value: Double) -> (delivered: Double, residue: Double) {
    guard value.isFinite else { return (0, 0) }
    let delivered = value.rounded(.towardZero)
    return (delivered, value - delivered)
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
      currentGain = Self.slowEndGain   // 会话结束：增益复位到慢端基准（v9.6），下次从头爬
      smoothedInterval = nil           // 间隔平滑状态同样清空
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
    currentGain = Self.slowEndGain     // 复位到慢端基准（v9.6），不是 1.0
    smoothedInterval = nil
    frameSerial = 0
  }

  // MARK: - 内部

  /// 出帧：指数逼近 + 大缓冲缓释 + 排空收尾。
  private mutating func emitFrame(dt: Double) -> Double {
    // 等效 τ 随缓冲量放大（v9.3）：快甩后的大缓冲用更长的 τ 排出，速度曲线连续，
    // 不会「一步一大跳」；缓冲回落到 stretchBuffer 以下时 τ 自动收回 45ms，
    // 尾部依旧干脆。总量契约不变（消费永远等于缓冲减少量）。
    // v9.4：放大曲线改用 smoothstep，τ 在阈值处斜率连续，收尾不再出现折角。
    let stretch: Double
    if buffer.magnitude <= Self.stretchBuffer {
      stretch = 1.0
    } else {
      let t = min(1.0, (buffer.magnitude - Self.stretchBuffer) / Self.stretchBuffer)
      let s = t * t * (3 - 2 * t)
      stretch = 1.0 + (Self.timeConstantStretchMax - 1.0) * s
    }
    let approach = 1 - exp(-dt / (Self.timeConstant * stretch))
    var delta = buffer.magnitude * approach
    if delta < Self.deadZone { delta = Self.deadZone }    // 保证推进，不死等
    delta = min(delta, buffer.magnitude)
    buffer = buffer > 0 ? buffer - delta : buffer + delta
    frameSerial += 1
    return buffer >= 0 ? delta : -delta
  }
}
