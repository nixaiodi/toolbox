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

  private var started = false
  nonisolated(unsafe) static var sharedForCallback: WindowServerEvents?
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
    let notifyProc: CGSConnectionNotifyProc = { event, _, _, _, _ in
      guard let e = WsEvent(rawValue: event), let shared = WindowServerEvents.sharedForCallback else { return }
      DispatchQueue.main.async {
        shared.handle(e)
      }
    }
    for e in [WsEvent.windowCreated, .windowDestroyed, .windowOrderedIn,
              .windowOrderedOut, .spaceCurrentChanged, .activeSpaceChanged] {
      _ = registerProc(CGS_CONNECTION, notifyProc, e.rawValue, nil)
    }
    optInAtLeastOneWindow()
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
  private func handle(_ e: WsEvent) {
    switch e {
    case .spaceCurrentChanged, .activeSpaceChanged:
      // 风暴静默：切换期间忽略 create/destroy（瞬时动画/快照窗口噪声）
      let wasIdle = ProcessInfo.processInfo.systemUptime >= spaceTransitionUntil
      spaceTransitionUntil = ProcessInfo.processInfo.systemUptime + 0.5
      if wasIdle {
        onSpaceTransitionLeadingEdge?()   // 前沿 ~3ms：切空间可能关闭 MC，立即探测
        surfacesChanged()
      }
    case .windowCreated, .windowDestroyed, .windowOrderedIn, .windowOrderedOut:
      if ProcessInfo.processInfo.systemUptime < spaceTransitionUntil { return }   // 风暴静默
      surfacesChanged()
    }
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
