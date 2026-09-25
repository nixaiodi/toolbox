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

  private var started = false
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
  fileprivate func noteCreatedOnCallbackThread(wid: UInt32?) {
    tsLock.lock()
    defer { tsLock.unlock() }
    burstTimestamps.append(ProcessInfo.processInfo.systemUptime)
    if let wid { burstWids.append(wid) }
    if burstTimestamps.count > 8 {
      let drop = burstTimestamps.count - 8
      burstTimestamps.removeFirst(drop)
      if burstWids.count > drop { burstWids.removeFirst(drop) }
    }
    // 双通道突发（DOT-2c）：
    // A) 全局 5 个/100ms——单屏 MC 实证能打中（21:48 日志）
    // B) 宿主窗 2 个/150ms——少窗形态兜底
    // 任一条成立即发信号，不再因通道互斥漏检。
    let n = burstTimestamps.count
    let globalBurst = n >= 5 && burstTimestamps[n - 1] - burstTimestamps[n - 5] <= 0.1
    let hostBurstReady = n >= 2 && burstTimestamps[n - 1] - burstTimestamps[0] <= 0.15
    if !globalBurst && !hostBurstReady { return }
    let wids = burstWids
    let hitGlobal = globalBurst
    burstTimestamps.removeAll()
    burstWids.removeAll()
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      let hostHit = self.burstLooksLikeHostWindows(wids)
      guard hitGlobal || hostHit else {
        Logger.debug("Burst ignored (not host, n=\(wids.count))", module: "MCDetect")
        return
      }
      Logger.info("宿主窗突发 global=\(hitGlobal) host=\(hostHit) n=\(wids.count) → MC 立即探测", module: "MCDetect")
      self.refreshWatchList()
      self.onMCOverlayBurstLikely?()
    }
  }

  /// 突发 wid 是否属于 MC 宿主（WM/Dock）——IME/应用窗不算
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
    return watchedWids.contains(wid)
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

  /// 811 突发确认时调用：**枚举宿主进程全部窗口（含屏外）并全量 opt-in**——
  /// 覆盖突发里前几个创建的窗口（逐个累加会漏，红点失效真机复现）。
  func refreshWatchList() {
    guard let request = loadSkyLightSymbols().request else { return }
    let hosts = hostPids
    guard !hosts.isEmpty, let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] else {
      return
    }
    var wids: [CGWindowID] = []
    if let anchor = anchorWindow, anchor.windowNumber > 0 {
      wids.append(CGWindowID(UInt32(anchor.windowNumber)))
    }
    for w in list {
      guard let pid = w[kCGWindowOwnerPID as String] as? pid_t, hosts.contains(pid),
            let num = w[kCGWindowNumber as String] as? Int else { continue }
      wids.append(CGWindowID(UInt32(num)))
    }
    guard !wids.isEmpty else { return }
    watchLock.lock()
    watchedWids = Set(wids)
    watchLock.unlock()
    let status = wids.withUnsafeMutableBufferPointer { ptr -> CGError in
      request(CGS_CONNECTION, ptr.baseAddress!, Int32(ptr.count))
    }
    Logger.info("watch list 已更新（\(wids.count) 个宿主窗口，status=\(status.rawValue)）", module: "MCDetect")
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

    guard let registerProc = loadSkyLightSymbols().register else {
      Logger.info("WindowServerEvents: SkyLight symbols unavailable — event stream off, polling fallback", module: "MCDetect")
      return
    }
    let notifyProc: CGSConnectionNotifyProc = { event, data, dataLength, _, _ in
      guard let e = WsEvent(rawValue: event), let shared = WindowServerEvents.sharedForCallback else { return }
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
      case .windowOrderedIn, .windowOrderedOut:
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
    requestWatchList()
    Logger.info("WindowServerEvents: notify procs registered on cid \(CGS_CONNECTION)", module: "MCDetect")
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
      let wasIdle = ProcessInfo.processInfo.systemUptime >= spaceTransitionUntil
      spaceTransitionUntil = ProcessInfo.processInfo.systemUptime + 0.5
      if wasIdle {
        onSpaceTransitionLeadingEdge?()
        surfacesChanged()
      }
    case .windowCreated, .windowDestroyed, .windowOrderedIn, .windowOrderedOut:
      if let wid = pendingWid {
        // level 查询用主连接（CGS_CONNECTION）——回调 cid 是窗口所属进程连接
        let levelResult = MCWindowSignal.shared.mcLayerWindowLevel(cid: CGS_CONNECTION, wid: wid)
        if levelResult == true {
          Logger.debug("MC 覆盖窗命中（event=\(e.rawValue) wid=\(wid)）→ MC 信号", module: "MCDetect")
          onMCOverlayWindowSignal?()
          return
        }
        if e == .windowCreated {
          watchLock.lock()
          watchedWids.insert(wid)
          var pruneList = false
          if watchedWids.count > 128 { pruneList = true }
          watchLock.unlock()
          if pruneList {
            watchLock.lock()
            watchedWids = watchedWids.filter {
              MCWindowSignal.shared.mcLayerWindowLevel(cid: CGS_CONNECTION, wid: $0) != nil
            }
            watchLock.unlock()
          }
          let now = Date().timeIntervalSince1970
          if now - lastWatchListRequestAt >= 0.5 {
            lastWatchListRequestAt = now
            requestWatchList()
          } else {
            scheduleWatchListRefresh()
          }
        } else if levelResult == false {
          // G2（点击零功耗）：非 MC 窗口验过一次 level 即移出 watch list
          watchLock.lock()
          let removed = watchedWids.remove(wid) != nil
          watchLock.unlock()
          if removed {
            scheduleWatchListRefresh()
          }
        }
      }
      if ProcessInfo.processInfo.systemUptime < spaceTransitionUntil { return }
      surfacesChanged()
    }
  }

  /// 当前事件的窗口 ID（notifyProc 解析后暂存，主队列消费）
  private var pendingWid: UInt32?
  /// watch list（锚点 + 宿主进程窗口）；REPLACE 语义必须传全集
  private var watchedWids: Set<UInt32> = []
  private var lastWatchListRequestAt: TimeInterval = 0
  private var watchListRefreshWork: DispatchWorkItem?

  /// 合并节流的 watch list 刷新（0.5s 窗口内多次 811 只打一次 IPC）
  private func scheduleWatchListRefresh() {
    guard watchListRefreshWork == nil else { return }
    let work = DispatchWorkItem { [weak self] in
      guard let self else { return }
      self.watchListRefreshWork = nil
      self.lastWatchListRequestAt = Date().timeIntervalSince1970
      self.requestWatchList()
    }
    watchListRefreshWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
  }

  /// 按 watch list 全集 opt-in（REPLACE 语义：只传增量会静默其余窗口，alt-tab 实测）
  private func requestWatchList() {
    guard let request = loadSkyLightSymbols().request else { return }
    var wids = Array(watchedWids)
    if let anchor = anchorWindow, anchor.windowNumber > 0 {
      let a = CGWindowID(UInt32(anchor.windowNumber))
      if !wids.contains(a) { wids.insert(a, at: 0) }
    }
    guard !wids.isEmpty else { return }
    let status = wids.withUnsafeMutableBufferPointer { ptr -> CGError in
      request(CGS_CONNECTION, ptr.baseAddress!, Int32(ptr.count))
    }
    Logger.info("watch list 已更新（\(wids.count) 个，status=\(status.rawValue)）", module: "MCDetect")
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
