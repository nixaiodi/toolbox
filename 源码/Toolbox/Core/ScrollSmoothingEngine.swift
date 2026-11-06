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
//   - 口径补偿增益（v9.1 起源 / v9.7 定标）：v9 拦截事件自产像素流后，应用改为
//     按像素 1:1 消费合成连续事件；而原生离散行事件（isContinuous=0）进应用是按
//     「行」解释再放大的——Safari/WebKit 实测一格 ≈41px（≈3 行），原始事件 p1 只有
//     ≈11px。附加增益层补的正是这个「应用解释口径差」：真实事件间隔喂进引擎，
//     慢滚（间隔≥slowInterval）取慢端保底 slowEndGain=3.6（一格 ≈40px，对齐原生
//     口径，即「最低档保底速度」）；快甩（间隔≤fastInterval）取 maxGain=3.2（v9.4
//     真机验收手感，锁定不动）；中间 smoothstep 单调下降——系统官方加速已随事件
//     带入（快甩时 delta1 从 1 跳到 7–9 档），越到快端附加层要补的越少。
//     增益作用在入库前，排空总量分毫不差。
//   - 反向零迟滞（按节奏）＋杂散去抖（v9.8）：按用户节奏到达的反向（间隔 ≥120ms）
//     立即清空缓冲重定向，绝不带旧方向余量输出；活跃会话中快速到达（<120ms）的
//     单个反向 = 疑似编码器杂散，挂起冻结输出等验证——同向到达即丢弃（零反向
//     像素），又一反向即合并提交（延迟 ≈ 一个事件间隔），超时按单格回改发布。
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
  /// 快端附加增益（倍，v9.7 语义：曲线低端，不再是「最大」）：快甩间隔 ≤25ms 时的
  /// 放大倍数。真实快甩事件已带系统官方加速（delta1 从 1 跳到 7–9 档、p1 78–92px），
  /// 附加层只补「应用把行事件按 ~3 行解释」的口径差；3.2 ≈ Safari 原生快端口径的
  /// 81%，是 v9.4 起真机验收通过的手感，锁定不再上调。自 v9.7 起 slowEndGain(3.6)
  /// > maxGain(3.2)：增益曲线从慢端保底向快端单调下降（越快官方加速接管越多）。
  static let maxGain: Double = 3.2
  /// 慢端保底增益（v9.7，数值契约，门禁钉死）：最低档一格的放大倍数，也是
  /// 首事件/异常间隔（无间隔、NaN、负值）的默认档——最低档必须保底可见位移。
  /// 定标依据（2026-11-06 真机双探针实测，见当日决策记录）：
  ///   · 原始事件慢滚一格 p1 ≈ 11px（小米智能鼠标，与 11-03 实测一致）；
  ///   · Safari/WebKit 对原生离散一格的实际位移 ≈ 41px（≈3 行）⇒ 口径比 ≈ 3.7；
  ///   · 合成连续事件被应用按像素 1:1 消费（Safari 实测严格 1:1，无放大无丢失）。
  /// 旧值 1.10 定标自「原生慢端 ≈ 11px」的错误假设（v9.6 决策记录），慢滚只有
  /// 12px/格 ≈ Safari 原生的 1/3.4——用户报「非常慢地滚，屏幕内容几乎不会动」的
  /// 根因。取 3.60：一格 = 11×3.6 ≈ 40px ≈ 原生口径（门禁钉死 ∈ [36,45]px）。
  /// 已知取舍：纯 Cocoa 口径应用（NSScrollView，原生仅 ≈10px/格）慢端会快于原生，
  /// 主流浏览/阅读场景优先；快端不受影响（maxGain 未动）。
  static let slowEndGain: Double = 3.60
  /// 增益爬升系数（v9.3）：每个真实事件向目标增益收敛的比例（EMA）。
  /// 1.0 = 一步到顶（v9.1 的老行为）：快甩第一格就 ×3，缓冲阶跳 → 输出速度毛刺，
  /// 60Hz 下每帧步长忽大忽小 = 用户说的「快速滑动卡顿感」。取 0.35 让增益在
  /// 3–4 个事件（约 40–60ms）内平滑爬到顶，速度曲线连续。
  static let gainRise: Double = 0.45
  /// 间隔平滑系数（v9.4）：事件间隔先做 EMA（0.65 旧 + 0.35 新）再查增益曲线。
  /// 鼠标事件间隔本身抖动（8/20/9/25ms），用单次间隔算增益 → 增益逐事件抖动
  /// → 输出速度发抖；平滑后增益只随趋势变化。
  static let intervalSmoothing: Double = 0.35

  // MARK: - 杂散反向去抖（v9.8，数值契约，门禁钉死）
  //
  // 真机注入复现（2026-11-06）：连续滚动流中混入单个反向杂散事件（编码器档位
  // 回弹 / 自由滚轮停转微振，幅度≈1格、距上一事件 20–100ms）时，旧「反向零迟滞」
  // 立即清缓冲换向 → 应用收到 26–40px 反向位移（Cocoa 与 Safari 双口径下注入的
  // 杂散与实测反向跳 1:1 对应），且前向未发布内容同时被清零。而相位编排、驱动
  // 停走重启、慢速不匀节奏三个对照组均零反向，已排除。
  //
  // 去抖模型（挂起-验证；回弹与「单格回改」在流内不可区分，用到达节奏分离）：
  //   · 反向且到达很快（间隔 < reversalHoldInterval）且会话活跃 ⇒ 疑似杂散：
  //     挂起并冻结输出（step 返回 nil——内容短暂停而不是反向跳）；
  //   · 验证窗 = max(rhythmEMA, 最近一次已提交间隔) × reversalWindowFactor（夹在
  //     [min,max]；取 max 消除节奏快→慢突变时的 EMA 滞后）：
  //       同向事件到达   ⇒ 杂散确认，挂起量整体丢弃（零反向像素、总量守恒不含它）；
  //       又一反向到达   ⇒ 有意反向，两笔合并立即提交（延迟 ≈ 一个事件间隔，
  //                         快甩中途反向的「立刻跟手」契约保持）；
  //       超时未等到事件 ⇒ 按单格回改发布（绝不吞用户输入）；
  //   · 反向按用户节奏到达（间隔 ≥ reversalHoldInterval，如慢滚 500ms 节奏中的
  //     一格回改）⇒ 不挂起，立即提交——零迟滞契约对正常节奏操作原样保留。

  /// 反向挂起触发间隔（秒）：反向事件距上一事件 < 此值且会话活跃 ⇒ 疑似杂散挂起。
  /// 与 slowInterval 同阈：慢于用户节奏的快速反向到达才可能是编码器回弹。
  static let reversalHoldInterval: Double = 0.12
  /// 验证窗系数：窗 = max(rhythmEMA, 最近一次已提交间隔) × 此值。取 max 是为了
  /// 消除 EMA 滞后——节奏快→慢突变的第一个回弹，确认事件按**新**节奏到达，EMA 还
  /// 停在旧节奏会把窗算短 → 杂散超时提交漏网（真机复现 s3 实测钉死，契约 26）。
  static let reversalWindowFactor: Double = 1.4
  /// 验证窗下限（秒）：无节奏历史/快甩时的最小等待，保证有意反向确认 ≤120ms。
  static let reversalWindowMin: Double = 0.12
  /// 验证窗上限（秒）：覆盖慢滚节奏至 ~0.8s + 40% 抖动（rhythmGate 1.2s 以内都有
  /// 节奏样本）；再长会把「快甩后单格回改即停手」的超时提交拖成明显迟滞（该场景
  /// 窗实际由快甩间隔决定 ≈0.12s，远小于上限）。
  static let reversalWindowMax: Double = 1.10
  /// 节奏闸门（秒）：宿主在间隔 < 此值时把 sinceLast 传给引擎（节奏估计用），
  /// 超过视为断档（nil）。旧闸门 2×settleGrace(0.5s) 会把慢滚节奏（0.5–0.9s）
  /// 藏掉——验证窗无从放大，慢滚回弹会漏网。增益语义不受影响：间隔 ≥ slowInterval
  /// 一律取慢端保底，0.13s 与 0.9s 没有区别。
  static let rhythmGate: Double = 1.2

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
  /// 当前生效的附加增益（EMA 后的值，v9.3；v9.7 起双向收敛）：逐事件逼近目标，
  /// 避免速度阶跳。默认值/复位值 = 慢端保底 slowEndGain（v9.7）：慢滚一格也该拿到
  /// 最低档的保底力度。
  private(set) var currentGain: Double = ScrollSmoothingEngine.slowEndGain
  /// 平滑后的事件间隔（v9.4，EMA）：nil = 尚无样本/已因独立慢滚清空
  private var smoothedInterval: Double?
  /// 挂起中的疑似杂散反向量（像素）与其已挂起时长（秒，v9.8）：
  /// 挂起期间 step 冻结输出；由同向事件（丢弃）/第二个反向（提交）/超时（提交）决议。
  /// getter 对门禁测试可见（钉死挂起/丢弃/提交契约），外部不可写。
  private(set) var pendingReversal: (pixels: Double, age: Double)?
  /// 节奏估计（秒，EMA，v9.8）：最近已提交事件的间隔，决定杂散验证窗大小。
  /// 会话休眠不清空（保留作下一会话的节奏先验）；仅 reset() 清空。
  private var rhythmEMA: Double?
  /// 最近一次已提交事件的间隔（秒，v9.8）：验证窗取 max(rhythmEMA, 此值) 消除
  /// 节奏突变时的 EMA 滞后（快→慢切换的第一个回弹按新节奏等确认）。
  private var lastCommittedInterval: Double?
  /// 引擎产出帧的序号（诊断用）
  private(set) var frameSerial: Int64 = 0

  // MARK: - 输入（真实滚轮事件，tap 线程调用）

  /// 喂入一次真实滚轮事件的滚动量（像素，可带小数，符号即方向）。
  /// 反向输入立即清缓冲重定向。
  /// - Parameters:
  ///   - pixels: 像素量（符号即方向）
  ///   - sinceLast: 距上一次真实滚轮事件的间隔（秒）；nil（本会话首事件/异常值）
  ///     按慢滚处理，增益 slowEndGain（v9.7 保底档）。附加增益作用在入库前，缓冲总量
  ///     随之放大，但排空契约不变（消费+剩余恒等于入库总量）。
  /// - Returns: 若引擎此前处于休眠、被本次输入唤醒，返回 true。
  ///   被挂起为疑似杂散时恒返回 false（v9.8）——这不是「退回立即翻转」的信号，
  ///   宿主仍须吞掉原始事件（杂散绝不允许走透传路径漏给应用）。
  @discardableResult
  mutating func ingest(pixels: Double, sinceLast interval: Double? = nil) -> Bool {
    guard pixels != 0, pixels.isFinite else { return false }
    var px = pixels
    let direction = px > 0 ? 1.0 : -1.0

    // —— 杂散反向去抖（v9.8，模型见常量区注释）——
    if let held = pendingReversal {
      let heldDir = held.pixels > 0 ? 1.0 : -1.0
      pendingReversal = nil
      if direction == heldDir {
        px = held.pixels + pixels      // 第二个反向：有意反向，合并提交（走下方正常入库）
      }
      // 同向到达：杂散确认——挂起量整体丢弃，本事件按同向正常入库
    } else if engaged, lastDirection != 0, direction != lastDirection,
              interval.map({ $0 < Self.reversalHoldInterval }) == true {
      // 活跃会话中快速到达的反向：疑似编码器杂散，挂起验证（冻结输出、不动缓冲）
      pendingReversal = (px, 0)
      idleSeconds = 0
      return false
    }

    if lastDirection != 0, direction != lastDirection {
      buffer = 0                       // 反向（立即提交路径）：旧余量作废，转向零迟滞
    }
    lastDirection = direction
    idleSeconds = 0
    engaged = true
    let wasAsleep = buffer.magnitude < Self.deadZone
    // 节奏估计（v9.8）：已提交事件的间隔 EMA + 最近一次间隔（截到 rhythmGate），
    // 供验证窗自适应；挂起中的杂散不更新节奏（噪声不污染先验）。
    if let iv = interval, iv.isFinite, iv > 0 {
      let capped = min(iv, Self.rhythmGate)
      rhythmEMA = rhythmEMA.map { $0 + (capped - $0) * Self.intervalSmoothing } ?? capped
      lastCommittedInterval = capped
    }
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
    // 增益收敛（v9.3 EMA / v9.7 双向）：目标增益一步跳会让缓冲阶跳 → 输出速度毛刺
    // （卡顿感）。独立慢滚或首事件（间隔 ≥ slowInterval / nil）直接一步到慢端保底档
    // ——最低档每格必须保底位移，也绝不带着快甩的低档；谱内连续滚动按 EMA 逐事件
    // 双向收敛（v9.7 曲线慢端高、快端低，快甩时增益向下收敛），并夹在两端之间。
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

  /// 杂散验证窗（秒，v9.8）：节奏自适应——慢滚节奏把窗拉长到「下一个同向确认
  /// 到达」为止（回弹的确认事件按用户节奏来），快甩节奏收短不拖累反向响应。
  /// 基准取 max(rhythmEMA, 最近一次已提交间隔)：节奏快→慢突变时 EMA 滞后，
  /// 第一个回弹必须按新节奏等确认，否则杂散超时提交漏网（真机 s3 复现钉死）。
  /// 无节奏历史时取下限。
  func reversalVerifyWindow() -> Double {
    let base = max(rhythmEMA ?? 0, lastCommittedInterval ?? 0)
    guard base > 0 else { return Self.reversalWindowMin }
    return min(max(base * Self.reversalWindowFactor, Self.reversalWindowMin), Self.reversalWindowMax)
  }

  // MARK: - 口径补偿曲线（v9.1 起源；v9.7 慢端保底定标）

  /// 按事件间隔取附加增益（v9.7）：慢滚 slowEndGain（保底档，曲线高端）→ 快甩
  /// maxGain（曲线低端），中间 smoothstep 单调下降——越快系统官方加速接管越多
  /// （delta1 1→9 档已随事件带入），附加层要补的口径差越少。
  /// nil / 非有限值一律按 slowEndGain 处理（首事件、时钟异常按最高保底档，不落快端低档）。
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

    // —— 杂散挂起老化（v9.8）：挂起期间冻结输出（宁可内容短暂停，不发反向跳）；
    // 超过验证窗仍无确认事件 ⇒ 按「单格回改」提交，绝不吞用户输入。
    if var held = pendingReversal {
      held.age += delta
      if held.age < reversalVerifyWindow() {
        pendingReversal = held
        return nil                     // 冻结：本帧无输出
      }
      pendingReversal = nil
      lastDirection = held.pixels > 0 ? 1.0 : -1.0
      buffer = min(max(held.pixels * currentGain, -Self.bufferLimit), Self.bufferLimit)
      idleSeconds = 0
      engaged = true
      // 落入下方正常出帧：本帧即开始输出新方向
    }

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

  /// 引擎是否仍需显示链接驱动（有余量、尚在宽限期，或有挂起中的杂散待决议）。
  /// 宿主以此决定 Stop 时机：false 即停表归零功耗，滚轮事件再来自动重启。
  /// v9.8：挂起期间必须保持驱动——step 要靠 dt 给挂起量老化，驱动一停杂散就搁浅。
  var needsDrive: Bool {
    if pendingReversal != nil { return true }
    return engaged && (buffer.magnitude > 0 || idleSeconds < Self.settleGrace)
  }

  /// 外部要求立即中止（开关关闭/睡眠/触控板接管）：清空全部状态。
  mutating func reset() {
    buffer = 0
    lastDirection = 0
    idleSeconds = 0
    engaged = false
    currentGain = Self.slowEndGain     // 复位到慢端保底（v9.7），不是 1.0
    smoothedInterval = nil
    pendingReversal = nil              // 挂起中的杂散一并作废（v9.8）
    rhythmEMA = nil
    lastCommittedInterval = nil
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
