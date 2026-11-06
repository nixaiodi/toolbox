// Copyright 2026 Toolbox. All rights reserved.
//
// ScrollWheelFlipper.swift
// 鼠标滚轮方向翻转器（SCROLL-2 v9：翻转 + 平滑补帧）
//
// v9.8（2026-11-06）用户真机反馈「滚动中时不时突然反向跳一下，很短就恢复」：
//   ⑬ 杂散反向去抖（挂起-验证）：真机注入复现定位——连续滚动流中混入单个反向
//      杂散事件（编码器档位回弹 / 自由滚轮停转微振，距上一事件 20–100ms）时，
//      旧「反向零迟滞」立即清缓冲换向 → 应用收到 26–40px 反向位移（Cocoa 与
//      Safari 双口径下注入杂散与实测反向跳 1:1 对应），前向未发布内容还被清零。
//      对照组（相位编排切换 / 驱动停走重启 / 慢速不匀节奏）均零反向，已排除。
//      修复在引擎侧：快速到达的反向先挂起并冻结输出，验证窗（节奏自适应
//      0.12–0.70s）内同向到达 = 杂散丢弃；又一反向 = 有意合并立即提交；超时 =
//      单格回改照发（不吞输入）；按节奏到达的反向（≥120ms）仍零迟滞。
//      配套：feedSmoothing 的间隔传递闸门 0.5s → engine.rhythmGate(1.2s)，让慢滚
//      节奏参与验证窗估计（增益语义不变，断档首事件仍按慢端保底）。
//      细节见 ScrollSmoothingEngine v9.8 常量区注释与当日决策记录。
//
// v9.7（2026-11-06）用户真机反馈「非常慢地滚动轮，屏幕内容几乎不会动」：
//   ⑫ 慢端口径保底（最低档保底位移）：真机双探针实测（Cocoa 独占窗口 + Safari AX
//      读数，2026-11-06 决策记录）——原生离散行事件被应用按「行」解释再放大
//      （Safari 一格实测 ≈41px ≈3 行），而我们的合成连续事件被按像素 1:1 消费；
//      原始事件慢滚一格 p1 仅 ≈11px，旧 slowEndGain=1.10 只送 ≈12px/格 =
//      Safari 原生的 1/3.4，这就是「几乎不动」的根因（v9.6 的 +35% 微调定标自
//      「原生慢端≈11px」的错误假设）。现 slowEndGain=3.60：最低档一格 ≈40px ≈
//      原生口径；快端 maxGain=3.2 是 v9.4 真机验收手感，锁定不动——增益曲线改为
//      慢端保底→快端低档单调下降（系统官方加速已随事件带入，快端附加层少补）。
//      引擎逻辑细节见 ScrollSmoothingEngine（门禁 ScrollSmoothingEngineTests 钉死）。
//
// v9（2026-11-02）用户报修「滑动不流畅，快滚慢滚都难受」：
// v8 之后方向已经对了，但「离散刻度直接写回」这门手艺的天花板就是不平滑——
// 滚轮一次一格，系统按行跳，快速滚是一跳一跳、慢滚是一格一格。
// 对标 Mos（ScrollPoster + 插值）/ Mac Mouse Fix（反旋转重发布）：
//   真实滚轮事件**不再透传**，改为喂进平滑引擎（ScrollSmoothingEngine）积分成
//   连续目标，由仅滚动期间运行的补帧定时器按屏幕刷新率逐帧逼近并**发布
//   合成连续事件**（isContinuous=1，与触控板同通道）。停止滚动 → 缓冲排空 →
//   定时器取消，回到零调度（R1：不滚动时零 CPU 零唤醒）。
//   合成事件带 eventSourceUserData 标记，回到自己的 tap 时原样放行（防自噬）。
//   横向/斜向滚轮（罕见）不平滑，走 v8 立即翻转路径；触控板始终原样放行。
//
// v9.5（2026-11-03）用户真机用了一天仍觉「不够连贯」，明确允许为体验放宽功耗：
//   ⑩ 补帧驱动改为**垂直同步对齐**（CADisplayLink，macOS 14+，挂在光标所在屏）：
//      前几版最大的残余不连贯来自「自由跑的 DispatchSourceTimer 与显示器刷新不同
//      相位」——应用渲染节拍和我们的投递节拍错位，某些帧拿到 0 个事件、某些帧拿到
//      2 个，画面就是一顿一冲。Mos 顺滑的根本正在于它由 CVDisplayLink 按刷新率驱动。
//      现在每帧恰好一个事件、对齐 vsync；显示链接只在滚动期间 start，排空即
//      invalidate（R1：非交互期零唤醒，没有常驻 timer/link）。
//      极端情况下拿不到屏幕/创建失败 → 退回 3× 刷新率自由定时器（过采样兜底）。
//   ⑪（已回退，v9.5.1）曾试过直投目标进程（CGEventPostToPid）：我们新建的合成
//      事件没有光标位置（location=(0,0)），目标进程按位置做窗口命中测试会直接
//      丢弃 → 真机复现「鼠标滚动整体失效、触控板正常」。改回全局投递
//      （.cghidEventTap）——直投只有在克隆原事件保留 location 时才成立（Mos 做法）。
//
// v9.4（2026-11-02）用户真机反馈「已经在可接受范围，能不能再细腻一点」：
//   ⑧ 投递频率 2× → 3× 刷新率（60Hz 屏 → 180 次/秒，夹在 90–240），每份更细，
//      vsync 落点误差的幅度进一步缩小。
//   ⑨ 引擎侧：事件间隔先做 EMA 再查增益曲线（间隔抖动不再直接变成增益抖动），
//      τ 的缓解放大曲线改用 smoothstep（阈值处斜率连续，收尾无折角）。
//
// v9.3（2026-11-02）用户真机反馈「快滚还有卡顿感」：
//   ⑥ 投递频率提到显示刷新率的 2 倍（60Hz 屏 → 120 次/秒，夹在 90–180Hz）：
//      定时器与垂直同步天然不同相位，每个显示帧只吃一坨大事件时，事件落在 vsync
//      前后会造成「一顿一冲」的抖动；把每帧量切成 2 份，抖动幅度减半。
//   ⑦ 引擎侧增益 EMA（40ms 内爬到顶，不再一步 ×3）+ 大缓冲缓释（τ 随缓冲拉长
//      到 2.2 倍，模拟自然惯性），把「每格一个速度尖峰」抹平；两项都只改数值
//      契约，总量精确排空不变（门禁钉死）。
//
// v9.2（2026-11-02）用户真机反馈「下滑没问题，往上滑会瞬间停住甚至反向跳」：
//   ④ 补上手势相位（对标 Mos ScrollPhase 的 Tracking / Momentum 两段式）：此前合成
//      事件只带 isContinuous=1、相位留空，应用把每帧都当成「无手势归属」的瞬时滚动，
//      手势永不结束 → 到达页面边界时弹性回弹停在伸展态，反向滚动先被回弹拽回去
//      （看起来就是卡一下 + 往反方向跳）。现由 ScrollGesturePhaseSequencer 编排：
//      跟随 1/2/4、惯性 1/2/3；输入停 180ms 转惯性、新输入收惯性开新手势、
//      引擎收尾时把手势收干净（纯逻辑，门禁 SCROLL_GESTURE_PHASE_OK 钉死）。
//   ⑤ 斜向滚轮（走立即翻转）前若平滑手势在途，先清平滑状态，避免双路混合。
//
// v9.1（2026-11-02）用户真机反馈「快滚内容反而变少、不随滑速动态调整」+「怎么又多了
// 一个平滑开关」：
//   ① 恢复速度自适应加速：v8 是透传，macOS 对滚轮事件自带的滚动加速生效；v9 拦截
//      事件自产像素流后这一层被丢掉——快甩最多比原来少走约 3 倍内容，且输出节奏
//      与甩速无关。现在把真实事件间隔喂进引擎，按 Mac Mouse Fix 式「频率→增益」
//      曲线放大入库量：慢滚 1.0、快甩（≤25ms 间隔）3.0、中间 smoothstep。
//   ② 修帧残量丢失：此前每帧 <0.5px 的补帧量被直接丢弃（缓冲已扣减却没发布），
//      改为累积到 0.5px 再发、停表前把残量冲掉——总量分毫不差。
//   ③ 收掉「平滑滚轮」独立开关：平滑是翻转的一部分，跟随「翻转滚轮」开关即可；
//      设置键 enableScrollSmooth 保留作诊断逃生门（无 UI，defaults 可关）。
//
// v8（2026-10-29）用户报修「滑一下卡一下、偶尔不生效（往下滚内容往上跑）」：
// 旧写回只翻 DeltaAxis、指望系统重算 FixedPt/Point，但小米/罗技平滑滚轮连续
// 滚动会发「Delta=0 只带 FixedPt/Point」的事件 → 整批漏翻、平滑流被切断 → 卡顿。
// v8 改为：判定按「有滚动量就翻」（不赌 continuous），写回三组同号全翻，
// 平滑流完整、方向绝不漏。见 ScrollFlipDecision.swift（v8 逻辑门禁钉死）。
//
// v6（2026-10-15）把 tap 挂到 DispatchQueue 的 RunLoop 上，并用 destroyTap() 里
// 排队的 block 去 CFRunLoopStop——**串行队列线程一旦进入 CFRunLoopRun 就永远回不来**，
// 之后排进该队列的任何 block（停止 RunLoop / 新 tap 加源 / tapEnable）都永不执行。
// 结果：睡眠唤醒（systemWillSleep → suspend() → destroyTap()，唤醒 → resume()）
// 或「翻转滚轮」开关关→开后，新 tap 建出来却永远 enable 不了 → 翻转彻底失效，
// 直到重启 App。真机取证：进程 2026-10-16 13:27 启动，此后系统睡眠多次，
// 用户 2026-10-19 报修「鼠标反转失效」。
//
// v7 线程模型：
//   - tap 挂**独立 Thread** 的 RunLoop（控制块不再和 RunLoop 抢同一个持有者）；
//   - suspend()/resume() 只 enable/disable tap，不销毁线程（睡眠不再杀 tap）；
//   - uninstall()/重建才 CFRunLoopStop（线程安全，可从任意线程调）+ 世代号防旧线程回写；
//   - install() 发现 tap 在但被禁用（系统静默禁用）→ 当场 enable，失败即重建。
// 红线不变：掩码只挂 scrollWheel（绝不挂 mouseMoved）；触控板 continuous=1 早退；
// 空闲零 Timer 零唤醒（tap 是被动端口；补帧显示链接/定时器只在滚动期间存在）。

import AppKit
import Combine
import CoreGraphics
import Foundation
import QuartzCore

/// 垂直同步补帧驱动（v9.5）：把补帧回调对齐到显示器刷新（CADisplayLink）。
/// 自由定时器与 vsync 天然不同相位——应用渲染节拍与投递节拍错位时，某些帧拿到
/// 0 个事件、下一帧拿到 2 个，视觉上就是「不连贯」。显示链接由屏幕刷新驱动，
/// 每次回调恰好一帧量（Mos 用 CVDisplayLink 达到同样效果）。
/// 生命周期：只在滚动期间 start，排空即 invalidate（R1：不滚动时零唤醒零回调）。
/// 兜底：拿不到屏幕/创建失败时退回自由定时器（按 3× 刷新率过采样）。
fileprivate final class SmoothFrameDriver: NSObject {

  /// 每帧回调（垂直同步路径在主线程；兜底路径在私有串行队列）
  var onTick: (() -> Void)?

  /// 兜底定时器的刷新率（Hz）
  private let fallbackRate: Double

  private var link: CADisplayLink?
  private var fallbackTimer: DispatchSourceTimer?
  private let fallbackQueue = DispatchQueue(label: "com.toolbox.scrollflip.smooth",
                                            qos: .userInteractive)

  init(fallbackRate: Double) {
    self.fallbackRate = max(60, fallbackRate)
  }

  var isRunning: Bool { link != nil || fallbackTimer != nil }

  /// 启动。CADisplayLink 必须在主线程挂到主 RunLoop，故内部派发到主队列；
  /// completion 回传「是否用上垂直同步」（false = 走了定时器兜底）。
  func start(completion: ((Bool) -> Void)? = nil) {
    DispatchQueue.main.async { [weak self] in
      guard let self, !self.isRunning else { return }
      if let screen = Self.scrollScreen() {
        let link = screen.displayLink(target: self, selector: #selector(self.tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
        completion?(true)
        return
      }
      self.startFallbackTimer()
      completion?(false)
    }
  }

  /// 停止（任意线程可调；invalidate 派发回主线程，避免跨 RunLoop 释放）。
  func stop() {
    let current = link
    link = nil
    if let current {
      if Thread.isMainThread {
        current.invalidate()
      } else {
        DispatchQueue.main.async { current.invalidate() }
      }
    }
    fallbackTimer?.cancel()
    fallbackTimer = nil
  }

  @objc private func tick(_ link: CADisplayLink) {
    onTick?()
  }

  private func startFallbackTimer() {
    let interval = 1.0 / fallbackRate
    let timer = DispatchSource.makeTimerSource(queue: fallbackQueue)
    timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .microseconds(300))
    timer.setEventHandler { [weak self] in self?.onTick?() }
    timer.resume()
    fallbackTimer = timer
  }

  /// 取鼠标所在屏（滚动发生在哪块屏就用哪块的刷新率）；取不到退回主屏
  private static func scrollScreen() -> NSScreen? {
    let mouse = NSEvent.mouseLocation
    if let hit = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) {
      return hit
    }
    return NSScreen.main ?? NSScreen.screens.first
  }
}

/// 鼠标滚轮方向翻转器（专用线程 + 常驻 tap + 滚动期平滑补帧）
final class ScrollWheelFlipper {

  private let settingsService: SettingsService

  /// tap 专用线程与它的 RunLoop（⚠ 绝不能用 DispatchQueue 承载 CFRunLoopRun，
  /// 原因见文件头 v7 说明）
  private var tapThread: Thread?
  private var tapRunLoop: CFRunLoop?
  private var tap: CFMachPort?
  private var runLoopSource: CFRunLoopSource?

  /// 世代号：每次销毁 +1，旧线程迟到的状态回写一律丢弃
  private var generation: Int = 0

  private var _isEnabled: Bool = false
  /// 共享状态（tap / source / 开关）统一走此锁（回调在专用线程，主线程会并发读写）
  private let lock = NSLock()

  /// 判定状态（信息不足沿用上次，门禁 ScrollFlipDecisionTests 钉死）
  private var decisionState = ScrollFlipDecisionState()

  // MARK: - 平滑（SCROLL-2）

  /// 平滑是否开启（跟随设置；关闭即退回 v8 立即翻转）
  private var _smoothEnabled: Bool = false

  /// 平滑引擎状态（tap 线程 ingest、补帧驱动 step，故单独加锁）
  private var smoothEngine = ScrollSmoothingEngine()
  private let smoothLock = NSLock()
  /// 补帧驱动（v9.5）：优先垂直同步（CADisplayLink），失败兜底自由定时器。
  /// 只在滚动期间运行，缓冲排空即停（R1 零常驻）
  private var smoothDriver: SmoothFrameDriver?
  /// 上一帧时间戳（uptime 纳秒），用于帧间隔 dt
  private var smoothLastTick: UInt64 = 0
  /// 目标刷新率（init 时在主线程取一次，避免回调线程读 AppKit）
  private let smoothFrameRate: Double
  // ⚠ 直投目标进程（CGEventPostToPid）在 v9.5.0 试过并已回退：新建的合成事件不带
  // 光标位置（location=(0,0)），目标进程按位置做窗口命中测试会直接丢弃事件，
  // 且 PID 会跨会话残留（真机复现：滚动整体失效）。除非改成克隆原事件保留
  // location（Mos 的做法），否则一律走全局投递。

  /// 合成平滑事件的标记值（"TOOL_SMO"）：回到自己的 tap 必须原样放行
  private static let syntheticMarker: Int64 = 0x544F_4F4C_5F534D4F

  /// 单帧发布阈值（像素）：低于此值的帧先累积，攒够再发（避免小尾巴被丢掉）
  private static let smoothPostThreshold: Double = 0.5

  /// 上一真实滚轮事件的时刻（uptime 纳秒）：用于事件间隔 → 加速增益；0 表示本会话首事件
  private var smoothLastIngestUptime: UInt64 = 0

  /// 未达发布阈值的补帧残量（像素）：累积到 smoothPostThreshold 再发，停表前冲掉
  private var smoothPending: Double = 0

  /// 手势相位编排（v9.2）：给合成事件补 Tracking/Momentum 相位边界。
  /// 没有相位时应用视手势永不结束 → 页面边界弹性回弹卡死 + 反向跳（真机复现）
  private var phaseSequencer = ScrollGesturePhaseSequencer()

  /// tap 被系统禁用后自动复活的日志节流（避免异常机型刷屏）
  private var reviveLogCount = 0

  private var cancellables = Set<AnyCancellable>()

  var isEnabled: Bool {
    lock.lock()
    defer { lock.unlock() }
    return _isEnabled
  }

  /// 平滑开关（锁保护，回调线程会读）
  private var isSmoothEnabled: Bool {
    lock.lock()
    defer { lock.unlock() }
    return _smoothEnabled
  }

  init(settingsService: SettingsService) {
    self.settingsService = settingsService
    self._isEnabled = settingsService.enableScrollWheelFlip
    self._smoothEnabled = settingsService.enableScrollSmooth
    // 主线程取一次刷新率（ProMotion 120Hz / 普通 60Hz），回调线程不再碰 AppKit。
    // v9.5：正常路径由 CADisplayLink 按屏幕刷新驱动（每帧一个事件、对齐 vsync）；
    // 这里算的是**兜底自由定时器**的过采样频率（3× 刷新率，夹在 90–240），
    // 只在拿不到屏幕/创建失败时使用。
    let fps = Double(NSScreen.main?.maximumFramesPerSecond ?? 60)
    self.smoothFrameRate = max(90, min(240, fps * 3))
    let driver = SmoothFrameDriver(fallbackRate: smoothFrameRate)
    driver.onTick = { [weak self] in self?.smoothTick() }
    self.smoothDriver = driver

    settingsService.$enableScrollWheelFlip
      .receive(on: DispatchQueue.main)
      .sink { [weak self] newValue in
        guard let self else { return }
        self.lock.lock()
        self._isEnabled = newValue
        self.lock.unlock()
        self.updateState()
      }
      .store(in: &cancellables)

    settingsService.$enableScrollSmooth
      .receive(on: DispatchQueue.main)
      .sink { [weak self] newValue in
        guard let self else { return }
        self.lock.lock()
        self._smoothEnabled = newValue
        self.lock.unlock()
        if !newValue { self.resetSmoothing() }
        Logger.info("ScrollWheelFlipper: 平滑滚动 \(newValue ? "开启" : "关闭")", module: "ScrollFlip")
      }
      .store(in: &cancellables)
  }

  deinit {
    uninstall()
    cancellables.removeAll()
  }

  // MARK: - 生命周期（兼容 AppDelegate 调用链）

  func register(with manager: EventTapManager) {
    updateState()
  }

  /// 安装/复用 tap。已有 tap 时只做一次 enable 自检（治系统静默禁用）。
  @discardableResult
  func install() -> Bool {
    guard isEnabled else { return false }
    if let existing = currentTap() {
      if isTapThreadAlive() {
        let ok = ensureTapEnabled(existing)
        Logger.info("ScrollWheelFlipper: 复用常驻 tap（enable=\(ok)）", module: "ScrollFlip")
        return ok
      }
      // tap 在但线程已退出：先清干净再重建
      Logger.warning("ScrollWheelFlipper: tap 在位但线程已退出 → 重建", module: "ScrollFlip")
      destroyTap()
    }
    createTap()
    let ok = currentTap() != nil
    Logger.info("ScrollWheelFlipper: 就绪（v9.8 专用线程，掩码仅 scrollWheel，平滑=\(isSmoothEnabled)/兜底\(Int(smoothFrameRate))Hz，tap=\(ok)）", module: "ScrollFlip")
    return ok
  }

  func uninstall() {
    resetSmoothing()
    destroyTap()
    Logger.info("ScrollWheelFlipper uninstalled", module: "ScrollFlip")
  }

  func updateState() {
    if isEnabled {
      _ = install()
    } else {
      resetSmoothing()
      uninstall()
    }
  }

  /// 权限丢失/睡眠：只停用 tap，**不销毁线程**（v6 的 destroy 会永久杀死回调线程）
  func suspend() {
    resetSmoothing()
    let t = currentTap()
    if let t {
      CGEvent.tapEnable(tap: t, enable: false)
    }
    Logger.info("ScrollWheelFlipper suspended（tap 停用，线程保留）", module: "ScrollFlip")
  }

  /// 唤醒/补授：重新 enable；线程或 tap 不可用则重建
  func resume() {
    guard isEnabled else { return }
    if let t = currentTap(), isTapThreadAlive() {
      if !ensureTapEnabled(t) {
        Logger.warning("ScrollWheelFlipper: resume 时 tap 无法启用 → 重建", module: "ScrollFlip")
        destroyTap()
        createTap()
      }
    } else {
      if currentTap() != nil { destroyTap() }
      createTap()
    }
    Logger.info("ScrollWheelFlipper resumed（tap 在位=\(currentTap() != nil)）", module: "ScrollFlip")
  }

  // MARK: - 共享状态（全部走 lock）

  private func currentTap() -> CFMachPort? {
    lock.lock()
    defer { lock.unlock() }
    return tap
  }

  /// tap 线程是否还活着（含「刚建好、RunLoop 尚未登记」的启动窗口——
  /// 该窗口里绝不能判定为死线程，否则连续两次 install() 会把刚建好的 tap 拆掉）
  private func isTapThreadAlive() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return tapThread != nil
  }

  /// 确保 tap 处于启用态；返回最终状态
  private func ensureTapEnabled(_ tap: CFMachPort) -> Bool {
    if CGEvent.tapIsEnabled(tap: tap) { return true }
    CGEvent.tapEnable(tap: tap, enable: true)
    return CGEvent.tapIsEnabled(tap: tap)
  }

  // MARK: - 常驻 tap（专用线程）

  private func createTap() {
    guard currentTap() == nil else { return }
    // 红线（G1）：掩码只挂 scrollWheel 一位，绝不挂 mouseMoved
    let mask: CGEventMask = 1 << CGEventType.scrollWheel.rawValue
    guard let newTap = CGEvent.tapCreate(
      tap: .cgSessionEventTap,
      place: .headInsertEventTap,
      options: .defaultTap,
      eventsOfInterest: mask,
      callback: { _, type, event, refcon -> Unmanaged<CGEvent>? in
        guard let refcon else { return Unmanaged.passUnretained(event) }
        let flipper = Unmanaged<ScrollWheelFlipper>.fromOpaque(refcon).takeUnretainedValue()
        return flipper.tapCallback(type: type, event: event)
      },
      userInfo: Unmanaged.passUnretained(self).toOpaque()
    ) else {
      Logger.error("ScrollWheelFlipper: tap 创建失败（辅助功能权限？）", module: "ScrollFlip")
      return
    }
    let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, newTap, 0)

    lock.lock()
    generation += 1
    let gen = generation
    tap = newTap
    runLoopSource = source
    lock.unlock()

    let thread = Thread { [weak self] in
      guard let self else { return }
      let runLoop = CFRunLoopGetCurrent()
      self.lock.lock()
      guard self.generation == gen else {          // 已被销毁/重建 → 本线程作废
        self.lock.unlock()
        return
      }
      self.tapRunLoop = runLoop
      self.lock.unlock()

      CFRunLoopAddSource(runLoop, source, .commonModes)
      CGEvent.tapEnable(tap: newTap, enable: true)
      if !CGEvent.tapIsEnabled(tap: newTap) {
        Logger.error("ScrollWheelFlipper: tap enable 后仍被系统禁用（权限/系统策略）", module: "ScrollFlip")
      }
      CFRunLoopRun()

      // RunLoop 退出（uninstall/销毁）：只清理本世代状态
      self.lock.lock()
      if self.generation == gen {
        self.tapRunLoop = nil
        self.tap = nil
        self.runLoopSource = nil
        self.tapThread = nil
      }
      self.lock.unlock()
    }
    thread.name = "com.toolbox.scrollflip.tap"
    thread.qualityOfService = .userInteractive
    thread.stackSize = 512 * 1024

    lock.lock()
    tapThread = thread
    lock.unlock()
    thread.start()
  }

  private func destroyTap() {
    var t: CFMachPort?
    var s: CFRunLoopSource?
    var rl: CFRunLoop?

    lock.lock()
    generation += 1                        // 旧线程的回写一律作废
    t = tap
    s = runLoopSource
    rl = tapRunLoop
    tap = nil
    runLoopSource = nil
    tapRunLoop = nil
    tapThread = nil
    lock.unlock()

    if let t {
      CGEvent.tapEnable(tap: t, enable: false)
    }
    if let rl {
      CFRunLoopStop(rl)                    // 线程安全：可从主线程调，让该线程退出 RunLoop
    }
    if let s {
      CFRunLoopSourceInvalidate(s)
    }
    if let t {
      CFMachPortInvalidate(t)
    }
  }

  // MARK: - tap 回调（运行在专用线程）

  private func tapCallback(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
    // 对标 Scroll Reverser：tap 被禁通知是控制消息不是 NSEvent，
    // 必须先处理再转 NSEvent（否则抛异常且 tap 无法恢复）。
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
      let t = currentTap()
      if let t, !CGEvent.tapIsEnabled(tap: t) {
        CGEvent.tapEnable(tap: t, enable: true)
        if reviveLogCount < 3 {
          reviveLogCount += 1
          Logger.warning("ScrollWheelFlipper: tap 被系统禁用（\(type == .tapDisabledByTimeout ? "超时" : "用户输入")）→ 已自动复活", module: "ScrollFlip")
        }
      }
      return Unmanaged.passUnretained(event)
    }
    return handle(type: type, event: event)
  }

  // MARK: - 事件处理（判定 + 平滑接管 / 立即翻转）

  private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
    guard type == .scrollWheel else {
      return Unmanaged.passUnretained(event)
    }
    // 本进程发布的平滑补帧事件：原样放行（防 tap 自噬死循环）
    if event.getIntegerValueField(.eventSourceUserData) == Self.syntheticMarker {
      return Unmanaged.passUnretained(event)
    }
    guard isEnabled else { return Unmanaged.passUnretained(event) }

    // v8 判定（门禁 ScrollFlipDecisionTests 钉死同一份逻辑）：
    // 有滚动量（三组字段任一轴非零）就翻，全零放行；continuous=1（触控板）放行。
    // 不再赌 continuous 标志——平滑滚轮 Delta=0 只带 FixedPt/Point 的事件也翻。
    let delta1 = event.getIntegerValueField(.scrollWheelEventDeltaAxis1)
    let delta2 = event.getIntegerValueField(.scrollWheelEventDeltaAxis2)
    let fixed1 = event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1)
    let fixed2 = event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2)
    let point1 = event.getDoubleValueField(.scrollWheelEventPointDeltaAxis1)
    let point2 = event.getDoubleValueField(.scrollWheelEventPointDeltaAxis2)
    let hasScrollAmount = (delta1 != 0 || delta2 != 0)
      || (fixed1 != 0 || fixed2 != 0)
      || (point1 != 0 || point2 != 0)
    let kind = ScrollFlipDecision.classify(
      continuous: event.getIntegerValueField(.scrollWheelEventIsContinuous) == 1,
      hasScrollAmount: hasScrollAmount,
      state: &decisionState
    )
    if kind != .mouse {
      // 触控板接管：清掉平滑残留，避免鼠标尾巴与触控板两路叠加
      if isSmoothEnabled { resetSmoothing() }
      return Unmanaged.passUnretained(event)
    }

    // SCROLL-2 平滑路径：仅竖直滚轮（横向/斜向滚轮罕见，直接走立即翻转）
    if isSmoothEnabled {
      let pxY = Self.pixelDelta(point: point1, fixed: fixed1, lines: delta1)
      let pxX = Self.pixelDelta(point: point2, fixed: fixed2, lines: delta2)
      if pxX == 0, pxY != 0, feedSmoothing(pixels: -pxY) {
        // 吞掉原始离散事件，改由补帧事件按刷新率输出连续滚动
        return nil
      }
      // 斜向滚轮（罕见）降级走立即翻转：若平滑手势还在途，先清干净，
      // 否则「合成连续流 + 原始离散流」两路混合会让应用手感错乱
      if pxX != 0, pxY != 0 { resetSmoothing() }
    }

    flipEvent(event, delta1: delta1, delta2: delta2,
              fixed1: fixed1, fixed2: fixed2,
              point1: point1, point2: point2)
    return Unmanaged.passUnretained(event)
  }

  /// 事件滚动量的像素表示：点(像素) → 定点(像素) → 行×行高。
  /// 平滑引擎按像素积分；行高取 macOS 默认 10pt/行。
  private static func pixelDelta(point: Double, fixed: Double, lines: Int64) -> Double {
    if point != 0 { return point }
    if fixed != 0 { return fixed }
    return Double(lines) * 10
  }

  /// v8 字段写回：三组（Delta / FixedPt / Point）同号全翻，保证平滑流完整、
  /// 方向绝不漏。已读全的字段直接写回（不重复读），按 Delta → FixedPt → Point
  /// 顺序写（Scroll Reverser 坑：先设 Delta 会令 macOS 按 8x 系数重算 Point、
  /// 丢平滑滚动，故顺序固定）。全零轴不写（写 -0 无意义）。
  private func flipEvent(_ event: CGEvent,
                         delta1: Int64, delta2: Int64,
                         fixed1: Double, fixed2: Double,
                         point1: Double, point2: Double) {
    if delta1 != 0 {
      event.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: -delta1)
    }
    if delta2 != 0 {
      event.setIntegerValueField(.scrollWheelEventDeltaAxis2, value: -delta2)
    }
    if fixed1 != 0 {
      event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: -fixed1)
    }
    if fixed2 != 0 {
      event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: -fixed2)
    }
    if point1 != 0 {
      event.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: -point1)
    }
    if point2 != 0 {
      event.setDoubleValueField(.scrollWheelEventPointDeltaAxis2, value: -point2)
    }
  }

  // MARK: - 平滑补帧（SCROLL-2）

  /// 把一次真实滚轮量（已翻转）喂进引擎；确保补帧驱动在跑。
  /// ⚠ ingest 的返回值是「是否从休眠唤醒」（诊断用），不是「是否接受」——
  /// 同一次滚动的第 2 个事件起它必然为 false，若据此回退会变成双路滚动。
  /// - Parameter pixels: 像素量（符号即方向）
  /// - Returns: 是否已接管（false 仅当输入非法）
  private func feedSmoothing(pixels: Double) -> Bool {
    guard pixels != 0, pixels.isFinite else { return false }
    let now = DispatchTime.now().uptimeNanoseconds
    smoothLock.lock()
    // 事件间隔 → 增益与节奏（v9.1 / v9.8）：0 表示本会话首事件，按慢端保底处理；
    // 间隔超过 rhythmGate(1.2s) 说明中间断档过，视为新会话首事件（nil）。
    // v9.8：闸门从 2×宽限(0.5s) 放宽——慢滚节奏（0.5–0.9s）必须传给引擎做杂散
    // 验证窗的节奏估计；增益语义不变（≥slowInterval 一律慢端保底，0.13s 与 0.9s
    // 没有区别），停顿后第一下也不会被误放大。
    var interval: Double? = nil
    if smoothLastIngestUptime != 0 {
      let gap = Double(now &- smoothLastIngestUptime) / 1_000_000_000
      if gap < ScrollSmoothingEngine.rhythmGate {
        interval = gap
      }
    }
    smoothLastIngestUptime = now
    _ = smoothEngine.ingest(pixels: pixels, sinceLast: interval)
    smoothLock.unlock()
    ensureSmoothDriver()
    return true
  }

  /// 启动补帧驱动（幂等）：优先垂直同步（CADisplayLink，每帧一个事件），
  /// 拿不到屏幕/创建失败退回自由定时器。只在滚动期间运行，排空即停（R1 零常驻）。
  private func ensureSmoothDriver() {
    guard let driver = smoothDriver else { return }
    smoothLock.lock()
    let running = driver.isRunning
    if !running {
      smoothLastTick = DispatchTime.now().uptimeNanoseconds   // 首帧 dt 从此刻起算
    }
    smoothLock.unlock()
    guard !running else { return }
    let rate = smoothFrameRate
    driver.start { vsync in
      if vsync {
        Logger.info("ScrollFlip: 补帧驱动启动（垂直同步，每帧一个事件）", module: "ScrollFlip")
      } else {
        Logger.info("ScrollFlip: 补帧驱动启动（定时器兜底 \(Int(rate))Hz）", module: "ScrollFlip")
      }
    }
  }

  /// 一帧：向引擎要补帧量 → 编排手势相位 → 逐条发布合成连续事件；排空即停表（R1）。
  /// 帧量 <0.5px 时累积进残量，攒够再发；停表前把残量一次冲掉（不丢内容）。
  /// v9.6.1：发布只送整数像素，亚像素余数回补进待发布量（见 splitForPublish），
  /// 否则每帧被整数字段截断的小数会累计丢量（慢滚一格丢约 20%）。
  private func smoothTick() {
    let now = DispatchTime.now().uptimeNanoseconds
    smoothLock.lock()
    let dt = smoothLastTick == 0 ? 0 : Double(now &- smoothLastTick) / 1_000_000_000
    smoothLastTick = now
    let frame = smoothEngine.step(dt: dt)
    let needed = smoothEngine.needsDrive
    var outgoing: Double? = nil
    if let frame {
      smoothPending += frame
    }
    // 残差回补：够阈值就拆成「整数送出 + 余数留在 pending」，保证累计守恒。
    if abs(smoothPending) >= Self.smoothPostThreshold {
      let (delivered, residue) = ScrollSmoothingEngine.splitForPublish(smoothPending)
      if delivered != 0 {
        outgoing = delivered
        smoothPending = residue
      }
    }
    if !needed {
      // 停表前把残量冲掉：够 1px 的必须送完；不足 1px 的亚像素尾巴物理上报不出去
      if outgoing == nil, abs(smoothPending) >= 1 {
        let (delivered, residue) = ScrollSmoothingEngine.splitForPublish(smoothPending)
        if delivered != 0 {
          outgoing = delivered
          smoothPending = residue
        }
      }
      smoothPending = 0
    }
    // 距上一次真实输入多久：决定本帧属于「跟随」还是「惯性」
    let inputAge: Double = smoothLastIngestUptime == 0
      ? .infinity
      : Double(now &- smoothLastIngestUptime) / 1_000_000_000
    // 收尾这一帧按「跟随进行中 → 结束」处理：不在最后一帧开惯性再马上关掉
    let frames = phaseSequencer.frames(
      dy: outgoing,
      inputAge: needed ? inputAge : 0,
      needed: needed
    )
    smoothLock.unlock()

    for f in frames { publish(f) }
    if !needed {
      stopSmoothDriver()
    }
  }

  /// 按相位编排结果发布：带量帧 / 只带相位的零位移边界帧
  private func publish(_ frame: ScrollGesturePhaseSequencer.Frame) {
    switch frame {
    case let .frame(dy, scrollPhase, momentumPhase):
      postSmoothEvent(dy: dy, scrollPhase: scrollPhase, momentumPhase: momentumPhase)
    case let .phase(scrollPhase, momentumPhase):
      postSmoothEvent(dy: 0, scrollPhase: scrollPhase, momentumPhase: momentumPhase)
    }
  }

  /// 发布一帧合成连续滚动事件（像素单位、isContinuous=1、带手势相位、带自噬标记）。
  /// 相位（v9.2）是应用判断「手势开始/结束」的唯一依据：缺相位 → 边界弹性回弹卡死。
  /// v9.5：已知目标进程时直投（跳过 window server 的二次路由/命中测试），
  /// 否则维持全局投递（.cghidEventTap）。
  private func postSmoothEvent(dy: Double, scrollPhase: Double, momentumPhase: Double) {
    let wheel = Int32(max(-32000, min(32000, dy.rounded())))
    guard let event = CGEvent(
      scrollWheelEvent2Source: nil,
      units: .pixel,
      wheelCount: 1,
      wheel1: wheel,
      wheel2: 0,
      wheel3: 0
    ) else { return }
    event.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: dy)
    event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
    event.setDoubleValueField(.scrollWheelEventScrollPhase, value: scrollPhase)
    event.setDoubleValueField(.scrollWheelEventMomentumPhase, value: momentumPhase)
    event.setIntegerValueField(.eventSourceUserData, value: Self.syntheticMarker)
    // 全局投递：由 window server 按当前光标位置做命中测试（v9.5.0 直投目标进程的
    // 方案因合成事件无 location 被应用丢弃，已回退，见属性区注释）
    event.post(tap: .cghidEventTap)
  }

  /// 停止补帧驱动（下一次滚动由真实事件重新拉起；停后零回调零唤醒）。
  /// v9.8：不再清零 smoothLastIngestUptime——慢滚节奏（550ms+）下每格之间驱动都会
  /// 停走，清零会让下一格的间隔变成 nil，引擎的节奏序列出现空洞 → 杂散验证窗被
  /// 上一段旧节奏主导 → 慢速回弹超时提交漏网（真机 s3 复现钉死：窗 0.374s <
  /// 确认 0.55s）。保留时间戳后间隔照常传给引擎；断档语义由 rhythmGate(1.2s)
  /// 兜底（超过即 nil = 新会话首事件），增益与挂起判定完全不受影响。
  private func stopSmoothDriver() {
    smoothLock.lock()
    smoothLastTick = 0
    smoothLock.unlock()
    smoothDriver?.stop()
  }

  /// 清空平滑状态并停驱动（开关关闭 / 睡眠 / 触控板接管 / 卸载）。
  private func resetSmoothing() {
    smoothLock.lock()
    smoothEngine.reset()
    smoothLastIngestUptime = 0
    smoothPending = 0
    phaseSequencer.reset()
    smoothLock.unlock()
    stopSmoothDriver()
  }
}
