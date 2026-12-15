// Copyright 2026 Toolbox. All rights reserved.
//
// WindowServerEvents.swift
// SkyLight（CGS）连接通知：窗口创建/销毁/进出层事件的纯事件源
//
// 为什么用它（2026-09-18 调研实证）：
// - macOS 26/27 的 Mission Control 由 com.apple.WindowManager 进程渲染，打开时
//   创建大量覆盖窗口、关闭时销毁——窗口 create/destroy 事件必然流动。
// - 覆盖层判据（mac-mouse-fix PR#1875 + 决策记录 2026-09-16）：WM 进程持有
//   layer 2–19 覆盖窗（双屏多见 16–19，单屏另见 19/14/2）
//   的屏幕窗口 = MC 打开；关闭时全部落回 kCGMinimumWindowLevel。
// - 实证来源：alt-tab-macos（macOS 26.5，2026-07 起全量改用此事件流，事件 ID
//   811/804/815/816/1329/1401；**无需辅助功能权限**）。
//
// 机制（alt-tab SkyLight.framework.swift 逆向 + yabai 交叉验证）：
// - SLSRegisterConnectionNotifyProc 在主连接上注册回调；
// - **必须** SLSRequestNotificationsForWindows opt-in 至少一个窗口，事件流才会流动
//   （实测跳过该调用连 811 都收不到）；
// - 回调在任意线程（常为 _NSEventThread），保持轻量、自己跳主队列；
// - **不要**调 SLSConnectionDispatchNotificationsToMainQueueIfNotMainThread：
//   会挤掉 AppKit 在同一连接上的协同通知路由（activeSpaceChanged 等会跑错线程）。
//
// 能耗：零 Timer、零轮询——只有窗口事件到来时才有一次廉价 CGWindowList 检查。

import AppKit
import CoreGraphics

// CGSMainConnectionID() 由 EdgeDockCoordinator 声明（返回 CInt），此处复用
let CGS_CONNECTION = CGSConnectionID(UInt32(CGSMainConnectionID()))

typealias CGSConnectionID = UInt32

typealias CGSConnectionNotifyProc = @convention(c) (
  _ event: UInt32, _ data: UnsafeMutableRawPointer?, _ dataLength: Int,
  _ context: UnsafeMutableRawPointer?, _ cid: CGSConnectionID
) -> Void

// SkyLight 符号在 macOS 27 上不进链接器 tbd（未导出），dlopen/dlsym 动态加载（函数作用域）
typealias SLSRegisterConnectionNotifyProcFn = @convention(c) (
  CGSConnectionID, CGSConnectionNotifyProc, UInt32, UnsafeMutableRawPointer?
) -> CGError
typealias SLSRequestNotificationsForWindowsFn = @convention(c) (
  CGSConnectionID, UnsafeMutablePointer<CGWindowID>, Int32
) -> CGError
func loadSkyLightSymbols() -> (register: SLSRegisterConnectionNotifyProcFn?, request: SLSRequestNotificationsForWindowsFn?) {
  let handle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
  guard let handle else { return (nil, nil) }
  let register = dlsym(handle, "SLSRegisterConnectionNotifyProc").map {
    unsafeBitCast($0, to: SLSRegisterConnectionNotifyProcFn.self)
  }
  let request = dlsym(handle, "SLSRequestNotificationsForWindows").map {
    unsafeBitCast($0, to: SLSRequestNotificationsForWindowsFn.self)
  }
  return (register, request)
}

/// WindowServer 窗口生命周期事件源（Mission Control 开/关的纯事件信号）
final class WindowServerEvents {

  static let shared = WindowServerEvents()

  /// MC 覆盖层有变化（窗口创建/销毁/进出层；空间切换去抖后）——主队列回调
  var onSurfacesChanged: (() -> Void)?
  /// 空间切换的前沿信号（1329/1401 首发即到，~3ms 延迟）——主队列回调
  var onSpaceTransitionLeadingEdge: (() -> Void)?
  /// MC 覆盖窗命中（layer 2–19，811/815 单窗口级查询）——主队列回调
  var onMCOverlayWindowSignal: (() -> Void)?

  /// 事件流心跳（回调线程）：记录最近一次事件到达时间
  fileprivate func noteEventOnCallbackThread() {
    tsLock.lock()
    _lastEventAt = ProcessInfo.processInfo.systemUptime
    tsLock.unlock()
  }

  private var started = false
  /// 根因 2 修复：started 拆成「已尝试」与「已确认流动」——注册失败
  /// （dlopen/dlsym 返回 nil）不再永久致盲，0.5s 后重试一次，仍失败才降级。
  private var streamConfirmed = false
  private var observeRetryWork: DispatchWorkItem?
  nonisolated(unsafe) static var sharedForCallback: WindowServerEvents?

  // MARK: - G2 薄处理：811 突发检测（回调线程，原子计数）

  /// 突发判定：DOT-2b——只认 **宿主进程（WM/Dock）** 窗口创建。
  /// 全局 5/100ms 在单屏 MC（覆盖窗少）打不中，在 IME（≈32 窗/秒）又易误触。
  /// 策略：任意 2 个创建/150ms 先进门，主线程核对 wid 是否属于宿主再发信号。
  private var burstTimestamps: [TimeInterval] = []
  private var burstWids: [UInt32] = []
  private let tsLock = NSLock()
  private let watchLock = NSLock()

  /// 回调线程：811 计数；突发成立才进主线程。
  /// 根因 1 修复（2026-09-24）：滑动窗口——**每次判定前先裁掉 >150ms 的陈旧条目**。
  /// 旧实现只在突发成立时清空（burstTimestamps.removeAll），tooltip/点击/Popover 的
  /// 离散 811 会填满 8 个槽位，下次 MC 打开的前 8 个创建事件全部与陈旧首元素
  /// 比较（n-1 vs [0]），hostBurst 永远不成立 → 双通道全灭、整场静默。
  fileprivate func noteCreatedOnCallbackThread(wid: UInt32?) {
    tsLock.lock()
    let now = ProcessInfo.processInfo.systemUptime
    // 滑动窗口：裁掉 >150ms 的陈旧条目（不再依赖「只在触发时清空」）
    while let first = burstTimestamps.first, now - first > 0.15 {
      burstTimestamps.removeFirst()
      if burstWids.count > burstTimestamps.count {
        burstWids.removeFirst(burstWids.count - burstTimestamps.count)
      }
    }
    burstTimestamps.append(now)
    if let wid { burstWids.append(wid) }
    eventArrivalCount += 1
    // 811 到达计数定期落盘（60s）：下次零记录时能区分「事件流断」vs「判定吞」
    if now - lastArrivalLogAt >= 60 {
      lastArrivalLogAt = now
      let arrivals = eventArrivalCount
      eventArrivalCount = 0
      let buffered = burstTimestamps.count
      DispatchQueue.main.async {
        Logger.info("811 到达计数（60s n=\(arrivals)，缓冲=\(buffered)）", module: "MCDetect")
      }
    }
    let n = burstTimestamps.count
    // 三通道突发（任一条成立即发信号）：
    // A) 全局 5 个/100ms——单屏 MC 实证能打中（21:48 日志）
    // B) 最近 2 个 811 相邻间隔 ≤150ms（相邻比较，不与陈旧 [0] 比；滑动窗口下
    //    槽内条目都新鲜，相邻对 = MC 打开的批量创建特征）
    let globalBurst = n >= 5 && burstTimestamps[n - 1] - burstTimestamps[n - 5] <= 0.1
    let adjacentBurstReady = n >= 2 && burstTimestamps[n - 1] - burstTimestamps[n - 2] <= 0.15
    if !globalBurst && !adjacentBurstReady { tsLock.unlock(); return }
    let wids = burstWids
    let hitGlobal = globalBurst
    burstTimestamps.removeAll()
    burstWids.removeAll()
    tsLock.unlock()
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      // 相邻通道（非全局突发）合并节流：打字时 IME 候选窗相邻对会频繁触发，
      // 0.3s 内只进一次主线程核对（能耗红线：事件驱动但不过度唤醒）
      if !hitGlobal {
        let t = ProcessInfo.processInfo.systemUptime
        guard t - self.lastAdjacentBurstHandledAt >= 0.3 else {
          // MC-R3：0.3s 节流丢弃的相邻对也不丢 wid——insert 进 watch list 并
          // 触发合并 opt-in（纯 IPC，不打扰、不枚举），MC 自己打开的窗口对
          // 即使被节流丢弃也能进 watch list，815 兜底环才不会断
          self.insertWatchedWids(wids)
          return
        }
        self.lastAdjacentBurstHandledAt = t
      }
      // MC-R2 待机 0 功耗：相邻通道不再全量 CGWindowList 枚举（毫秒级 ×172 次/天）
      // ——811 data 已带 wid，对相邻窗口对的 wid（≤5 个）逐一单窗级查询（微秒级）。
      // level 2–19 命中 = MC 覆盖窗 → 直接发 MC 信号；未命中 → 现有 ignored 处理
      //（wid insert 进 watch list，不打扰）。单窗级查询不可用（SkyLight 符号缺失）
      // 才回退节流全量扫描（MCWindowSignal 前提③，保 MC-R1 可靠性）。
      MCWindowSignal.shared.probe()
      var levelHit = false
      if MCWindowSignal.shared.isAvailable {
        for wid in wids.prefix(5) {
          if MCWindowSignal.shared.mcLayerWindowLevel(cid: CGS_CONNECTION, wid: wid) == true,
             self.isHostMCOverlayWindow(wid: wid) {
            levelHit = true
            break
          }
        }
      }
      var hostWindowHit = false
      var confirmedNonHost = false
      if !levelHit {
        let hosts = self.hostPids
        if !hosts.isEmpty, let descriptions = MCOverlayWindowPolicy.windowDescriptions(for: Array(wids.prefix(5))) {
          if MCOverlayWindowPolicy.containsAnyHostWindow(in: descriptions, hostPids: hosts) {
            hostWindowHit = true
          } else if !descriptions.isEmpty {
            confirmedNonHost = true
          }
        }
      }
      if !levelHit && !hostWindowHit {
        let fallbackHostHit = !MCWindowSignal.shared.isAvailable && self.burstLooksLikeHostWindows(wids)
        guard hitGlobal || fallbackHostHit else {
          // 已明确属于非宿主（如输入法候选窗/普通应用浮窗）时直接忽略，不污染 watch list；
          // 仅对暂时查不到描述的窗口兜底插进 watch list 等 815
          if !confirmedNonHost {
            self.insertWatchedWids(wids)
          }
          let t = Date().timeIntervalSince1970
          guard t - self.lastBurstIgnoredLogAt >= 1.0 else { return }
          lastBurstIgnoredLogAt = t
          Logger.info("Burst ignored (not host, n=\(wids.count), channel=\(hitGlobal ? "global" : "adjacent"))", module: "MCDetect")
          return
        }
      }
      Logger.info("MC 突发信号 global=\(hitGlobal) levelHit=\(levelHit) hostHit=\(hostWindowHit) n=\(wids.count) → MC 立即探测", module: "MCDetect")
      self.refreshWatchList()
      self.onMCOverlayBurstLikely?()
    }
  }

  /// 未命中突发 wid 单独 insert（≤5 个）+ 合并 opt-in。
  /// MC-R3：insert 后触发 scheduleWatchListOptIn()——requestWatchList 是纯 IPC
  ///（watchedWids 全集 REPLACE，不做 CGWindowList 枚举），不是功耗源；不受
  /// mcActive 门闩拦截。恢复兜底环：811 未命中 → opt-in → 815 到达 → level 命中。
  fileprivate func insertWatchedWids(_ wids: [UInt32]) {
    guard !wids.isEmpty else { return }
    watchLock.lock()
    let now = Date().timeIntervalSince1970
    for w in wids.prefix(5) { watchedWids[w] = now }
    purgeWatchListLocked(now: now)
    watchLock.unlock()
    scheduleWatchListOptIn()
  }

  /// 相邻通道主线程核对的最小间隔（打字期 IME 候选窗防过度唤醒）
  private var lastAdjacentBurstHandledAt: TimeInterval = 0
  /// Burst ignored INFO 的 1s 节流
  private var lastBurstIgnoredLogAt: TimeInterval = 0
  /// 811 到达计数（60s 落盘一次）
  private var eventArrivalCount = 0
  private var lastArrivalLogAt: TimeInterval = 0
  /// 事件流心跳观测（回调线程更新；检测器侧 MC 激活期读取判静默）
  nonisolated(unsafe) private var _lastEventAt: TimeInterval = 0
  var lastEventAt: TimeInterval {
    tsLock.lock(); defer { tsLock.unlock() }
    return _lastEventAt
  }

  /// 突发 wid 是否属于 MC 宿主（WM/Dock）——IME/应用窗不算。
  /// MC-R2：仅单窗级信号不可用（SkyLight 符号缺失）时的回退路径（MCWindowSignal
  /// 前提③），正常路径不再调用（待机 0 全量枚举）。
  private func burstLooksLikeHostWindows(_ wids: [UInt32]) -> Bool {
    guard !wids.isEmpty else { return false }
    let hosts = hostPids
    guard !hosts.isEmpty, let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] else {
      return false
    }
    let idSet = Set(wids)
    var hostHits = 0
    for w in list {
      guard let num = w[kCGWindowNumber as String] as? Int,
            idSet.contains(UInt32(num)),
            let pid = w[kCGWindowOwnerPID as String] as? pid_t,
            hosts.contains(pid) else { continue }
      hostHits += 1
      if hostHits >= 1 { return true }
    }
    return false
  }

  /// MC 覆盖窗突发创建（滑窗 5 个/100ms）——主队列回调
  var onMCOverlayBurstLikely: (() -> Void)?

  fileprivate func isWatched(_ wid: UInt32) -> Bool {
    watchLock.lock()
    defer { watchLock.unlock() }
    return MCOverlayWindowPolicy.isWatchedWindow(
      wid,
      temporaryWids: watchedWids,
      persistentHostWids: hostWatchedWids
    )
  }

  /// MC 信号宿主进程（macOS ≤26 Dock layer18；26/27+ WM layer16–19）
  private var hostPids: Set<pid_t> {
    var pids: Set<pid_t> = []
    for bid in ["com.apple.WindowManager", "com.apple.dock"] {
      if let pid = NSRunningApplication.runningApplications(withBundleIdentifier: bid).first?.processIdentifier {
        pids.insert(pid)
      }
    }
    return pids
  }

  /// 校验单个窗口是否确为当前在屏的 MC 宿主（WindowManager / Dock）layer 2–19 覆盖窗。
  /// 防止普通应用的悬浮窗（NSFloatingWindowLevel=3 等）在 815/811 路径触发 MC 假激活。
  func isHostMCOverlayWindow(wid: UInt32) -> Bool {
    return activeHostMCOverlayExists(in: [wid]) == true
  }

  /// 批量校验给定 wid 列表中是否仍有在屏的 MC 宿主覆盖窗。
  /// - Returns: `true` 表示仍有在屏宿主覆盖窗；`false` 表示均已退屏/非宿主；`nil` 表示 API 不可判。
  func activeHostMCOverlayExists(in wids: [UInt32]) -> Bool? {
    guard !wids.isEmpty else { return false }
    let hosts = hostPids
    guard !hosts.isEmpty else { return nil }
    guard let list = MCOverlayWindowPolicy.windowDescriptions(for: wids) else {
      return nil
    }
    return MCOverlayWindowPolicy.containsActiveHostMCOverlay(in: list, hostPids: hosts)
  }

  /// 枚举宿主进程覆盖窗口并全量 opt-in：
  /// 持久保留 WindowManager/Dock 的 layer 2–19 覆盖窗（macOS 26+ 会长期复用同一批 layer=17 窗口，
  /// 不可受 45s TTL 清扫影响），同时过滤掉 Wallpaper 与台前调度常驻 layer=0 缩略图。
  func refreshWatchList() {
    guard let request = loadSkyLightSymbols().request else { return }
    let hosts = hostPids
    guard !hosts.isEmpty, let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] else {
      return
    }
    var persistentHostWids: [CGWindowID] = []
    for w in list {
      guard let pid = w[kCGWindowOwnerPID as String] as? pid_t, hosts.contains(pid),
            let num = w[kCGWindowNumber as String] as? Int else { continue }
      let winName = w[kCGWindowName as String] as? String
      if winName == "Wallpaper" { continue }
      let layer = w[kCGWindowLayer as String] as? Int ?? 0
      let boundsDict = w[kCGWindowBounds as String] as? [String: Any]
      let width = (boundsDict?["Width"] as? NSNumber)?.doubleValue ?? 0
      let height = (boundsDict?["Height"] as? NSNumber)?.doubleValue ?? 0
      // 保留 layer 2–19 的覆盖窗（含空闲期 on=false 的 layer=17 复用池）或 0×0 宿主待用空窗；
      // 排除台前调度在屏幕边缘常驻的 layer=0 非零尺寸缩略图条，避免日常切应用误唤醒。
      let isOverlayLayer = (2...19).contains(layer)
      let isIdleZeroHostWindow = (layer == 0 && width <= 1 && height <= 1)
      if isOverlayLayer || isIdleZeroHostWindow {
        persistentHostWids.append(CGWindowID(UInt32(num)))
      }
    }
    watchLock.lock()
    let now = Date().timeIntervalSince1970
    purgeWatchListLocked(now: now)
    hostWatchedWids = Set(persistentHostWids)
    var unionWids = Set(watchedWids.keys).union(hostWatchedWids)
    if let anchor = anchorWindow, anchor.windowNumber > 0 {
      unionWids.insert(CGWindowID(UInt32(anchor.windowNumber)))
    }
    var wids = Array(unionWids)
    watchLock.unlock()
    guard !wids.isEmpty else { return }
    lastWatchListRequestAt = now
    let status = wids.withUnsafeMutableBufferPointer { ptr -> CGError in
      request(CGS_CONNECTION, ptr.baseAddress!, Int32(ptr.count))
    }
    Logger.info("watch list 已更新（宿主 \(persistentHostWids.count) / 共 \(wids.count) 个，status=\(status.rawValue)）", module: "MCDetect")
  }
  /// 空间切换的风暴静默窗：1329/1401 会引发大量瞬时动画/快照窗口，0.5s 内忽略 create/destroy
  private var spaceTransitionUntil: TimeInterval = 0
  /// 节流：surfacesChanged 最小间隔（事件风暴下合并成一次廉价检查）
  private var lastSurfacesHandledAt: TimeInterval = 0
  private let minSurfacesInterval: TimeInterval = 0.15
  /// 动态节流提供者（MC 检测器注入）：MC 激活期 0.15s（红点跟手）；
  /// 非激活期 1.0s——打中文时 IME 候选词窗口 create/destroy 会触发全系统
  /// 窗口事件，0.15s 节流 ≈ 每秒 6.7 次全量 CGWindowList 扫描（2026-09-21
  /// 打字功耗归因），非激活期放宽到 1s。
  var surfacesIntervalProvider: (() -> TimeInterval)?
  private var surfacesWorkItem: DispatchWorkItem?

  enum WsEvent: UInt32 {
    case windowCreated = 811
    case windowDestroyed = 804
    case windowOrderedIn = 815
    case windowOrderedOut = 816
    case spaceCurrentChanged = 1329
    case activeSpaceChanged = 1401
  }

  private init() {}

  // MARK: - 启动

  func observe() {
    guard !started else { return }
    started = true
    Self.sharedForCallback = self
    attemptRegistration()
  }

  /// 注册尝试（根因 2 自愈）：失败时 0.5s 后重试一次，仍失败才降级并打 WARNING。
  private func attemptRegistration(isRetry: Bool = false) {
    guard let registerProc = loadSkyLightSymbols().register else {
      if isRetry {
        Logger.warning("WindowServerEvents: SkyLight symbols unavailable after retry — event stream off", module: "MCDetect")
      } else {
        Logger.warning("WindowServerEvents: SkyLight symbols unavailable — retrying in 0.5s", module: "MCDetect")
        let work = DispatchWorkItem { [weak self] in self?.attemptRegistration(isRetry: true) }
        observeRetryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
      }
      return
    }
    let notifyProc: CGSConnectionNotifyProc = { event, data, dataLength, _, _ in
      guard let e = WsEvent(rawValue: event), let shared = WindowServerEvents.sharedForCallback else { return }
      shared.noteEventOnCallbackThread()
      if !shared.streamConfirmed {
        shared.streamConfirmed = true
        DispatchQueue.main.async {
          Logger.info("WindowServerEvents: event stream confirmed flowing (first event id=\(event))", module: "MCDetect")
        }
      }
      var wid: UInt32? = nil
      if let data, dataLength >= 4 {
        wid = data.load(as: UInt32.self)
      }
      // G2 薄处理（原回调线程，零 IPC 零主线程）：
      // - 811 单个创建（点击时的 tooltip/焦点框）→ 只计数，不做任何事；
      //   突发 ≥3 个/150ms（MC 打开的特征，雷达实证 8 连发）才进主线程做
      //   level + watch list。
      // - 815/816 仅当窗口在 watch list 才进主线程（普通窗切换层级零处理）。
      switch e {
      case .windowCreated:
        shared.noteCreatedOnCallbackThread(wid: wid)
        return
      case .windowOrderedIn:
        // 第三通道（815 直判）：**不再要求已在 watch list**——MC 覆盖窗升层
        // 晚于创建、811 后才 opt-in 的窗，其 815 直接进主线程做 level 2–19 查询
        // 命中即发 MC 信号（覆盖「升层晚于创建」的漏检形态）
        break
      case .windowOrderedOut:
        guard let wid, shared.isWatched(wid) else { return }
      default:
        break
      }
      DispatchQueue.main.async {
        shared.pendingWid = wid
        shared.handle(e)
        shared.pendingWid = nil
      }
    }
    // G2（2026-09-22 点击零功耗）：不注册 804（destroyed）——MC 关闭用覆盖窗 816
    // 检测，804 只是点击时临时窗（tooltip/焦点框）的噪声。实测每次点击一对 811+804。
    for e in [WsEvent.windowCreated, .windowOrderedIn,
              .windowOrderedOut, .spaceCurrentChanged, .activeSpaceChanged] {
      _ = registerProc(CGS_CONNECTION, notifyProc, e.rawValue, nil)
    }
    optInAtLeastOneWindow()
    MCWindowSignal.shared.probe()
    refreshWatchList()
    if !screenObserverInstalled {
      screenObserverInstalled = true
      NotificationCenter.default.addObserver(
        self,
        selector: #selector(handleScreenParametersChanged),
        name: NSApplication.didChangeScreenParametersNotification,
        object: nil
      )
    }
    Logger.info("WindowServerEvents: notify procs registered on cid \(CGS_CONNECTION)", module: "MCDetect")
  }

  private var screenObserverInstalled = false

  @objc private func handleScreenParametersChanged() {
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
      self?.refreshWatchList()
    }
  }

  /// 事件流的锚点窗口（自建 1×1 无边框窗，保证 wid 合法——app 的第一个窗口可能是
  /// 状态栏等特殊窗口，SkyLight opt-in 会陷阱，2026-09-18 实测）
  private var anchorWindow: NSWindow?

  /// opt-in 至少一个窗口（事件流的开关，实测跳过连 811 都收不到）。
  /// 用自建锚点窗口（wid 保证合法）。
  func optInAtLeastOneWindow() {
    guard let request = loadSkyLightSymbols().request else {
      Logger.info("WindowServerEvents: SLSRequestNotificationsForWindows unavailable — event stream off", module: "MCDetect")
      return
    }
    if anchorWindow == nil {
      let w = NSWindow(contentRect: NSRect(x: -20, y: -20, width: 1, height: 1),
                       styleMask: .borderless, backing: .buffered, defer: false)
      w.isOpaque = false
      w.backgroundColor = .clear
      w.hasShadow = false
      w.ignoresMouseEvents = true
      w.isReleasedWhenClosed = false
      w.isExcludedFromWindowsMenu = true
      w.animationBehavior = .none
      // 必须避开普通层(0)与 MC 覆盖层区间(2–19)，并标为 .transient/.ignoresCycle，
      // 防止调度中心把 1×1 事件流锚点窗当成「工具箱」普通窗口显示图标
      w.level = NSWindow.Level(rawValue: EdgeDockWindowLevels.overlay)
      w.collectionBehavior = [.canJoinAllSpaces, .stationary, .transient, .ignoresCycle]
      w.alphaValue = 0.01
      w.orderFrontRegardless()
      anchorWindow = w
    }
    guard let anchor = anchorWindow, anchor.windowNumber > 0 else {
      Logger.info("WindowServerEvents: anchor window unavailable", module: "MCDetect")
      return
    }
    let wid = CGWindowID(UInt32(anchor.windowNumber))
    let pointer = UnsafeMutablePointer<CGWindowID>.allocate(capacity: 1)
    pointer.initialize(to: wid)
    defer { pointer.deinitialize(count: 1); pointer.deallocate() }
    let status = request(CGS_CONNECTION, pointer, 1)
    Logger.info("WindowServerEvents: opted in wid \(wid) (status=\(status.rawValue))", module: "MCDetect")
  }

  // MARK: - 事件处理（主队列）
  //
  // 2026-09-22 事件雷达实证（macOS 27.0）：MC 打开瞬间 WM 创建 8 个覆盖窗，
  // 811 创建事件**连接级到达**（data = 4 字节窗口 ID）；但覆盖窗升到 layer
  // 16–19 在创建之后，815 ordered-in 只投递给已 opt-in 窗口。因此：
  //   811 到达 → level 查询命中 16–19 → 直接发 MC 信号；
  //              未命中（尚未升层）→ 该窗口加入 watch list → 后续 815 到达再查。
  private func handle(_ e: WsEvent) {
    // 事件 data 前 4 字节 = 窗口 ID（雷达实证）
    switch e {
    case .spaceCurrentChanged, .activeSpaceChanged:
      // 需求 6（2026-09-24）：wasIdle 门闩只用于去抖抑制（合并 0.5s 内的切换风暴），
      // **不得吞掉 MC 激活期内的桌面切换**——MC 激活时切桌面照发前沿信号 +
      // surfacesChanged（检测器侧据此清旧快照并重建新桌面窗口列表）。
      let now = ProcessInfo.processInfo.systemUptime
      let wasIdle = now >= spaceTransitionUntil
      let mcActive = mcActiveProvider?() ?? false
      spaceTransitionUntil = now + 0.5
      if wasIdle || mcActive {
        onSpaceTransitionLeadingEdge?()
        surfacesChanged()
      }
    case .windowCreated, .windowDestroyed, .windowOrderedIn, .windowOrderedOut:
      var surfaceRelevant = (pendingWid == nil)
      if let wid = pendingWid {
        // level 查询用主连接（CGS_CONNECTION）——回调 cid 是窗口所属进程连接
        let levelResult = MCWindowSignal.shared.mcLayerWindowLevel(cid: CGS_CONNECTION, wid: wid)
        if levelResult == true, isHostMCOverlayWindow(wid: wid) {
          // 第三通道：815 ordered-in + 宿主校验 + level 2–19 命中 → 直接发 MC 信号
          // 同时将该 wid 固定为宿主持久监听，避免 45s TTL 过期后丢失复用窗口的 815
          watchLock.lock()
          hostWatchedWids.insert(wid)
          watchLock.unlock()
          Logger.info("MC 覆盖窗命中（event=\(e.rawValue) wid=\(wid)）→ MC 信号", module: "MCDetect")
          onMCOverlayWindowSignal?()
          return
        }
        if e == .windowCreated {
          let hosts = hostPids
          var nonHostConfirmed = false
          if !hosts.isEmpty, let descriptions = MCOverlayWindowPolicy.windowDescriptions(for: [wid]), !descriptions.isEmpty {
            nonHostConfirmed = !MCOverlayWindowPolicy.containsAnyHostWindow(in: descriptions, hostPids: hosts)
          }
          if !nonHostConfirmed {
            watchLock.lock()
            let insertAt = Date().timeIntervalSince1970
            watchedWids[wid] = insertAt
            purgeWatchListLocked(now: insertAt)
            watchLock.unlock()
            if mcActiveProvider?() == true {
              if insertAt - lastWatchListRequestAt >= 0.5 {
                lastWatchListRequestAt = insertAt
                requestWatchList()
              } else {
                scheduleWatchListRefresh()
              }
            } else {
              scheduleWatchListOptIn()
            }
          }
          surfaceRelevant = true
        } else if e == .windowOrderedIn {
          // 非 MC 窗口验过一次 level 即移出 watch list（G2 点击零功耗）
          let wasWatched: Bool = isWatched(wid)
          if wasWatched {
            watchLock.lock()
            let removedTemp = watchedWids.removeValue(forKey: wid) != nil
            watchLock.unlock()
            // MC-R2 门闩保留：idle 期不触发全量枚举（移出 watch list 本身已在
            // 内存生效；WindowServer 侧多余 opt-in 由 notifyProc 按 watch list
            // 过滤，无害）。下次 requestWatchList REPLACE 全集会自然剔除该 wid。
            if removedTemp, mcActiveProvider?() == true {
              scheduleWatchListRefresh()
            }
            surfaceRelevant = true
          }
          // 未在 watch list 的普通窗 815（应用窗切换层级）→ 零处理，不触发扫描
        } else {
          // 816 orderedOut 只投递 watched 窗（notifyProc 已过滤）
          surfaceRelevant = true
        }
      }
      guard surfaceRelevant else { return }
      if ProcessInfo.processInfo.systemUptime < spaceTransitionUntil { return }
      surfacesChanged()
    }
  }

  /// MC 激活状态提供者（检测器注入）：需求 6——MC 激活期的空间切换不被
  /// wasIdle 去抖门闩吞掉
  var mcActiveProvider: (() -> Bool)?

  /// 当前事件的窗口 ID（notifyProc 解析后暂存，主队列消费）
  private var pendingWid: UInt32?
  /// watch list（锚点 + 宿主进程窗口）；REPLACE 语义必须传全集。
  /// v7.5（ENERGY-E，2026-09-28 用户报修：打字/触控板功耗回归，9/23 版本没有）：
  /// wid → 插入时刻。MC-R3 的 idle 期 insert **没有出局机制**——0.5s 节流窗内
  /// 「创建+升层」都完成的窗口，其 815 先于 opt-in 到达 → 永远走不到 :471 的
  /// 815 移除路径；>128 prune 只剔「level 查询失败」的 wid，而 SLSGetWindowLevel
  /// 对死 wid 同样返回 success → 形同虚设。真机 9/28 实测：列表 328→360 个且
  /// 持续 +2/几秒、811 到达 35 次/分钟（G2「理论下限」被打破），REPLACE IPC 与
  /// 事件投递随列表线性膨胀 → IME 候选窗 churn（打字）与系统窗 churn 直接变成
  /// 本应用功耗。MC 覆盖窗只在创建后数秒内升层（MC-R3 兜底环场景），过期 wid
  /// 永远不可能成为覆盖窗 → 按年龄出局 + 绝对上限逐最老。
  /// 持久监听的宿主覆盖窗（WindowManager/Dock layer 2–19 复用池），不受 45s TTL 驱逐
  private var hostWatchedWids: Set<UInt32> = []
  private var watchedWids: [UInt32: TimeInterval] = [:]
  /// watch 条目年龄上限（秒）：临时窗口升层发生在创建后数秒内，45s 远超兜底环需要
  private let watchEntryTTL: TimeInterval = 45
  /// watch list 绝对上限：TTL 清扫后仍超限（极端 churn）按插入时刻逐最老
  private let watchListCap = 64

  /// TTL 清扫 + 超限逐最老。锁内调用。
  private func purgeWatchListLocked(now: TimeInterval) {
    if watchedWids.count > watchListCap / 2 {
      watchedWids = watchedWids.filter { now - $0.value < watchEntryTTL }
    }
    if watchedWids.count > watchListCap {
      let overflow = watchedWids.count - watchListCap
      let oldest = watchedWids.sorted { $0.value < $1.value }.prefix(overflow)
      for (wid, _) in oldest { watchedWids.removeValue(forKey: wid) }
    }
  }
  private var lastWatchListRequestAt: TimeInterval = 0
  private var watchListRefreshWork: DispatchWorkItem?
  /// MC-R3 增量 opt-in 的合并节流工作项（与全量枚举刷新的 work item 分离）
  private var optInWork: DispatchWorkItem?

  /// MC-R3：增量 opt-in 的合并节流（0.5s）。**纯 IPC**（requestWatchList 只把
  /// watchedWids 全集 REPLACE 给 WindowServer，不做 CGWindowList 枚举），因此
  /// 不受 mcActive 门闩拦截——idle 期 811 未命中（覆盖窗尚未升层）时必须立即
  /// opt-in，后续 815 才会投递，兜底环才能闭合。功耗仍为 0：只在真实 811/815
  /// 事件触发时发生（有界），空闲期无任何周期性枚举。
  private func scheduleWatchListOptIn() {
    let now = Date().timeIntervalSince1970
    if now - lastWatchListRequestAt >= 0.5 {
      // 未在节流窗内：立即 opt-in（兜底环要求 815 前完成 opt-in，不延迟）
      lastWatchListRequestAt = now
      requestWatchList()
    } else if optInWork == nil {
      // 节流窗内：合并为一次延迟 opt-in（不丢 wid，只推迟 IPC）
      let work = DispatchWorkItem { [weak self] in
        guard let self else { return }
        self.optInWork = nil
        self.lastWatchListRequestAt = Date().timeIntervalSince1970
        self.requestWatchList()
      }
      optInWork = work
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }
  }

  /// 合并节流的 watch list 刷新（0.5s 窗口内多次 811 只打一次 IPC）。
  /// MC-R2 门闩：触发时再验 MC 激活——idle 期排入的延迟刷新不执行全量枚举+IPC。
  private func scheduleWatchListRefresh() {
    guard watchListRefreshWork == nil else { return }
    let work = DispatchWorkItem { [weak self] in
      guard let self else { return }
      self.watchListRefreshWork = nil
      guard self.mcActiveProvider?() == true else { return }
      self.lastWatchListRequestAt = Date().timeIntervalSince1970
      self.requestWatchList()
    }
    watchListRefreshWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
  }

  /// 按 watch list 全集 opt-in（REPLACE 语义：只传增量会静默其余窗口，alt-tab 实测）
  private func requestWatchList() {
    guard let request = loadSkyLightSymbols().request else { return }
    watchLock.lock()
    var unionWids = Set(watchedWids.keys).union(hostWatchedWids)
    if let anchor = anchorWindow, anchor.windowNumber > 0 {
      unionWids.insert(CGWindowID(UInt32(anchor.windowNumber)))
    }
    var wids = Array(unionWids)
    watchLock.unlock()
    guard !wids.isEmpty else { return }
    let status = wids.withUnsafeMutableBufferPointer { ptr -> CGError in
      request(CGS_CONNECTION, ptr.baseAddress!, Int32(ptr.count))
    }
    Logger.info("watch list 已更新（\(wids.count) 个，status=\(status.rawValue)）", module: "MCDetect")
  }

  /// MC-R2 会话终止看门狗用：watched wids + 宿主覆盖窗只读快照（≤max 个，主线程调用）。
  /// 只取叶子 wid 值，不暴露 live 数据。
  func watchedWidsSnapshot(max: Int = 48) -> [UInt32] {
    watchLock.lock()
    defer { watchLock.unlock() }
    var merged = Array(hostWatchedWids)
    for wid in watchedWids.keys where !hostWatchedWids.contains(wid) {
      merged.append(wid)
    }
    return Array(merged.prefix(max))
  }

  /// 合并节流：事件风暴只触发一次廉价检查；间隔由动态提供者决定
  private func surfacesChanged() {
    let interval = surfacesIntervalProvider?() ?? minSurfacesInterval
    let now = Date().timeIntervalSince1970
    guard now - lastSurfacesHandledAt >= interval else {
      surfacesWorkItem?.cancel()
      let work = DispatchWorkItem { [weak self] in self?.surfacesChanged() }
      surfacesWorkItem = work
      DispatchQueue.main.asyncAfter(deadline: .now() + interval, execute: work)
      return
    }
    lastSurfacesHandledAt = now
    onSurfacesChanged?()
  }
}
