// Copyright 2026 Toolbox. All rights reserved.
//
// WindowServerEvents.swift
// SkyLight（CGS）连接通知：窗口创建/销毁/进出层事件的纯事件源
//
// 为什么用它（2026-09-18 调研实证）：
// - macOS 26/27 的 Mission Control 由 com.apple.WindowManager 进程渲染，打开时
//   创建大量覆盖窗口、关闭时销毁——窗口 create/destroy 事件必然流动。
// - 覆盖层判据（mac-mouse-fix PR#1875，macOS 27.0 实测）：WM 进程持有 layer 16–19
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
  /// MC 覆盖窗命中（layer 16–19，811/815 单窗口级查询）——主队列回调
  var onMCOverlayWindowSignal: (() -> Void)?

  private var started = false
  nonisolated(unsafe) static var sharedForCallback: WindowServerEvents?
  /// 临时诊断计数
  nonisolated(unsafe) static var diag811 = 0
  nonisolated(unsafe) static var diag815 = 0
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
      // 临时诊断：窗口事件计数（验证鼠标移动时的事件风暴来源）
      if e == .windowCreated { WindowServerEvents.diag811 += 1 }
      else if e == .windowOrderedIn || e == .windowOrderedOut { WindowServerEvents.diag815 += 1 }
      var wid: UInt32? = nil
      if let data, dataLength >= 4 {
        wid = data.load(as: UInt32.self)
      }
      DispatchQueue.main.async {
        shared.pendingWid = wid
        shared.handle(e)
        shared.pendingWid = nil
      }
    }
    for e in [WsEvent.windowCreated, .windowDestroyed, .windowOrderedIn,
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
        if MCWindowSignal.shared.mcLayerWindowLevel(cid: CGS_CONNECTION, wid: wid) == true {
          Logger.info("MC 覆盖窗命中（event=\(e.rawValue) wid=\(wid)）→ MC 信号", module: "MCDetect")
          onMCOverlayWindowSignal?()
          return
        }
        if e == .windowCreated {
          // 811 创建事件加入 watch list（REPLACE 语义：传全集）→ 收它的 815/816
          // 升降层事件。⚠ requestWatchList 是 IPC——鼠标划过 UI 时 tooltip 等
          // 窗口创建会形成 811 风暴，必须节流（2026-09-22 真机「晃动鼠标费电」归因）。
          watchedWids.insert(wid)
          if watchedWids.count > 128 {
            watchedWids = watchedWids.filter {
              MCWindowSignal.shared.mcLayerWindowLevel(cid: CGS_CONNECTION, wid: $0) != nil
            }
          }
          let now = Date().timeIntervalSince1970
          if now - lastWatchListRequestAt >= 0.5 {
            lastWatchListRequestAt = now
            requestWatchList()
          } else {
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
  private var wmPID: pid_t {
    NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.WindowManager").first?.processIdentifier ?? 0
  }
  private var dockPID: pid_t {
    NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first?.processIdentifier ?? 0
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
