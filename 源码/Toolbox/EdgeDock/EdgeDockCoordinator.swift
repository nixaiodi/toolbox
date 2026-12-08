// Copyright 2026 Toolbox. All rights reserved.
//
// EdgeDockCoordinator.swift
// EdgeDock feature orchestrator
//
// Window hiding strategy (based on SideBar project):
// - Move window to "visualHidden" position (1px off-screen on docked side)
// - Set alpha to 0.01 via CGSSetWindowAlpha (makes it truly invisible)
// - Do NOT shrink to 1×1 (causes issues, alpha alone is sufficient)
// - "deepHidden" at 20000px used for initial dock before settling to visualHidden

import AppKit
import Combine
import CoreGraphics

// MARK: - Private APIs

@_silgen_name("CGSMainConnectionID")
func CGSMainConnectionID() -> CInt

@_silgen_name("CGSSetWindowAlpha")
func CGSSetWindowAlpha(_ cid: CInt, _ wid: CInt, _ alpha: Float) -> CGError


// MARK: - Identified Window (during drag)

private struct IdentifiedWindow {
  let pid: pid_t
  let windowID: CGWindowID
  let axElement: AXUIElement
  let bundleID: String
  let appName: String
  let windowTitle: String
}

// MARK: - Persisted Session
// 记录结构已拆到 EdgeDockPersistedSession.swift（便于对"旧记录可解码"做回归测试）。

// MARK: - Coordinator

class EdgeDockCoordinator {

  // MARK: - Sessions (all access must be on main thread)
  private var sessions: [String: EdgeDockSession] = [:]

  /// 确保在主线程访问 sessions（防止竞态条件）
  private func assertOnMainThread() {
    precondition(Thread.isMainThread, "EdgeDockCoordinator.sessions must be accessed on main thread")
  }

  // MARK: - NSEvent Monitor
  private var eventMonitor: Any?
  /// 仅在拖拽进行中临时挂载的 mouseUp 监听（空闲零开销）
  private var dragUpMonitor: Any?
  private var cancellables = Set<AnyCancellable>()

  // MARK: - Overlays (one per screen edge)
  private var leftOverlay: EdgeDockOverlayWindow?
  private var rightOverlay: EdgeDockOverlayWindow?
  private let orbController = EdgeDockOrbController()

  private var isOrbDisplayMode: Bool {
    EdgeDockDisplayMode.from(settingsService.edgeDockDisplayMode) == .floatingOrb
  }

  // MARK: - Dependencies
  private let settingsService: SettingsService

  // MARK: - Drag State
  private var isDragging = false
  private var hasWindowMoved = false
  private var draggedWindow: IdentifiedWindow?
  private var initialWindowPosition: CGPoint?
  private var preDockFrame: NSRect?       // Window position before drag started
  private var preDockFrameCaptured = false
  private var positionPollingTimer: Timer?
  private var currentEdgeInfo: (edge: String, screen: NSScreen)?
  private var isDockReady = false                    // Mouse within dockDistance (release will dock)
  private var readyEdgeInfo: (edge: String, screen: NSScreen)? // Edge detected at dockDistance

  // MARK: - Drag Indicator
  private let dragIndicator = EdgeDockDragIndicator()

  // MARK: - Peek State
  /// 当前处于呼出态（peek 或锁定呼出）的会话集合（v2 支持多窗同时呼出）。
  private var peekedSessionIDs: Set<String> = []
  /// peek 动画器按会话 key 一窗一个：EdgeDockAnimator.animateSmoothX 入口即
  /// cancelAnimation()，单实例会让多窗并发 peek 互相取消（BUG-13）。
  /// 模式与 restoreAnimators 一致；条目在 unpeek 结束或动画完成后移除，防积累。
  private var peekAnimators: [String: EdgeDockAnimator] = [:]
  private var restoreAnimators: [CGWindowID: EdgeDockAnimator] = [:]
  
  // MARK: - Lock State
  private var lockedSessionIDs: Set<String> = []
  private var lockOrder: [String] = [] // Tracks order of locked sessions (for z-order)
  private var targetSessionID: String? // Session targeted by user click (for hotkey)
  private var lockedDragSessionID: String? // Session being dragged while locked
  private var appTerminationObserver: NSObjectProtocol?
  private var screenChangeObserver: NSObjectProtocol?
  private var lastReconcileTime: Date = .distantPast

  // MARK: - Auto-Hide Timer (2s)

  // MARK: - Mutual Exclusion
  private var isMCActive = false

  // MARK: - Persistence
  private let persistenceKey = "com.toolbox.edgeDock.v2.sessions"

  // MARK: - Configuration
  private static let approachDistance: CGFloat = 60
  private static let dockDistance: CGFloat = 5
  /// 锁定窗口解锁阈值：拖拽期间窗口边缘距屏幕边缘超过此距离 → 解除吸附+锁定。
  /// 判定基准是「窗口实际位移后的位置」，不是鼠标位置（鼠标判定曾导致点击
  /// 已呼出的锁定窗口即被解锁，2026-09-03 用户反馈）。
  private static let unlockDistance: CGFloat = 40
  private let titleBarHeight: CGFloat = 60
  private let pollingInterval: TimeInterval = 0.03
  private let ignoredBundleIDs: Set<String> = ["com.apple.dock", "com.apple.finder", "com.toolbox.app"]
  private let deepHideOffset: CGFloat = 20000
  private var hideSettleWork: [CGWindowID: DispatchWorkItem] = [:]
  private var hideSettleGeneration: [CGWindowID: UInt] = [:]
  /// 吸附顺序计数器（P1-9）：colorIndex 会回收复用，不能用来判断"最新"。
  private var dockSequenceCounter: UInt64 = 0

  /// 分配下一个吸附序号（进程内单调递增；重启恢复时按持久化顺序依次分配）
  private func nextDockSequence() -> UInt64 {
    dockSequenceCounter &+= 1
    return dockSequenceCounter
  }

  // MARK: - Init

  init(settingsService: SettingsService) {
    self.settingsService = settingsService
  }

  // MARK: - Install / Uninstall

  func install() {
    // 安装全局 NSEvent Monitor（被动事件驱动：仅鼠标操作时唤醒，idle 时不耗 CPU）
    activate()

    leftOverlay = EdgeDockOverlayWindow(edge: "left")
    rightOverlay = EdgeDockOverlayWindow(edge: "right")
    bindOverlayCallbacks()
    bindOrbCallbacks()

    recoverPersistedSessions()

    // 监听应用退出，清理对应的 EdgeDock session
    appTerminationObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main
    ) { [weak self] notification in
      guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
      self?.handleAppTerminated(pid: app.processIdentifier)
    }

    // 监听显示器热插拔：外接/拔掉显示器时迁移吸附窗口到正确屏幕
    screenChangeObserver = NotificationCenter.default.addObserver(
      forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
    ) { [weak self] _ in
      // 延迟 300ms 等 AppKit 完成窗口重排
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
        self?.reconcileScreens()
      }
    }

    // 监听「启用窗口吸附」和「暂停」开关变化，立即生效
    settingsService.$enableEdgeDock
      .dropFirst()
      .removeDuplicates()
      .receive(on: DispatchQueue.main)
      .sink { [weak self] enabled in
        guard let self else { return }
        if !enabled {
          self.resetDragState()
          self.restoreAllWindows()
        }
        self.rebuildEventMonitor()
      }
      .store(in: &cancellables)

    settingsService.$isPaused
      .dropFirst()
      .removeDuplicates()
      .receive(on: DispatchQueue.main)
      .sink { [weak self] paused in
        guard let self else { return }
        if paused {
          self.resetDragState()
          self.orbController.closeBubble()
        }
        self.rebuildEventMonitor()
      }
      .store(in: &cancellables)

    settingsService.$edgeDockDisplayMode
      .dropFirst()
      .removeDuplicates()
      .receive(on: DispatchQueue.main)
      .sink { [weak self] _ in
        self?.refreshPresentationForModeChange()
      }
      .store(in: &cancellables)

    Logger.info("EdgeDock coordinator installed (v2.1, recovered \(sessions.count) sessions)", module: "EdgeDock")
  }

  /// MC 激活时 / 需要监听时：安装 NSEvent Monitor
  func activate() {
    rebuildEventMonitor()
    Logger.info("EdgeDock event monitor refreshed", module: "EdgeDock")
  }

  /// MC 退出时：按需收窄/移除 NSEvent Monitor
  func deactivate() {
    rebuildEventMonitor()
    resetDragState()
    Logger.info("EdgeDock monitor rebuilt after MC inactive", module: "EdgeDock")
  }

  /// 是否需要监听 flagsChanged（fn 预览 / MC / 拖拽修饰键）。
  /// 无吸附会话且非 MC/拖拽时**不**监听——打字按 Shift/⌘ 不会唤醒本进程。
  private var needsFlagsChangedListening: Bool {
    if isMCActive || isDragging { return true }
    return sessions.values.contains { $0.isSnapped }
  }

  /// 按当前状态重建全局监听：鼠标事件在功能开启时始终需要（拖拽吸附）；
  /// flagsChanged 仅在真正需要时才进掩码（打字零功耗）。
  func rebuildEventMonitor() {
    if let monitor = eventMonitor {
      NSEvent.removeMonitor(monitor)
      eventMonitor = nil
    }
    guard settingsService.enableEdgeDock, !settingsService.isPaused else {
      updateAppActivationObserver()
      return
    }

    // G2（2026-09-22 点击零功耗）：只听 leftMouseDragged——纯点击（Down+Up 无移动）
    // 零唤醒；开始拖拽窗口时才临时挂载 leftMouseUp 监听松手。
    var mask: NSEvent.EventTypeMask = [.leftMouseDragged]
    if needsFlagsChangedListening {
      mask.insert(.flagsChanged)
    }
    eventMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
      self?.handleNSEvent(event)
    }
    Logger.info(
      "EdgeDock NSEvent monitor installed (flagsChanged=\(needsFlagsChangedListening), sessions=\(sessions.count))",
      module: "EdgeDock"
    )
    updateAppActivationObserver()
  }

  /// EDGE-MULTI-1：我们自己 activate 目标应用时留下的标记。
  /// 激活通知命中它 → 抑制「同 bundle 全部召回」，避免点一条线把其它吸附窗一起呼出。
  /// 由观察者消费（读取后立即置 nil）；时间窗见 EdgeDockActivationGate。
  private var selfActivation: EdgeDockActivationGate.SelfActivation?

  /// 标记「这次应用激活是我们自己发的」：激活观察者命中同 bundle 时抑制全量召回。
  private func markSelfActivation(bundleID: String) {
    selfActivation = EdgeDockActivationGate.SelfActivation(
      bundleID: bundleID,
      at: CFAbsoluteTimeGetCurrent()
    )
  }

  /// G2（点击零功耗）：didActivateApplication 只在**有吸附窗**时通过共用中心订阅——
  /// 无吸附窗时 A→B 切应用零唤醒；有吸附窗时保留召回（Dock 图标/MC/⌘Tab 覆盖）。
  private var isObservingAppActivation = false
  private func updateAppActivationObserver() {
    let shouldObserve = settingsService.enableEdgeDock && !settingsService.isPaused && sessions.values.contains { $0.isSnapped }
    if shouldObserve {
      guard !isObservingAppActivation else { return }
      isObservingAppActivation = true
      WorkspaceLifecycleHub.shared.acquireAppActivation(owner: "edgeDock.snapped") { [weak self] app in
        guard let self,
              let bid = app.bundleIdentifier,
              bid != Bundle.main.bundleIdentifier else { return }
        // EDGE-MULTI-1：peekWindow 为了让呼出窗口到最前会 activate 目标应用，
        // 由此产生的激活通知若照常召回，会把同一应用其它仍在吸附的窗口一起呼出
        // （李工 2026-10-22 报修：多个 Chrome/ADSPower 窗口吸附后，点一条线弹别的）。
        // 自己 activate 留下的标记命中时只抑制这一次「回声」，Dock 图标/⌘Tab 不受影响。
        let pending = self.selfActivation
        let now = CFAbsoluteTimeGetCurrent()
        // 按规则回写：同 bundle 才算消费；不同 bundle 未过期时保留给随后的回声
        // （评审 P2：无条件置 nil 会被无关激活通知提前清掉，缺陷会复现）。
        self.selfActivation = EdgeDockActivationGate.remainingSelfActivation(
          after: bid, now: now, selfActivation: pending
        )
        // EDGE-DEAD-1：先消费 selfActivation，再趁激活事件顺手批量清理已关闭的僵尸会话
        self.pruneDeadSessions(reason: "app-activated")
        if self.sessions.isEmpty {
          self.selfActivation = nil
          return
        }
        guard EdgeDockActivationGate.shouldRecall(
          onActivationOf: bid,
          now: now,
          selfActivation: pending
        ) else {
          Logger.info(
            "App activation \(bid) caused by our own peek — recall suppressed",
            module: "EdgeDock"
          )
          return
        }
        // EDGE-MULTI-2：用户点「该应用自己的窗口」引起的激活不召回。
        // 否则一个应用多窗口时（Chrome 多窗口 / ADSPower 多开），点一个窗口会把
        // 其它已吸附窗口一起呼出。光标在 Dock（图标点击）或别处时保持原召回行为。
        guard EdgeDockActivationGate.shouldRecallForCursor(
          activatedPID: app.processIdentifier,
          cursorElementPID: self.cursorElementPID()
        ) else {
          Logger.info(
            "App activation \(bid) came from clicking its own window — recall skipped",
            module: "EdgeDock"
          )
          return
        }
        self.recallDockedWindows(forPID: app.processIdentifier)
      }
      Logger.info("App 激活观察者已挂载（有吸附窗，召回启用）", module: "EdgeDock")
    } else if isObservingAppActivation {
      isObservingAppActivation = false
      WorkspaceLifecycleHub.shared.releaseAppActivation(owner: "edgeDock.snapped")
      Logger.info("App 激活观察者已卸载（无吸附窗，切应用零唤醒）", module: "EdgeDock")
    }
  }

  func uninstall() {
    assertOnMainThread()
    cancellables.removeAll()
    stopPolling()
    cancelPeekAnimation()
    dragIndicator.hide(animated: false)

    lockedSessionIDs.removeAll()
    lockOrder.removeAll()
    targetSessionID = nil
    lockedDragSessionID = nil

    // Clean up observers
    if let observer = appTerminationObserver {
      NSWorkspace.shared.notificationCenter.removeObserver(observer)
      appTerminationObserver = nil
    }
    if let observer = screenChangeObserver {
      NotificationCenter.default.removeObserver(observer)
      screenChangeObserver = nil
    }
    if isObservingAppActivation {
      isObservingAppActivation = false
      WorkspaceLifecycleHub.shared.releaseAppActivation(owner: "edgeDock.snapped")
    }
    dragReleaseTimer?.invalidate()
    dragReleaseTimer = nil
    removeDragUpMonitor()

    // 移除 NSEvent Monitor
    if let monitor = eventMonitor {
      NSEvent.removeMonitor(monitor)
      eventMonitor = nil
    }

    // Restore all docked windows.
    // 退出路径必须是「同步 + 无动画」：animated 版会把窗口先写到屏幕外动画
    // 起点（slideStartX，见 :992）再靠 RunLoop 上的 Timer 滑回，而
    // applicationWillTerminate 返回后进程立即退出，Timer 一帧都不会跑——
    // 窗口会永久停在屏幕外且持久化记录已被删除（2026-09-09 P0-1）。
    // synchronous 进一步保证小米互联的 jump 分支也同步写完（该分支原本
    // 走 DispatchQueue.global().async + [weak self]，而调用方紧接着就会
    // 释放 coordinator，任务必然被 guard let self 丢弃）。
    // BUG-12：任一窗口恢复失败（无屏幕 / AX 写入被拒）时**不删**持久化记录
    // 并记 warning，下次启动 recoverPersistedSessions 还能继续恢复这些窗口。
    var restoreFailed = 0
    pruneDeadSessions(refreshOverlay: false, reason: "uninstall")
    if NSScreen.screens.isEmpty, !sessions.isEmpty { restoreFailed += 1 }
    for session in sessions.values where session.isSnapped {
      if !restoreWindowToVisible(session: session, animated: false, synchronous: true) {
        restoreFailed += 1
        Logger.warning("uninstall: 恢复失败，保留持久化记录 \(session.appName)", module: "EdgeDock")
      }
    }
    sessions.removeAll()

    selfActivation = nil
    leftOverlay?.hideOverlay()
    rightOverlay?.hideOverlay()
    leftOverlay = nil; rightOverlay = nil
    orbController.teardown()
    if restoreFailed == 0 {
      UserDefaults.standard.removeObject(forKey: persistenceKey)
    } else {
      Logger.warning("uninstall: \(restoreFailed) 个窗口恢复失败，保留持久化记录待下次启动恢复", module: "EdgeDock")
    }
    Logger.info("EdgeDock coordinator uninstalled", module: "EdgeDock")
  }

  // MARK: - Mutual Exclusion

  func setMCActive(_ active: Bool) {
    isMCActive = active
    if active {
      resetDragState()
      orbController.closeBubble()
    }
    rebuildEventMonitor()
  }

  // MARK: - Suspend / Resume (合盖休眠)

  /// 合盖时：停止所有 Timer，移除 NSEvent Monitor
  func suspend() {
    stopPolling()
    cancelPeekAnimation()
    orbController.closeBubble()
    // 合盖瞬间若正在拖拽，isDragging/draggedWindow/preDockFrame 会残留到唤醒后
    // （2026-09-09 交互瑕疵）。这里一并复位，避免唤醒后按旧状态判定吸附。
    resetDragState(hideIndicator: false)
    dragIndicator.hide(animated: false)
    if let monitor = eventMonitor {
      NSEvent.removeMonitor(monitor)
      eventMonitor = nil
    }
    Logger.info("EdgeDock suspended", module: "EdgeDock")
  }

  /// 开盖时：重新安装 NSEvent Monitor（被动事件驱动，恢复吸附可用性）
  func resume() {
    activate()
    // 重新隐藏所有已吸附的窗口（防止合盖期间系统将窗口移回屏幕内）
    for session in sessions.values where session.isSnapped {
      guard let screen = screenForSession(session) else { continue }
      let axPos = nsscreenToAXPosition(session.savedFrame.origin, windowSize: session.savedFrame.size)
      hideWindow(axElement: session.axElement, windowID: session.windowID,
                 edge: session.edge, windowWidth: session.savedFrame.width,
                 axY: axPos.y, screen: screen, bundleID: session.bundleID, pid: session.pid)
    }
    // 唤醒瞬间显示器与 WindowServer 仍在过渡，不在 didWake 同步直接删会话；
    // 延迟 1s 复查一次死窗口（同时 hideWindow 的 settle 链也会自然收尾）。
    if !sessions.isEmpty {
      DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
        self?.pruneDeadSessions(reason: "wake+1s")
      }
    }
    Logger.info("EdgeDock resumed (\(sessions.count) docked windows re-hidden)", module: "EdgeDock")
  }

  /// 恢复所有已吸附的窗口到可见状态（用于崩溃恢复或用户手动恢复）
  func restoreAllWindows() {
    assertOnMainThread()
    pruneDeadSessions(refreshOverlay: true, reason: "restore-all")
    let snappedSessions = sessions.values.filter { $0.isSnapped }
    guard !snappedSessions.isEmpty else { return }

    // BUG-11：与 uninstall() 对齐的状态清理。这是用户手动恢复/权限吊销恢复
    // 路径，动画必须全部停掉——在飞的 peek/restore Timer 会把刚恢复的窗口
    // 写回屏外，旧锁定集合会让同窗口再吸附被误判。
    cancelPeekAnimation()
    // 取消所有在飞的 restore 动画（照 restoreAnimators 字典模式逐个取消）
    for (windowID, animator) in restoreAnimators {
      animator.cancelAnimation()
      restoreAnimators.removeValue(forKey: windowID)
    }
    dragIndicator.hide(animated: false)

    // 取消各窗口的隐藏 settle 重试链：异步回调若在恢复后触发，会把刚
    // 拉回屏幕内的窗口重新写回屏幕外（2026-09-09 P1-2 同款场景）。
    for session in snappedSessions {
      cancelHideSettle(windowID: session.windowID)
    }

    // BUG-12：恢复失败（无屏幕 / AX 写入被拒）时**不删**持久化记录并记
    // warning，下次启动 recoverPersistedSessions 继续恢复。
    var restoreFailed = 0
    for session in snappedSessions {
      if !restoreWindowToVisible(session: session, animated: false) {
        restoreFailed += 1
        Logger.warning("restoreAllWindows: 恢复失败 \(session.appName)", module: "EdgeDock")
      }
    }

    // 状态复位（与 uninstall() 对齐）：锁定/呼出/目标集合全部清空，
    // 防止旧锁定集合导致同窗口再吸附时被误判为已锁定。
    peekedSessionIDs.removeAll()
    fnPeekedSessionIDs.removeAll()
    lockedSessionIDs.removeAll()
    lockOrder.removeAll()
    targetSessionID = nil
    lockedDragSessionID = nil
    sessions.removeAll()

    if restoreFailed == 0 {
      UserDefaults.standard.removeObject(forKey: persistenceKey)
    } else {
      Logger.warning("restoreAllWindows: \(restoreFailed) 个窗口恢复失败，保留持久化记录", module: "EdgeDock")
    }

    // 更新 overlay（静默：全部恢复，不播放 dock 动画）
    let edges = Set(snappedSessions.map { $0.edge })
    for edge in edges { updateOverlayForEdge(edge, animated: false) }

    Logger.info("Restored \(snappedSessions.count) docked windows", module: "EdgeDock")
  }

  /// 当前吸附的窗口数量
  var dockedWindowCount: Int {
    return sessions.values.filter { $0.isSnapped }.count
  }

  /// 检查指定窗口是否已被吸附（供 MC 悬停检测使用）
  func isWindowDocked(windowID: CGWindowID, pid: pid_t) -> Bool {
    let key = "\(pid)_\(windowID)"
    return sessions[key]?.isSnapped ?? false
  }

  /// 当已吸附窗口不在 CGWindow 屏内列表中时，用 MC 标题和宽高比解析对应 session。
  func resolveDockedWindow(thumbnailTitle: String, thumbnailBounds: CGRect) -> HoverWindow? {
    let normalizedTitle = thumbnailTitle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let thumbnailAspect = thumbnailBounds.width / max(thumbnailBounds.height, 1)

    let ranked = sessions.values.compactMap { session -> (session: EdgeDockSession, titleScore: Int, aspectDiff: CGFloat)? in
      guard session.isSnapped else { return nil }
      let windowTitle = session.windowTitle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      let appName = session.appName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

      let titleScore: Int
      if !windowTitle.isEmpty, normalizedTitle == windowTitle {
        titleScore = 100
      } else if !windowTitle.isEmpty,
                (normalizedTitle.contains(windowTitle) || windowTitle.contains(normalizedTitle)) {
        titleScore = 80
      } else if !appName.isEmpty, normalizedTitle == appName {
        titleScore = 60
      } else {
        return nil
      }

      let windowAspect = session.savedFrame.width / max(session.savedFrame.height, 1)
      return (session, titleScore, abs(windowAspect - thumbnailAspect))
    }.sorted {
      if $0.titleScore != $1.titleScore { return $0.titleScore > $1.titleScore }
      return $0.aspectDiff < $1.aspectDiff
    }

    guard let best = ranked.first else { return nil }
    if ranked.count > 1,
       ranked[1].titleScore == best.titleScore,
       abs(ranked[1].aspectDiff - best.aspectDiff) < 0.05 {
      Logger.warning("Ambiguous docked MC thumbnail: \(thumbnailTitle)", module: "EdgeDock")
      return nil
    }

    let session = best.session
    return HoverWindow(
      pid: session.pid,
      windowID: session.windowID,
      ownerName: session.appName,
      windowName: session.windowTitle.isEmpty ? nil : session.windowTitle,
      bounds: thumbnailBounds,
      bundleIdentifier: session.bundleID,
      axElement: session.axElement,
      isDocked: true
    )
  }

  /// 在 MC 中点击吸附窗口缩略图时贴边滑出并锁定（供 HighlightOverlayManager 使用）
  func peekAndLockWindow(windowID: CGWindowID, pid: pid_t) {
    assertOnMainThread()
    let key = "\(pid)_\(windowID)"
    guard !removeIfWindowDead(key: key, reason: "peek-and-lock") else { return }
    performPeekAndLockWindow(key: key)
  }

  private func performPeekAndLockWindow(key: String) {
    guard let session = sessions[key], session.isSnapped else { return }

    // 先进入锁定状态，再复用 Peek 的贴边滑出动画。
    // 不调用 lockSession()，因为它会取消正在进行的 Peek 动画。
    session.stopPeekLeaveTimer()
    session.isLocked = true
    lockedSessionIDs.insert(key)
    if !lockOrder.contains(key) { lockOrder.append(key) }
    fnPeekedSessionIDs.remove(key)

    performPeekWindow(key: key)
    session.isPeeking = true
    peekedSessionIDs.insert(key)
    updateOverlayForEdge(session.edge, animated: false)
    Logger.info("Peeked and locked docked window from MC: \(session.appName)", module: "EdgeDock")
  }

  /// 应用被激活（Dock 图标 / MC / ⌘Tab）时，呼出+锁定该应用实例未锁定的吸附窗口。
  ///
  /// EDGE-MULTI-2：召回范围从 bundle 收敛到 **同一 pid**——ADSPower 多开的每个
  /// SunBrowser 实例是独立进程、共用同一 bundle，按 bundle 召回会把别的实例的
  /// 吸附窗一起呼出（用户 2026-10-22 报修）；按 pid 才是「这一个应用实例」。
  /// 递归防护：peekAndLockWindow 先置 isLocked 再 activate，本函数触发的
  /// 激活通知到达时会话已全部锁定 → candidates 为空 → 自然 no-op。
  func recallDockedWindows(forPID pid: pid_t) {
    assertOnMainThread()
    let candidates = sessions.values.filter {
      $0.pid == pid && $0.isSnapped && !$0.isLocked
    }
    guard !candidates.isEmpty else { return }
    Logger.info(
      "App activated with docked windows — recalling \(candidates.count) for pid \(pid)",
      module: "EdgeDock"
    )
    for session in candidates {
      performPeekAndLockWindow(key: session.id)
    }
  }

  /// 光标下 AX 元素的 pid（判定「这次激活是不是用户点了该应用自己的窗口」）。
  /// 只在激活通知回调里调用（低频）；任何一步失败返回 nil，调用方保持原召回行为。
  private func cursorElementPID() -> pid_t? {
    let cgLoc = CGWindowHelpers.flippedPointToCG(NSEvent.mouseLocation)
    var element: AXUIElement?
    guard AXUIElementCopyElementAtPosition(
      AXUIElementCreateSystemWide(),
      Float(cgLoc.x), Float(cgLoc.y), &element
    ) == .success, let element else { return nil }
    var pid: pid_t = 0
    guard AXUIElementGetPid(element, &pid) == .success else { return nil }
    return pid
  }

  /// 悬停吸附窗口缩略图时脉冲对应边缘线条或悬浮球（供 AppDelegate 使用）
  func pulseLine(for windowID: CGWindowID) {
    assertOnMainThread()
    if isOrbDisplayMode {
      orbController.pulse()
      return
    }
    if let left = leftOverlay, left.currentMode == .lineStrip {
      left.pulseLine(for: windowID)
    }
    if let right = rightOverlay, right.currentMode == .lineStrip {
      right.pulseLine(for: windowID)
    }
  }

  // MARK: - NSEvent Handling

  private func handleNSEvent(_ event: NSEvent) {
    // fn 状态必须在 MC 期间也跟踪：若在这里 early-return，MC 期间松开 fn
    // 会让 isFnPressed 粘在 true，之后扫过线条就会误 peek（2026-09-17 用户反馈
    // 「点了企业微信，另一个窗口自己跑出来」）。
    if event.type == .flagsChanged {
      handleFlagsChanged(modifiers: event.modifierFlags)
    }
    guard !isMCActive else { return }
    guard !settingsService.isPaused, settingsService.enableEdgeDock else {
      if isDragging { resetDragState() }
      return
    }

    // NSEvent.mouseLocation 是 AppKit 坐标（左下角原点），转换为 CG 坐标（左上角原点）
    let cgLocation = CGWindowHelpers.flippedPointToCG(NSEvent.mouseLocation)

    // 拉回检测：吸附窗口被外部（应用自身/系统）拉回屏内时立即收回，
    // 不等用户悬停才发现（2026-09-17 日志：x=0.0 反复出现，悬停才 re-hide）。
    verifyDockedSessionsHidden()
    switch event.type {
    case .leftMouseDragged:
      // 首个 dragged ≈ mouseDown（G2：不听 Down/Up，纯点击零唤醒）
      if !isDragging {
        handleMouseDown(cgLocation: cgLocation, modifiers: event.modifierFlags)
      }
      handleMouseDragged(cgLocation: cgLocation)
      scheduleDragReleaseInference()
    default:
      break
    }
  }

  /// 松手推断（G2）：优先由临时 leftMouseUp 监听器即时响应；此处仅作兜底，
  /// 且仅当鼠标左键确已松开（pressedMouseButtons & 1 == 0）时才触发，避免拖到边缘停顿 >0.2s 被提前吸附。
  private var dragReleaseTimer: Timer?

  private func installDragUpMonitor() {
    guard dragUpMonitor == nil else { return }
    dragUpMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseUp]) { [weak self] _ in
      guard let self, self.isDragging else { return }
      self.dragReleaseTimer?.invalidate()
      self.dragReleaseTimer = nil
      let cgLocation = CGWindowHelpers.flippedPointToCG(NSEvent.mouseLocation)
      self.handleMouseUp(cgLocation: cgLocation)
    }
  }

  private func removeDragUpMonitor() {
    if let m = dragUpMonitor {
      NSEvent.removeMonitor(m)
      dragUpMonitor = nil
    }
  }

  private func scheduleDragReleaseInference() {
    dragReleaseTimer?.invalidate()
    let timer = Timer(timeInterval: 0.2, repeats: false) { [weak self] _ in
      guard let self else { return }
      self.dragReleaseTimer = nil
      guard self.isDragging else { return }
      // 鼠标左键仍按住时绝不提前触发松手吸附（防止在边缘停顿 >0.2s 窗口被拽走）
      guard (NSEvent.pressedMouseButtons & 1) == 0 else { return }
      let cgLocation = CGWindowHelpers.flippedPointToCG(NSEvent.mouseLocation)
      self.handleMouseUp(cgLocation: cgLocation)
    }
    dragReleaseTimer = timer
    RunLoop.main.add(timer, forMode: .common)
  }

  private func handleMouseDown(cgLocation: CGPoint, modifiers: NSEvent.ModifierFlags) {
    resetDragState()
    // 拖拽开始：窗口列表即将变化，使缓存失效
    CGWindowHelpers.invalidateWindowListCache()

    guard let identified = identifyWindow(at: cgLocation) else { return }
    
    // Check if clicking on a locked session
    let key = "\(identified.pid)_\(identified.windowID)"
    if lockedSessionIDs.contains(key) {
      targetSessionID = key
      // Set up drag-to-unlock tracking：仅记录按压起点，解锁判定在真实拖拽
      // 发生后按「窗口距屏幕边缘距离」进行（见 handleMouseDragged/handleMouseUp）。
      lockedDragSessionID = key
      isDragging = true
      installDragUpMonitor()
      draggedWindow = identified
      hasWindowMoved = false
      if let cgBounds = getCGWindowBounds(windowID: identified.windowID) {
        initialWindowPosition = cgBounds.origin
      }
      Logger.debug("Locked window click: \(identified.appName), drag-to-unlock enabled", module: "EdgeDock")
      return
    } else {
      targetSessionID = nil
    }
    
    guard isResizable(identified.axElement) else { return }
    guard isInTitleBar(mouseCG: cgLocation, windowID: identified.windowID) else { return }
    guard !ignoredBundleIDs.contains(identified.bundleID) else { return }

    isDragging = true
    installDragUpMonitor()
    draggedWindow = identified
    hasWindowMoved = false
    if let cgBounds = getCGWindowBounds(windowID: identified.windowID) {
      initialWindowPosition = cgBounds.origin
    }
  }
  
  private func handleMouseDragged(cgLocation: CGPoint) {
    guard isDragging, let identified = draggedWindow, let initialPos = initialWindowPosition else { return }
    
    // Drag-to-unlock：只在窗口真实移动时监听，纯点击永不解锁。
    // ① 先用窗口实际位移（阈值与普通拖拽一致 5px）区分「点击」和「拖拽」——
    //    按压抖动/无移动的点击不解锁（2026-09-03 用户反馈：点击已呼出的
    //    锁定窗口不得解除锁定）。
    // ② 解锁判定只看「窗口边缘距屏幕边缘的距离」，不看鼠标位置：呼出态窗口
    //    整体在屏幕内，窗口中部的鼠标距边缘远超阈值，旧 max(鼠标,窗口) 判定
    //    会在纯点击的第一帧 dragged 事件就误解锁。
    if let sessionID = lockedDragSessionID, let session = sessions[sessionID] {
      guard let currentBounds = getCGWindowBounds(windowID: identified.windowID) else { return }
      if !hasWindowMoved {
        let dx = abs(currentBounds.origin.x - initialPos.x)
        let dy = abs(currentBounds.origin.y - initialPos.y)
        if dx > 5 || dy > 5 { hasWindowMoved = true }
      }
      guard hasWindowMoved else { return }
      let windowDist = edgeDistance(
        forBounds: currentBounds, edge: session.edge, screenID: session.screenID, displayID: session.displayID
      )
      if windowDist > Self.unlockDistance {
        Logger.info(
          "Drag-to-unlock: \(session.appName) window \(windowDist)px from edge (> \(Int(Self.unlockDistance)))",
          module: "EdgeDock"
        )
        performDragUnlock(key: sessionID)
        resetDragState()
      }
      return
    }
    
    if !hasWindowMoved {
      if let currentBounds = getCGWindowBounds(windowID: identified.windowID) {
        let dx = abs(currentBounds.origin.x - initialPos.x)
        let dy = abs(currentBounds.origin.y - initialPos.y)
        if dx > 5 || dy > 5 { hasWindowMoved = true; startPolling() }
      }
    }
  }

  private func handleMouseUp(cgLocation: CGPoint) {
    defer { resetDragState(hideIndicator: false) }

    // 锁定窗口松手兜底：仅当本次按压期间窗口发生真实位移、且窗口边缘距屏幕
    // 边缘超过 unlockDistance 才解锁。纯点击（窗口没动）不改变锁定状态——
    // 旧版按鼠标位置判定，呼出态窗口中部鼠标距边缘远超阈值，导致点击即解锁。
    // 拖拽中途已解锁的场景（performDragUnlock 后 resetDragState）不会进入本分支。
    if let sessionID = lockedDragSessionID, let session = sessions[sessionID] {
      if hasWindowMoved, let windowID = draggedWindow?.windowID,
         let currentBounds = getCGWindowBounds(windowID: windowID) {
        let windowDist = edgeDistance(
          forBounds: currentBounds, edge: session.edge, screenID: session.screenID, displayID: session.displayID
        )
        if windowDist > Self.unlockDistance {
          Logger.info(
            "Drag-to-unlock (mouse up): \(session.appName) window \(windowDist)px from edge",
            module: "EdgeDock"
          )
          performDragUnlock(key: sessionID)
        } else {
          Logger.debug(
            "Locked window moved but still \(windowDist)px from edge, keeping locked",
            module: "EdgeDock"
          )
        }
      } else {
        Logger.debug(
          "Locked window click without real move, keeping locked: \(session.appName)",
          module: "EdgeDock"
        )
      }
      return
    }

    guard isDragging, hasWindowMoved else { return }

    // 优先使用轮询期间记录的吸附就绪状态（evaluateDragState 每 30ms 更新），
    // 未就绪时以鼠标抬起位置实时计算兜底，避免临界区抖动导致漏吸附。
    let edgeInfo: (edge: String, screen: NSScreen)?
    if isDockReady, let ready = readyEdgeInfo {
      edgeInfo = ready
    } else {
      edgeInfo = getScreenEdgeInfo(for: cgLocation, threshold: Self.dockDistance)
    }
    guard let edgeInfo else {
      dragIndicator.hide()
      return
    }
    if performDock(edge: edgeInfo.edge, screen: edgeInfo.screen) {
      dragIndicator.confirmAndHide()
      dragIndicator.showEdgeRipple(edge: edgeInfo.edge, screen: edgeInfo.screen)
      showDockTutorialIfNeeded(on: edgeInfo.screen)
    } else {
      dragIndicator.hide()
      // B-1：吸附失败不再哑剧
      ToastHUD.show("吸附失败，请重试", on: edgeInfo.screen)
    }
  }
  
  // MARK: - Function Key Gate (fn + hover = peek)

  /// fn 是否处于按下状态（用于 hover 分层与松开立即缩回）。
  private var isFnPressed = false
  /// 当前因 fn+hover 而 peek 的会话集合（不含点击/MC/Dock 锁定呼出）。
  private var fnPeekedSessionIDs: Set<String> = []

  private func handleFlagsChanged(modifiers: NSEvent.ModifierFlags) {
    let fnDown = modifiers.contains(.function)
    guard fnDown != isFnPressed else { return }
    isFnPressed = fnDown

    if fnDown {
      guard !settingsService.isPaused, settingsService.enableEdgeDock else { return }
      if !sessions.isEmpty {
        pruneDeadSessions(reason: "fn-down")
      }
      if isOrbDisplayMode {
        orbController.handleFnPressed()
      }
      // fn 按下时若正停在未锁定线条或气泡行上，立即 peek
      guard let entry = hoveredLineEntry(), !entry.isLocked else { return }
      let key = "\(entry.pid)_\(entry.windowID)"
      guard sessions[key]?.isLocked != true else { return }
      performPeekWindow(key: key)
      fnPeekedSessionIDs.insert(key)
      Logger.info("fn-down peek (hover already on line) \(entry.appName) key=\(key)", module: "EdgeDock")
    } else {
      orbController.handleFnReleased()
      if !fnPeekedSessionIDs.isEmpty {
        // 松开 fn：所有 fn 预览中的窗口立即缩回（锁定呼出不在此列）
        let keys = fnPeekedSessionIDs
        fnPeekedSessionIDs.removeAll()
        for key in keys {
          if let session = sessions[key], session.isPeeking, !session.isLocked {
            unpeekWindow(key: key)
          }
        }
      }
    }
  }

  /// overlay 当前悬停的线条 entry（由 View 在 hover 变化时回写）。
  private var currentHoveredEntry: DockedWindowEntry?
  private func hoveredLineEntry() -> DockedWindowEntry? { currentHoveredEntry }

  /// 解除锁定。
  /// - Parameter hideBack: 是否把窗口隐藏回边缘。
  ///   v2 点击灰线再次吸附时传 true；若调用方紧接着要写最终坐标（彻底 undock），
  ///   可传 false 跳过中间隐藏（避免镜像窗口可见区保护争抢，P1-1）。
  private func unlockSession(sessionID: String, hideBack: Bool = true) {
    guard let session = sessions[sessionID], session.isLocked else { return }

    session.isLocked = false
    session.isPeeking = false
    lockedSessionIDs.remove(sessionID)
    lockOrder.removeAll { $0 == sessionID }
    if targetSessionID == sessionID { targetSessionID = nil }
    fnPeekedSessionIDs.remove(sessionID)

    // Stop any in-flight peek leave timer so it doesn't interfere
    session.stopPeekLeaveTimer()

    // Clear peeked set BEFORE hiding, so overlay rebuild
    // won't trigger handleLineHover → peekWindow to re-peek this window.
    peekedSessionIDs.remove(sessionID)

    // Restore line strip color before hiding (rebuild from colored state)
    overlay(for: session.edge)?.setLineLocked(false, for: session.windowID)
    if isOrbDisplayMode {
      orbController.setLocked(false, for: session.windowID)
    }

    // Use hideWindow() (same 3-step strategy as initial dock) instead of
    // animateSmoothX(). Special windows like phone-mirror can lag behind
    // during rapid AX position changes in animation, leaving ~40px visible.
    if hideBack {
      if let screen = screenForSession(session) {
        let axSavedPos = nsscreenToAXPosition(session.savedFrame.origin, windowSize: session.savedFrame.size)
        hideWindow(axElement: session.axElement, windowID: session.windowID,
                   edge: session.edge, windowWidth: session.savedFrame.width,
                   axY: axSavedPos.y, screen: screen, bundleID: session.bundleID, pid: session.pid)
      } else {
        Logger.warning("unlockSession: 无可用屏幕，跳过隐藏回边缘", module: "EdgeDock")
      }
    }

    // Defer overlay rebuild to avoid showLineStrip() triggering mouseEntered
    // which would re-peek the window via handleLineHover → peekWindow.
    DispatchQueue.main.async { [weak self] in
      self?.updateOverlayForEdge(session.edge, animated: false)
    }

    Logger.info("Session unlocked: \(session.appName)", module: "EdgeDock")
  }
  
  // MARK: - Session Liveness (EDGE-DEAD-1)

  /// 单个窗口是否仍在 WindowServer 中存活（跨 Space / 隐身 / 最小化均判活；仅确认已销毁时判死）。
  private func isSessionWindowAlive(_ session: EdgeDockSession) -> Bool {
    let terminated = NSRunningApplication(processIdentifier: session.pid)?.isTerminated
    let probe = EdgeDockSessionLivenessPolicy.SessionProbeInput(
      key: session.id,
      pid: session.pid,
      windowID: session.windowID,
      isAppTerminated: terminated
    )
    let descriptions = EdgeDockSessionLivenessPolicy.windowDescriptions(for: [session.windowID])
    return EdgeDockSessionLivenessPolicy.deadSessionKeys(
      sessions: [probe],
      windowDescriptions: descriptions
    ).isEmpty
  }

  /// 彻底清理某个会话在 Coordinator 内的全部关联状态（防残留悬空句柄/动画器/定时任务）。
  private func cleanupSessionState(for key: String, session: EdgeDockSession) {
    session.stopPeekLeaveTimer()
    session.isLocked = false
    session.isPeeking = false
    session.isSnapped = false

    sessions.removeValue(forKey: key)
    lockedSessionIDs.remove(key)
    lockOrder.removeAll { $0 == key }
    if targetSessionID == key { targetSessionID = nil }
    if lockedDragSessionID == key ||
        (isDragging && draggedWindow?.windowID == session.windowID && draggedWindow?.pid == session.pid) {
      resetDragState()
    }
    peekedSessionIDs.remove(key)
    fnPeekedSessionIDs.remove(key)

    peekAnimators[key]?.cancelAnimation()
    peekAnimators.removeValue(forKey: key)
    restoreAnimators[session.windowID]?.cancelAnimation()
    restoreAnimators.removeValue(forKey: session.windowID)

    hideSettleWork[session.windowID]?.cancel()
    hideSettleWork.removeValue(forKey: session.windowID)
    hideSettleGeneration.removeValue(forKey: session.windowID)

    pendingRedockWork[key]?.cancel()
    pendingRedockWork.removeValue(forKey: key)
    lastGrayClick.removeValue(forKey: key)

    parkedWindowRecords.removeValue(forKey: key)
    recentRestoreTargets.removeValue(forKey: session.windowID)
    if currentHoveredEntry?.id == key { currentHoveredEntry = nil }
  }

  /// 批量清理已关闭窗口的僵尸会话；仅在确实发生清理时刷新受影响边缘、持久化与监听掩码。
  @discardableResult
  private func pruneDeadSessions(refreshOverlay: Bool = true, reason: String) -> Int {
    assertOnMainThread()
    guard !sessions.isEmpty else { return 0 }

    let snapshot = Array(sessions)
    let probes = snapshot.map { key, session in
      EdgeDockSessionLivenessPolicy.SessionProbeInput(
        key: key,
        pid: session.pid,
        windowID: session.windowID,
        isAppTerminated: NSRunningApplication(processIdentifier: session.pid)?.isTerminated
      )
    }
    let descriptions = EdgeDockSessionLivenessPolicy.windowDescriptions(
      for: snapshot.map { $0.value.windowID }
    )
    let deadKeys = EdgeDockSessionLivenessPolicy.deadSessionKeys(
      sessions: probes,
      windowDescriptions: descriptions
    )
    guard !deadKeys.isEmpty else { return 0 }

    var affectedEdges: Set<String> = []
    for (key, session) in snapshot where deadKeys.contains(key) {
      affectedEdges.insert(session.edge)
      cleanupSessionState(for: key, session: session)
      Logger.info("Pruned closed window session (\(reason)): \(session.appName) key=\(key)", module: "EdgeDock")
    }

    if refreshOverlay {
      if isOrbDisplayMode {
        updateOverlayForEdge("left", animated: false)
      } else {
        for edge in affectedEdges { updateOverlayForEdge(edge, animated: false) }
      }
    }
    savePersistence()
    rebuildEventMonitor()
    return deadKeys.count
  }

  /// 单会话交互前核验：若会话不存在或对应窗口已关闭，立即清理并返回 `true`（调用方应直接 return）。
  private func removeIfWindowDead(key: String, reason: String) -> Bool {
    assertOnMainThread()
    guard let session = sessions[key] else { return true }
    guard !isSessionWindowAlive(session) else { return false }

    let edge = session.edge
    cleanupSessionState(for: key, session: session)
    updateOverlayForEdge(edge, animated: false)
    savePersistence()
    rebuildEventMonitor()
    Logger.info("Pruned closed window session (\(reason)): \(session.appName) key=\(key)", module: "EdgeDock")
    return true
  }

  // MARK: - App Activation (show/hide highlight borders based on focus)
  
  /// 应用退出时：清理对应的 EdgeDock session，恢复窗口
  private func handleAppTerminated(pid: pid_t) {
    let terminatedSessions = Array(sessions.filter { $0.value.pid == pid && $0.value.isSnapped })
    guard !terminatedSessions.isEmpty else { return }

    let affectedEdges = Set(terminatedSessions.map { $0.value.edge })

    for (key, session) in terminatedSessions {
      restoreWindowToVisible(session: session, animated: false)
      cleanupSessionState(for: key, session: session)
      Logger.info("Session cleaned up (app terminated): \(session.appName)", module: "EdgeDock")
    }

    if isOrbDisplayMode {
      updateOverlayForEdge("left", animated: false)
    } else {
      for edge in affectedEdges { updateOverlayForEdge(edge, animated: false) }
    }
    savePersistence()
    rebuildEventMonitor()
  }

  // MARK: - Screen Hot-Plug Reconciliation

  /// 显示器热插拔后重新对齐所有吸附窗口和 overlay。
  ///
  /// 规则：只有整个桌面布局的最外侧边缘可以吸附。
  /// - 左边缘吸附 → 迁移到 globalMinX 对应的屏幕
  /// - 右边缘吸附 → 迁移到 globalMaxX 对应的屏幕
  /// 原屏幕仍存在时只更新坐标（frame 可能变化）；不存在时迁移到新屏幕。
  private func reconcileScreens() {
    assertOnMainThread()
    // macOS 热插拔会连续发多次通知，1 秒内只处理一次
    let now = Date()
    guard now.timeIntervalSince(lastReconcileTime) > 1.0 else { return }
    lastReconcileTime = now

    guard !settingsService.isPaused, settingsService.enableEdgeDock else { return }

    let currentScreens = NSScreen.screens
    guard !currentScreens.isEmpty else { return }

    pruneDeadSessions(refreshOverlay: false, reason: "reconcile-screens")

    // 计算当前桌面布局的最外侧边缘
    let globalMinX = currentScreens.map { $0.frame.minX }.min()!
    let globalMaxX = currentScreens.map { $0.frame.maxX }.max()!

    // 最左侧屏幕（左边缘吸附的目标）和最右侧屏幕（右边缘吸附的目标）
    // 注意：max(by:) 的闭包返回 true 时 $0 排在 $1 后面，所以要反过来写
    let leftmostScreen = currentScreens.min { $0.frame.minX < $1.frame.minX }!
    let rightmostScreen = currentScreens.max { $0.frame.maxX < $1.frame.maxX }!

    var migratedCount = 0
    var updatedCount = 0

    for (key, session) in sessions {
      guard session.isSnapped else { continue }

      // 解除锁定状态（迁移时不保持锁定）
      if session.isLocked {
        session.isLocked = false
        lockedSessionIDs.remove(key)
        lockOrder.removeAll { $0 == key }
        if peekedSessionIDs.contains(key) { peekedSessionIDs.remove(key) }
        if targetSessionID == key { targetSessionID = nil }
        session.isPeeking = false
        cancelPeekAnimation()
      }

      // 取消该窗口的隐藏 settle（避免旧回调干扰新位置）
      cancelHideSettle(windowID: session.windowID)

      // 判断目标屏幕：优先按 displayID 匹配，兼容旧记录回退 localizedName
      let targetScreen: NSScreen
      let existingScreen = (session.displayID != 0 ? currentScreens.first { displayID(for: $0) == session.displayID } : nil)
        ?? currentScreens.first { $0.localizedName == session.screenID }

      if let existingScreen {
        // 原屏幕仍存在：检查该边缘是否仍是最外侧
        let isStillOutermost: Bool
        if session.edge == "left" {
          isStillOutermost = abs(existingScreen.frame.minX - globalMinX) < 5
        } else {
          isStillOutermost = abs(existingScreen.frame.maxX - globalMaxX) < 5
        }

        if isStillOutermost {
          // 原屏幕仍在最外侧：只需更新坐标（分辨率/DPI 可能变了）
          targetScreen = existingScreen
          updatedCount += 1
        } else {
          // 原屏幕不再是最外侧：迁移到新的最外侧屏幕
          targetScreen = (session.edge == "left") ? leftmostScreen : rightmostScreen
          migratedCount += 1
        }
      } else {
        // 原屏幕不存在：迁移到对应边缘的最外侧屏幕
        targetScreen = (session.edge == "left") ? leftmostScreen : rightmostScreen
        migratedCount += 1
      }

      // 更新 session 的 screenID / displayID
      session.screenID = targetScreen.localizedName
      session.displayID = displayID(for: targetScreen)

      // Clamp savedFrame 的 Y 坐标到新屏幕的 visibleFrame
      let vf = targetScreen.visibleFrame
      let clampedY = max(vf.minY, min(session.savedFrame.origin.y, vf.maxY - session.savedFrame.height))
      session.savedFrame.origin.y = clampedY

      // 重新隐藏到新屏幕的边缘
      let axPos = nsscreenToAXPosition(session.savedFrame.origin, windowSize: session.savedFrame.size)
      hideWindow(
        axElement: session.axElement, windowID: session.windowID,
        edge: session.edge, windowWidth: session.savedFrame.width,
        axY: axPos.y, screen: targetScreen, bundleID: session.bundleID, pid: session.pid
      )
    }

    // 隐藏所有 overlay，用当前屏幕重新定位
    leftOverlay?.hideOverlay()
    rightOverlay?.hideOverlay()

    // 重建有吸附窗口的边缘 overlay（静默：屏幕迁移不播放 dock 动画）
    if isOrbDisplayMode {
      updateOverlayForEdge("left", animated: false)
      let newestScreen = sessions.values.filter { $0.isSnapped }.max { $0.dockSequence < $1.dockSequence }.flatMap { screenForSession($0) }
      orbController.reconcileScreens(preferredScreen: newestScreen)
    } else {
      let edges = Set(sessions.values.filter { $0.isSnapped }.map { $0.edge })
      for edge in edges { updateOverlayForEdge(edge, animated: false) }
    }

    savePersistence()

    if migratedCount > 0 || updatedCount > 0 {
      Logger.info(
        "Screen reconcile: migrated=\(migratedCount) updated=\(updatedCount) screens=\(currentScreens.map { $0.localizedName })",
        module: "EdgeDock"
      )
    }

    // 屏外救援：显示器变化后，macOS 可能把"已解除吸附但曾被我们停放"的窗口
    // 还原到它记住的停放位置（屏幕外/只剩 1pt）。本方法只处理 session，
    // 那些窗口要靠停放台账兜底（2026-09-10 用户实测）。
    // 落点用"居中"：这些窗口是被系统搬走的，没有"本该在的位置"，
    // 居中既显眼又不会再贴回边缘。
    startScreenChangeRescueWatch()
  }

  // MARK: - Polling

  private func startPolling() {
    stopPolling()
    let timer = Timer(timeInterval: pollingInterval, target: self, selector: #selector(pollingTick), userInfo: nil, repeats: true)
    RunLoop.main.add(timer, forMode: .common)
    positionPollingTimer = timer
  }

  private func stopPolling() { positionPollingTimer?.invalidate(); positionPollingTimer = nil }
  @objc private func pollingTick() { evaluateDragState() }

  // MARK: - Evaluate Drag State

  private func evaluateDragState() {
    guard isDragging, hasWindowMoved else { return }
    guard !settingsService.isPaused, settingsService.enableEdgeDock else {
      resetDragState()
      return
    }
    let mouseLoc = NSEvent.mouseLocation
    let cgLoc = CGWindowHelpers.flippedPointToCG(mouseLoc)
    // 若鼠标左键已松开（防止极少数情况漏掉 leftMouseUp 通知），立即收尾拖拽
    if (NSEvent.pressedMouseButtons & 1) == 0 {
      handleMouseUp(cgLocation: cgLoc)
      return
    }

    // Capture window position before significant drag (first poll after movement detected)
    if !preDockFrameCaptured, let identified = draggedWindow {
      preDockFrameCaptured = true
      if let axPos = getAXPosition(identified.axElement),
         let axSize = getAXSize(identified.axElement) {
        let nsPos = axToNSScreenPosition(axPos, windowSize: axSize)
        let frame = NSRect(origin: nsPos, size: axSize)
        preDockFrame = frame
        Logger.debug("Pre-dock frame captured: \(identified.appName) \(frame)", module: "EdgeDock")
      }
    }

    if let info = getScreenEdgeInfo(for: cgLoc, threshold: Self.approachDistance) {
      if currentEdgeInfo?.edge != info.edge || currentEdgeInfo?.screen != info.screen {
        currentEdgeInfo = (info.edge, info.screen)
        dragIndicator.show(edge: info.edge, screen: info.screen, mouseLocation: mouseLoc)
      } else {
        dragIndicator.update(mouseLocation: mouseLoc, screen: info.screen)
      }
    } else if currentEdgeInfo != nil {
      currentEdgeInfo = nil
      dragIndicator.hide()
    }

    // dockDistance 检测：鼠标进入磁吸临界区（≤ dockDistance px）时标记“吸附就绪”。
    // 每个轮询周期执行，供 handleMouseUp 判断松手是否立即吸附。
    if let dockInfo = getScreenEdgeInfo(for: cgLoc, threshold: Self.dockDistance) {
      setDockReady(true, edgeInfo: dockInfo)
    } else {
      setDockReady(false)
    }
  }

  /// 更新“吸附就绪”状态：鼠标位于 dockDistance 临界区内为 ready，否则取消就绪。
  /// 就绪时磁吸指示器切换为暖金呼吸脉冲（EdgeDockDragIndicator.setDockReady）。
  private func setDockReady(_ ready: Bool, edgeInfo: (edge: String, screen: NSScreen)? = nil) {
    let changed = (ready != isDockReady)
      || (edgeInfo?.edge != readyEdgeInfo?.edge)
      || (edgeInfo?.screen != readyEdgeInfo?.screen)
    isDockReady = ready
    readyEdgeInfo = edgeInfo
    if changed {
      dragIndicator.setDockReady(ready)
      Logger.debug("Dock \(ready ? "READY" : "not ready")\(ready ? " at \(edgeInfo?.edge ?? "?") edge" : "")", module: "EdgeDock")
    }
  }

  // MARK: - Edge Detection

  private func getScreenEdgeInfo(for cgLocation: CGPoint, threshold: CGFloat) -> (edge: String, screen: NSScreen)? {
    let appKitLoc = CGWindowHelpers.cgToFlipped(cgLocation)
    guard let screen = NSScreen.screens.first(where: { $0.frame.contains(appKitLoc) }) else { return nil }
    let frame = screen.frame
    let distToLeft = appKitLoc.x - frame.minX
    let distToRight = frame.maxX - appKitLoc.x

    let detectedEdge: String?
    if distToLeft <= threshold { detectedEdge = "left" }
    else if distToRight <= threshold { detectedEdge = "right" }
    else { detectedEdge = nil }

    guard let edge = detectedEdge else { return nil }

    // Block inner edges in multi-monitor setups:
    // Only allow the outermost left edge (global minX) and outermost right edge (global maxX).
    // This prevents docking at edges where two screens meet, avoiding cross-screen coordinate bugs.
    if NSScreen.screens.count > 1 {
      let globalMinX = NSScreen.screens.map { $0.frame.minX }.min()!
      let globalMaxX = NSScreen.screens.map { $0.frame.maxX }.max()!
      let tolerance: CGFloat = 5
      if edge == "left" && abs(frame.minX - globalMinX) > tolerance { return nil }
      if edge == "right" && abs(frame.maxX - globalMaxX) > tolerance { return nil }
    }

    return (edge, screen)
  }

  private func resetDragState(hideIndicator: Bool = true) {
    dragReleaseTimer?.invalidate()
    dragReleaseTimer = nil
    removeDragUpMonitor()
    isDragging = false; hasWindowMoved = false; draggedWindow = nil
    initialWindowPosition = nil; currentEdgeInfo = nil
    isDockReady = false; readyEdgeInfo = nil
    preDockFrame = nil; preDockFrameCaptured = false
    lockedDragSessionID = nil
    stopPolling()
    if hideIndicator { dragIndicator.hide() }
  }

  // MARK: - Geometry Helpers (SideBar-inspired)

  /// Position where window is 1px off-screen (invisible with alpha=0.01)
  private func visualHiddenX(edge: String, windowWidth: CGFloat, screen: NSScreen) -> CGFloat {
    let frame = screen.frame
    return (edge == "left")
      ? (frame.minX - windowWidth + 1)   // 1px off left edge of this screen
      : (frame.maxX - 1)                  // right edge at maxX-1 (window extends 1px past)
  }

  /// Position for deep storage (20000px off-screen)
  private func deepHiddenX(edge: String, windowWidth: CGFloat, screen: NSScreen) -> CGFloat {
    let frame = screen.frame
    return (edge == "left")
      ? (frame.minX - windowWidth - deepHideOffset)
      : (frame.maxX + deepHideOffset)
  }

  /// Off-screen start position for slide-in animations
  private func slideStartX(edge: String, windowWidth: CGFloat, screen: NSScreen) -> CGFloat {
    let frame = screen.frame
    return (edge == "left")
      ? (frame.minX - windowWidth - 300)
      : (frame.maxX + 300)
  }

  // MARK: - Window Hiding (SideBar approach)

  /// 小米互联镜像窗口的隐藏走 1.1.1 已验证的简单三步策略，不做宽度防御、
  /// 不做 generation 防串扰、不做 settle 有限重试。后续升级的增强仅用于
  /// 普通窗口，避免对特殊窗口引入新的隐藏回归。
  private func hideWindow(axElement: AXUIElement, windowID: CGWindowID, edge: String, windowWidth: CGFloat, axY: CGFloat, screen: NSScreen, bundleID: String? = nil, pid: pid_t? = nil) {
    if let pid { recordParkedWindow(pid: pid, windowID: windowID) }
    if EdgeDockWindowCompatibility.hideMotion(bundleID: bundleID) == .directVisual {
      hideWindowLegacy(axElement: axElement, windowID: windowID, edge: edge, windowWidth: windowWidth, axY: axY, screen: screen)
      return
    }

    // 防御：镜像窗口（小米互联等）可能自行增宽窗口，按实际宽度取大者，
    // 避免按旧宽度算出的隐藏位置仍露边。AX 读取失败时回退到传入宽度。
    let actualWidth = getAXSize(axElement)?.width ?? windowWidth
    let hideWidth = max(windowWidth, actualWidth)
    let deepX = deepHiddenX(edge: edge, windowWidth: hideWidth, screen: screen)

    // Cancel any pending hide settle for this window
    hideSettleWork[windowID]?.cancel()
    hideSettleWork.removeValue(forKey: windowID)
    hideSettleGeneration[windowID] = (hideSettleGeneration[windowID] ?? 0) &+ 1

    // 1. Move to deep storage first (ensures it's completely off-screen during transition)
    setAXPosition(axElement, position: CGPoint(x: deepX, y: axY))

    // 2. Set alpha to 0.01 (makes window truly invisible at WindowServer level)
    let cid = CGSMainConnectionID()
    let err = CGSSetWindowAlpha(cid, CInt(windowID), 0.01)
    Logger.debug("CGSSetWindowAlpha(0.01) WID=\(windowID) err=\(err)", module: "EdgeDock")

    // 3. 延迟贴边并校验最终坐标。特殊窗口的根治逻辑在 peekWindow：
    // 从源头避免 60fps AX 写入突发，而不是在这里与窗口反复争抢位置。
    // 本重试只负责吸收普通 AX 调用偶发丢帧，不能替代低频 peek 策略。
    let generation = (hideSettleGeneration[windowID] ?? 0) &+ 1
    hideSettleGeneration[windowID] = generation
    scheduleHideSettle(
      axElement: axElement, windowID: windowID, edge: edge,
      windowWidth: windowWidth, axY: axY, screen: screen,
      generation: generation, retryIndex: 0, delay: 0.1
    )

    Logger.info("Hide: deepX=\(deepX) edge=\(edge) screen=\(screen.localizedName) WID=\(windowID) w=\(hideWidth)", module: "EdgeDock")
  }

  /// 小米互联镜像窗口不接受超远离屏坐标：实机探针证明 deepX 会被 macOS
  /// 钳制为保留约 40pt 可见区域，而直接写 visualX 可以完整隐藏。
  /// 因此这里只设置 WindowServer alpha，再按实时宽度直接写入 1px 出屏位置；
  /// 不做 deep move、不改尺寸、不重试，避免主动触发可见区保护。
  private func hideWindowLegacy(axElement: AXUIElement, windowID: CGWindowID, edge: String, windowWidth: CGFloat, axY: CGFloat, screen: NSScreen) {
    let actualWidth = getAXSize(axElement)?.width ?? windowWidth
    // 小米镜像窗口会在每次 peek 后自行缩窄约 1px。这里必须只用实时宽度，
    // 不能沿用普通窗口的 max(saved, actual)：旧宽度会把右边缘推到 0px，
    // 触发 macOS 的可见区保护并固定露出约 40pt。
    let visX = visualHiddenX(edge: edge, windowWidth: actualWidth, screen: screen)

    hideSettleWork[windowID]?.cancel()
    hideSettleWork.removeValue(forKey: windowID)

    // 1. WindowServer 先变透明，避免位置切换的单帧闪烁。
    let cid = CGSMainConnectionID()
    let err = CGSSetWindowAlpha(cid, CInt(windowID), 0.01)

    // 2. 直接写合法的视觉隐藏位。禁止先写 deepX；新建小米窗口会将
    // 超远离屏目标钳制到屏幕内约 40pt，正是历史露边现象的来源。
    setAXPosition(axElement, position: CGPoint(x: visX, y: axY))

    Logger.info(
      "Hide[xiaomi] direct visualX=\(visX) edge=\(edge) screen=\(screen.localizedName) WID=\(windowID) savedW=\(windowWidth) actualW=\(actualWidth) alphaErr=\(err)",
      module: "EdgeDock"
    )

    // 3. 延迟只读验证，不再写位置。若应用随后自行改写坐标，日志会明确记录。
    let work = DispatchWorkItem { [weak self] in
      guard let self = self else { return }
      let readback = self.getAXPosition(axElement)
      let diffX = readback.map { abs($0.x - visX) } ?? -1
      // 用户可能在 120ms 内再次 hover，同一窗口已经回到屏幕边缘；这不是
      // hide 被钳制，不能记录为 CLAMPED 假警报。
      let supersededByPeek = readback.map { abs($0.x - screen.frame.minX) <= 2 || abs($0.x - screen.frame.maxX) <= 2 } ?? false
      if supersededByPeek {
        Logger.info(
          "Hide[xiaomi] verification superseded by peek: targetX=\(visX) actualX=\(readback?.x ?? -999) WID=\(windowID)",
          module: "EdgeDock"
        )
      } else if diffX > 2 {
        Logger.warning(
          "Hide[xiaomi] CLAMPED after direct visual move: targetX=\(visX) actualX=\(readback?.x ?? -999) diff=\(diffX) WID=\(windowID) savedW=\(windowWidth) actualW=\(actualWidth)",
          module: "EdgeDock"
        )
      } else {
        Logger.info(
          "Hide[xiaomi] settled: targetX=\(visX) actualX=\(readback?.x ?? -999) WID=\(windowID) savedW=\(windowWidth) actualW=\(actualWidth)",
          module: "EdgeDock"
        )
      }
      self.hideSettleWork.removeValue(forKey: windowID)
    }
    hideSettleWork[windowID] = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
  }

  private func scheduleHideSettle(
    axElement: AXUIElement,
    windowID: CGWindowID,
    edge: String,
    windowWidth: CGFloat,
    axY: CGFloat,
    screen: NSScreen,
    generation: UInt,
    retryIndex: Int,
    delay: TimeInterval
  ) {
    let work = DispatchWorkItem { [weak self] in
      guard let self = self,
            self.hideSettleGeneration[windowID] == generation else { return }

      // 小米窗口可能在 settle 期间发生 1px 尺寸抖动。每一轮都按实时宽度
      // 重算目标，不能把第一次采样的 X 坐标冻结到整个重试链结束。
      let actualWidth = self.getAXSize(axElement)?.width ?? windowWidth
      let hideWidth = max(windowWidth, actualWidth)
      let target = CGPoint(
        x: self.visualHiddenX(edge: edge, windowWidth: hideWidth, screen: screen),
        y: axY
      )
      self.setAXPosition(axElement, position: target)

      let current = self.getAXPosition(axElement)
      let tolerance: CGFloat = 2
      let settled = current.map {
        abs($0.x - target.x) <= tolerance && abs($0.y - target.y) <= tolerance
      } ?? false
      if settled {
        if retryIndex > 0 {
          Logger.info("Hide settle converged WID=\(windowID) attempt=\(retryIndex)", module: "EdgeDock")
        }
        self.hideSettleWork.removeValue(forKey: windowID)
        self.hideSettleGeneration.removeValue(forKey: windowID)
        return
      }

      // 读回坐标为 nil 时核验窗口是否已销毁（单窗关闭而 App 未退出）：
      // 若确认窗口已从 WindowServer 消失，立即中止重试、静默清理僵尸会话并撤掉高亮条，
      // 绝不把已关闭窗口继续重试 2 秒后误弹「窗口吸附异常，请重试」。
      if current == nil,
         let match = self.sessions.first(where: { $0.value.windowID == windowID }),
         !self.isSessionWindowAlive(match.value) {
        self.cleanupSessionState(for: match.key, session: match.value)
        self.updateOverlayForEdge(match.value.edge, animated: false)
        self.savePersistence()
        self.rebuildEventMonitor()
        Logger.info("Hide settle aborted (window closed): \(match.value.appName) WID=\(windowID)", module: "EdgeDock")
        return
      }

      // 有限重试仅处理普通 AX 丢帧。若特殊窗口仍恒定相差约 40pt，说明
      // peek 侧又引入了高频写入；禁止继续扩大这里的重试预算来掩盖根因。
      let retryDelays: [TimeInterval] = [0.3, 0.6, 1.0]
      guard retryIndex < retryDelays.count else {
        Logger.warning(
          "Hide settle did not converge WID=\(windowID) current=\(String(describing: current)) target=\(target)",
          module: "EdgeDock"
        )
        let match = self.sessions.first(where: { $0.value.windowID == windowID })
        let isAlive = match.map { self.isSessionWindowAlive($0.value) } ?? false
        if let match, !isAlive {
          self.cleanupSessionState(for: match.key, session: match.value)
          self.updateOverlayForEdge(match.value.edge, animated: false)
          self.savePersistence()
          self.rebuildEventMonitor()
        } else {
          self.hideSettleWork.removeValue(forKey: windowID)
          self.hideSettleGeneration.removeValue(forKey: windowID)
        }
        // B-1：仅对存活窗口在隐藏未收敛时弹窗；已关闭窗口已静默清理
        if EdgeDockSessionLivenessPolicy.shouldReportHideSettleFailure(
          currentPosition: current,
          isWindowAlive: isAlive
        ) {
          ToastHUD.show("窗口吸附异常，请重试", on: screen)
        }
        return
      }

      self.scheduleHideSettle(
        axElement: axElement, windowID: windowID, edge: edge,
        windowWidth: windowWidth, axY: axY, screen: screen,
        generation: generation, retryIndex: retryIndex + 1,
        delay: retryDelays[retryIndex]
      )
    }
    hideSettleWork[windowID] = work
    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
  }

  private func showWindow(axElement: AXUIElement, windowID: CGWindowID) {
    // Restore alpha to fully visible
    let cid = CGSMainConnectionID()
    let err = CGSSetWindowAlpha(cid, CInt(windowID), 1.0)
    Logger.debug("CGSSetWindowAlpha(1.0) WID=\(windowID) err=\(err)", module: "EdgeDock")
  }

  /// 让即将显示/peek 的窗口失效掉旧的隐藏 settle。
  ///
  /// hideWindow 的最终坐标校验是异步的；如果用户在隐藏后的 2 秒内再次
  /// 悬停同一条线，旧回调必须彻底失效，否则它会把刚 peek 出来的窗口重新
  /// 写回屏幕外。generation 比单独 cancel 更重要，因为回调可能已经开始执行。
  private func cancelHideSettle(windowID: CGWindowID) {
    hideSettleWork[windowID]?.cancel()
    hideSettleWork.removeValue(forKey: windowID)
    hideSettleGeneration[windowID] = EdgeDockWindowCompatibility.invalidatedGeneration(
      hideSettleGeneration[windowID]
    )
  }

  // MARK: - 停放台账 / 屏外救援

  /// EdgeDock 停放（隐藏到屏幕外）过的窗口台账，键 = "pid_windowID"。
  ///
  /// 用途：显示器配置变化后，macOS 可能把窗口"还原"到它记住的停放位置
  /// （外接屏右边缘之外），而那时窗口可能已经没有 session——既不在屏幕上、
  /// 也没有线条可点。台账让我们仍能认出这类窗口并把它拉回可见区。
  /// 有界（最多 8 条，淘汰最旧），窗口关闭即清除。
  private struct ParkedWindowRecord {
    let pid: pid_t
    let windowID: CGWindowID
    var appName: String
    var lastParkedAt: Date
  }
  private var parkedWindowRecords: [String: ParkedWindowRecord] = [:]
  private static let parkedWindowRecordLimit = 8

  /// 最近一次"解除吸附恢复"的目标位置（AppKit 坐标，键 = windowID）。
  /// 救援时优先回到这里——用户的心智是"我在主屏解除了吸附，窗口就该在那儿"，
  /// 而不是被居中到别的屏幕。有界 + 30s 过期，避免无限累积与陈旧目标。
  private struct RestoreTargetRecord {
    let origin: CGPoint
    let at: Date
  }
  private var recentRestoreTargets: [CGWindowID: RestoreTargetRecord] = [:]
  private static let restoreTargetTTL: TimeInterval = 30
  /// 显示器变化救援时，"它本该在哪块屏"的记忆可以更久——用户拔屏→解除吸附→
  /// 再插屏之间可能隔几分钟，10 分钟内都按"回原属屏幕中央"处理。
  private static let displayChangeMemoryTTL: TimeInterval = 600

  /// 显示器变化后的观察时刻（秒）：系统搬窗口可能晚于我们第一次检查
  private static let screenChangeRescueDelays: [TimeInterval] = [0.3, 1.0, 2.0, 4.0, 7.0]

  private func recordRestoreTarget(windowID: CGWindowID, origin: CGPoint) {
    recentRestoreTargets[windowID] = RestoreTargetRecord(origin: origin, at: Date())
    if recentRestoreTargets.count > Self.parkedWindowRecordLimit,
       let oldest = recentRestoreTargets.min(by: { $0.value.at < $1.value.at }) {
      recentRestoreTargets.removeValue(forKey: oldest.key)
    }
  }

  private func recordParkedWindow(pid: pid_t, windowID: CGWindowID) {
    let key = "\(pid)_\(windowID)"
    let appName = NSRunningApplication(processIdentifier: pid)?.localizedName ?? "Unknown"
    parkedWindowRecords[key] = ParkedWindowRecord(
      pid: pid, windowID: windowID, appName: appName, lastParkedAt: Date()
    )
    if parkedWindowRecords.count > Self.parkedWindowRecordLimit,
       let oldest = parkedWindowRecords.min(by: { $0.value.lastParkedAt < $1.value.lastParkedAt }) {
      parkedWindowRecords.removeValue(forKey: oldest.key)
    }
  }

  /// 屏外救援：把"我们停放过的、现在事实上看不见的"窗口拉回可见区。
  ///
  /// 触发点：显示器配置变化（见 startScreenChangeRescueWatch）与解除吸附恢复之后。
  /// 跳过仍处于吸附态的窗口（停在边缘是设计状态，有线条可点）。
  private func rescueParkedWindowsIfNeeded(
    reason: String,
    placement: WindowVisibilityPolicy.Placement,
    preferredTTL: TimeInterval = EdgeDockCoordinator.restoreTargetTTL
  ) {
    assertOnMainThread()
    guard !parkedWindowRecords.isEmpty else { return }
    guard !settingsService.isPaused, settingsService.enableEdgeDock else { return }

    for (key, record) in parkedWindowRecords {
      // 仍被吸附：停在边缘是设计状态，不介入
      if let session = sessions[key], session.isSnapped { continue }
      rescueWindowIfOffscreen(
        pid: record.pid, windowID: record.windowID,
        appName: record.appName, axElement: nil,
        placement: placement, preferredTTL: preferredTTL, reason: reason
      )
    }
  }

  /// 显示器配置变化后的**有界观察**：系统（WindowServer / 应用自身）把窗口搬回
  /// 旧显示器可能发生在我们第一次检查之后，因此按递增间隔看几次，直到窗口不再
  /// 处于屏外或次数用尽。台账为空时直接返回，不产生任何常驻开销。
  private func startScreenChangeRescueWatch() {
    assertOnMainThread()
    guard !parkedWindowRecords.isEmpty else { return }
    for delay in Self.screenChangeRescueDelays {
      DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
        self?.rescueParkedWindowsIfNeeded(
          reason: "display-change+\(delay)s",
          placement: .centerOnNearestScreen,
          preferredTTL: Self.displayChangeMemoryTTL
        )
      }
    }
  }

  /// 单个窗口的屏外救援。命中时恢复 alpha 并拉回最近屏幕的可见区。
  /// - Parameters:
  ///   - axElement: 调用方已持有 AX 元素时直接传入，避免重复解析
  ///     （解除吸附路径只查这一个窗口，不做整本台账遍历）。
  ///   - placement: 落点策略。显示器变化用"居中"，解除吸附后用"回原恢复位置"。
  /// - Returns: 是否执行了救援。
  @discardableResult
  private func rescueWindowIfOffscreen(
    pid: pid_t, windowID: CGWindowID, appName: String,
    axElement: AXUIElement?, placement: WindowVisibilityPolicy.Placement,
    preferredTTL: TimeInterval = EdgeDockCoordinator.restoreTargetTTL, reason: String
  ) -> Bool {
    assertOnMainThread()
    guard !settingsService.isPaused, settingsService.enableEdgeDock else { return false }

    let screens = NSScreen.screens
    guard !screens.isEmpty else { return false }
    let key = "\(pid)_\(windowID)"

    guard NSRunningApplication(processIdentifier: pid) != nil,
          let axWindow = axElement ?? matchAXWindow(pid: pid, windowID: windowID),
          let axPos = getAXPosition(axWindow),
          let axSize = getAXSize(axWindow) else {
      parkedWindowRecords.removeValue(forKey: key)   // 窗口已关闭 → 清台账
      return false
    }

    let visibleFrames = screens.map(\.visibleFrame)
    let primaryH = screens.first?.frame.height ?? 1080
    // AX（左上原点、y 向下）→ AppKit（左下原点、y 向上）
    let frame = NSRect(
      x: axPos.x,
      y: primaryH - axPos.y - axSize.height,
      width: axSize.width,
      height: axSize.height
    )
    // 解除吸附路径优先回到"它本该恢复到的位置"（30s 内有效）
    let preferred = recentRestoreTargets[windowID].flatMap { record -> CGPoint? in
      Date().timeIntervalSince(record.at) <= preferredTTL ? record.origin : nil
    }
    guard WindowVisibilityPolicy.isEffectivelyOffscreen(windowFrame: frame, screenFrames: visibleFrames),
          let target = WindowVisibilityPolicy.rescueOrigin(
            windowFrame: frame, visibleFrames: visibleFrames,
            placement: placement, preferredOrigin: preferred
          ) else {
      return false
    }

    // 先让旧的隐藏 settle 彻底失效：否则它可能紧接着再把这个窗口写回屏幕外
    cancelHideSettle(windowID: windowID)
    let axTarget = nsscreenToAXPosition(target, windowSize: axSize)
    // 恢复 alpha：窗口可能仍是 CGSSetWindowAlpha(0.01) 的隐形态，
    // 只挪位置用户依然看不到
    showWindow(axElement: axWindow, windowID: windowID)
    setAXPosition(axWindow, position: axTarget)
    scheduleRestoreVerify(axElement: axWindow, windowID: windowID, target: axTarget, attempt: 0)
    Logger.warning(
      "Rescued parked window (\(reason)): \(appName) WID=\(windowID) "
        + "from=(\(Int(frame.origin.x)),\(Int(frame.origin.y))) to=(\(Int(target.x)),\(Int(target.y)))",
      module: "EdgeDock"
    )
    return true
  }

  /// 恢复后的坐标校验（读回 + 必要时补写，最多 3 次）。仅用于救援/恢复路径，
  /// 不引入常驻轮询。目标位置已由 WindowVisibilityPolicy 保证可见，这里只确认
  /// 写入是否生效（AX 写入偶发丢帧），不做可见性重算。
  private func scheduleRestoreVerify(axElement: AXUIElement, windowID: CGWindowID, target: CGPoint, attempt: Int) {
    let work = DispatchWorkItem { [weak self] in
      guard let self = self else { return }
      self.hideSettleWork.removeValue(forKey: windowID)
      let current = self.getAXPosition(axElement)
      let dx = current.map { abs($0.x - target.x) }
      let dy = current.map { abs($0.y - target.y) }
      let converged = (dx ?? .infinity) <= 2 && (dy ?? .infinity) <= 2
      if converged {
        if attempt > 0 {
          Logger.info("Restore verify converged WID=\(windowID) attempt=\(attempt)", module: "EdgeDock")
        }
        return
      }
      guard attempt < 2 else {
        Logger.warning(
          "Restore verify did not converge WID=\(windowID) current=\(String(describing: current)) target=\(target)",
          module: "EdgeDock"
        )
        return
      }
      self.setAXPosition(axElement, position: target)
      self.scheduleRestoreVerify(axElement: axElement, windowID: windowID, target: target, attempt: attempt + 1)
    }
    hideSettleWork[windowID] = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
  }

  // MARK: - Perform Dock

  /// B-2：首次吸附成功后展示一次教学卡（UserDefaults 记一次）
  private func showDockTutorialIfNeeded(on screen: NSScreen) {
    let defaults = UserDefaults.standard
    guard !defaults.bool(forKey: AppSettings.hasShownDockTutorial) else { return }
    defaults.set(true, forKey: AppSettings.hasShownDockTutorial)
    let message = isOrbDisplayMode
      ? "点击悬浮球=查看/呼出 · 按住 fn 悬停=预览\n再点已呼出项=吸回 · 点 × 或拖离边缘=解除"
      : "按住 fn 悬停=预览 · 单击=呼出锁定\n再点灰线=吸附回去 · 拖离边缘=解除"
    ToastHUD.show(
      message,
      duration: 6,
      on: screen
    )
  }

  @discardableResult
  private func performDock(edge: String, screen: NSScreen) -> Bool {
    assertOnMainThread()
    guard let identified = draggedWindow else { return false }
    guard let axPos = getAXPosition(identified.axElement),
          let axSize = getAXSize(identified.axElement) else {
      Logger.warning("performDock: cannot get AX position/size", module: "EdgeDock")
      return false
    }

    let nsScreenPos = axToNSScreenPosition(axPos, windowSize: axSize)
    let savedFrame = NSRect(origin: nsScreenPos, size: axSize)

    let screenInfo = ScreenInfo(
      screenID: screen.localizedName, frame: screen.frame,
      visibleFrame: screen.visibleFrame, isPrimary: screen == NSScreen.screens.first
    )
    if screenInfo.isAtScreenBoundary(point: NSEvent.mouseLocation) {
      Logger.info("Blocked snap at screen boundary", module: "EdgeDock"); return false
    }

    let edgeSessions = sessions.values.filter { $0.edge == edge && $0.isSnapped }
    // v2 一应用一色：同 bundle 复用已有索引；不同应用取最小未占用空位。
    let existingForBundle = edgeSessions.first(where: { $0.bundleID == identified.bundleID })?.colorIndex
    let usedByOtherApps = Set(
      edgeSessions.filter { $0.bundleID != identified.bundleID }.map(\.colorIndex)
    )
    let colorIndex = EdgeDockColorIndex.next(
      used: usedByOtherApps,
      existingIndexForBundle: existingForBundle
    )

    let session = EdgeDockSession(
      pid: identified.pid, windowID: identified.windowID,
      axElement: identified.axElement, bundleID: identified.bundleID,
      appName: identified.appName, windowTitle: identified.windowTitle,
      savedFrame: savedFrame, preDockFrame: preDockFrame,
      edge: edge, screenID: screen.localizedName,
      displayID: displayID(for: screen),
      screenInfo: screenInfo, colorIndex: colorIndex
    )
    session.dockSequence = nextDockSequence()
    sessions[session.id] = session

    // Hide window using SideBar approach
    hideWindow(axElement: identified.axElement, windowID: identified.windowID,
               edge: edge, windowWidth: axSize.width, axY: axPos.y, screen: screen,
               bundleID: identified.bundleID, pid: identified.pid)

    session.snap()
    savePersistence()
    rebuildEventMonitor()

    // v2：吸附成功后直接刷新线条条或悬浮球（传入本次吸附的屏幕与纵坐标，跟随吸附位置出现）
    let mouseLoc = NSEvent.mouseLocation
    let anchorY = screen.frame.contains(mouseLoc) ? mouseLoc.y : savedFrame.midY
    updateOverlayForEdge(edge, dockAnchorY: anchorY, anchorScreen: screen)

    Logger.info("Window docked: \(identified.appName) (\(identified.windowID)) to \(edge)", module: "EdgeDock")
    return true
  }

  // MARK: - Perform Undock

  /// 拖拽解锁：用户把已锁定窗口拖离边缘时调用。
  ///
  /// 与 performUndock 的区别：
  /// - 窗口保持用户拖到的当前位置（不 restore、不瞬移回 preDockFrame），
  ///   用户拖到哪，窗口就停在哪，只是解除锁定 + 吸附状态。
  /// - 静默清理所有 EdgeDock 视觉（锁定线条/锁图标/peek 边框），
  ///   overlay 走静默更新路径，不重播 dock 完成动画（黑色磨砂条）。
  private func performDragUnlock(key: String) {
    assertOnMainThread()
    guard let session = sessions[key] else { return }

    // 确保窗口可见（锁定窗口本应可见；此处幂等，防御异常状态）
    showWindow(axElement: session.axElement, windowID: session.windowID)

    // 清理锁定 + peek 状态（含 peeked 集合，避免状态泄漏）
    session.isLocked = false
    session.isPeeking = false
    lockedSessionIDs.remove(key)
    lockOrder.removeAll { $0 == key }
    if targetSessionID == key { targetSessionID = nil }
    peekedSessionIDs.remove(key)
    fnPeekedSessionIDs.remove(key)
    pendingRedockWork[key]?.cancel()
    pendingRedockWork.removeValue(forKey: key)
    lastGrayClick.removeValue(forKey: key)

    // 取消进行中的动画与隐藏 settle，避免旧回调把窗口拉回屏外
    cancelPeekAnimation()
    cancelHideSettle(windowID: session.windowID)

    // 恢复 line 颜色（若 lineStrip 仍显示锁定样式，先还原再移除）
    overlay(for: session.edge)?.setLineLocked(false, for: session.windowID)
    if isOrbDisplayMode {
      orbController.setLocked(false, for: session.windowID)
    }

    session.unsnap()
    sessions.removeValue(forKey: key)
    updateOverlayForEdge(session.edge, animated: false)
    savePersistence()
    rebuildEventMonitor()
    Logger.info("Drag-unlocked: \(session.appName) (\(session.windowID))", module: "EdgeDock")
  }

  /// 窗口 bounds（CG 坐标）到所在屏幕边缘的水平距离。
  private func edgeDistance(forBounds bounds: CGRect, edge: String, screenID: String, displayID targetDisplayID: CGDirectDisplayID = 0) -> CGFloat {
    let screen = (targetDisplayID != 0 ? NSScreen.screens.first { displayID(for: $0) == targetDisplayID } : nil)
      ?? NSScreen.screens.first { $0.localizedName == screenID }
    guard let screen else { return 0 }
    return (edge == "left")
      ? (bounds.origin.x - screen.frame.minX)
      : (screen.frame.maxX - (bounds.origin.x + bounds.width))
  }

  func performUndock(key: String, animated: Bool = true) {
    assertOnMainThread()
    let undockStart = CFAbsoluteTimeGetCurrent()
    guard let session = sessions[key] else {
      Logger.warning("performUndock: no session for key=\(key)", module: "EdgeDock")
      return
    }

    // If the window is currently peeking, hide it back to docked position first
    if session.isPeeking {
      session.isPeeking = false
      peekedSessionIDs.remove(key)
      cancelPeekAnimation()

      // Hide back to docked position (alpha=0.01 + visualHidden)
      if let screen = screenForSession(session) {
        let axPos = nsscreenToAXPosition(session.savedFrame.origin, windowSize: session.savedFrame.size)
        let hideX = visualHiddenX(edge: session.edge, windowWidth: session.savedFrame.width, screen: screen)
        let cid = CGSMainConnectionID()
        _ = CGSSetWindowAlpha(cid, CInt(session.windowID), 0.01)
        setAXPosition(session.axElement, position: CGPoint(x: hideX, y: axPos.y))
        Logger.debug("performUndock: hid peeked \(session.appName) → x=\(hideX)", module: "EdgeDock")
      } else {
        Logger.warning("performUndock: 无可用屏幕，跳过隐藏 peek 窗口", module: "EdgeDock")
      }
    }
    
    cancelPeekAnimation()
    session.unsnap()
    
    // Clean up lock state before removing session
    if session.isLocked {
      session.isLocked = false
      lockedSessionIDs.remove(key)
      lockOrder.removeAll { $0 == key }
      if targetSessionID == key { targetSessionID = nil }
    }
    
    restoreWindowToVisible(session: session, animated: animated)
    sessions.removeValue(forKey: key)
    updateOverlayForEdge(session.edge, animated: false)
    savePersistence()
    rebuildEventMonitor()
    // EDGE-MULTI-1：解除吸附后把恢复的窗口带到最前，同样是我们自己 activate；
    // 不留标记会把同应用其它仍在吸附的窗口当成「用户切应用」一起呼出。
    markSelfActivation(bundleID: session.bundleID)
    NSRunningApplication(processIdentifier: session.pid)?.activate()
    let elapsedMs = Int((CFAbsoluteTimeGetCurrent() - undockStart) * 1000)
    Logger.info("Undocked: \(session.appName) (\(session.windowID)) 耗时\(elapsedMs)ms", module: "EdgeDock")

    // 恢复后的保底校验：动画路径会先把窗口写到屏幕外起点（slideStartX =
    // 屏幕边缘 +300），一旦动画被打断，窗口就留在屏幕外了。0.7s（动画 0.4s）
    // 后确认它确实落在某个屏幕的可见区，否则拉回来。
    // 只查这一个窗口（AX 元素已在手），不遍历整本停放台账。
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in
      self?.rescueWindowIfOffscreen(
        pid: session.pid, windowID: session.windowID,
        appName: session.appName, axElement: session.axElement,
        placement: .clampIntoNearestScreen, reason: "after-undock"
      )
    }
  }

  /// 把吸附窗口恢复到可见位置。
  /// - Parameters:
  ///   - animated: 普通解除吸附走 0.4s 滑入动画；退出路径必须传 `false`，
  ///     否则窗口会先被写到屏幕外动画起点（`slideStartX`），而进程退出后
  ///     驱动动画的 Timer 不会被执行（2026-09-09 P0-1）。
  ///   - synchronous: 退出路径必须传 `true`。小米互联的 jump 恢复原本走
  ///     `DispatchQueue.global().async + [weak self]`，而调用方 `uninstall()`
  ///     紧接着就释放 coordinator，异步任务必然被 `guard let self` 丢弃，
  ///     窗口既不会恢复 alpha 也不会回位。
  /// - Returns: 是否真的恢复成功（屏幕解析成功且最终坐标写入成功）。
  ///   恢复失败的窗口仍留在屏外/隐藏态，调用方（uninstall/restoreAllWindows）
  ///   据此**不删**持久化记录，下次启动 recoverPersistedSessions 继续恢复（BUG-12）。
  @discardableResult
  private func restoreWindowToVisible(
    session: EdgeDockSession,
    animated: Bool = true,
    synchronous: Bool = false
  ) -> Bool {
    // Cancel any pending hide settle — prevents async setAXPosition(visX) from
    // firing during the restore animation and pulling the window back off-screen
    hideSettleWork[session.windowID]?.cancel()
    hideSettleWork.removeValue(forKey: session.windowID)
    hideSettleGeneration[session.windowID] = (hideSettleGeneration[session.windowID] ?? 0) &+ 1

    // Determine restore target:
    //    - Prefer preDockFrame (position before drag) if available
    //    - Otherwise center the window on the associated screen
    //
    // 屏幕必须先解析成功：NSScreen.main 是可空属性（唤醒/拔屏瞬间可能为 nil），
    // 无屏幕时直接放弃本次恢复并记日志——绝不强解包。
    guard let restoreScreen = screenForSession(session) else {
      Logger.warning("restoreWindowToVisible: 无可用屏幕，跳过恢复 \(session.appName)", module: "EdgeDock")
      return false
    }
    let targetFrame: NSRect
    if let preDock = session.preDockFrame, preDock.width > 0, preDock.height > 0 {
      targetFrame = preDock
      Logger.debug("Restoring to pre-dock position: \(preDock)", module: "EdgeDock")
    } else {
      // Center on the screen where the window was docked
      let sf = restoreScreen.visibleFrame
      let w = session.savedFrame.width
      let h = session.savedFrame.height
      let cx = sf.midX - w / 2
      let cy = sf.midY - h / 2
      targetFrame = NSRect(x: cx, y: cy, width: w, height: h)
      Logger.debug("Restoring to screen center: \(targetFrame)", module: "EdgeDock")
    }

    // Clamp target position to visible screen area
    let vf = restoreScreen.visibleFrame
    let w = targetFrame.width
    let h = targetFrame.height
    let clampedX = max(vf.minX, min(targetFrame.origin.x, vf.maxX - w))
    let clampedY = max(vf.minY, min(targetFrame.origin.y, vf.maxY - h))
    let clampedFrame = NSRect(x: clampedX, y: clampedY, width: w, height: h)

    // Position window
    let axTarget = nsscreenToAXPosition(clampedFrame.origin, windowSize: clampedFrame.size)
    // 记住"这个窗口解除吸附时本该回到哪里"（AppKit 坐标）：动画被打断时
    // 救援优先回到这里，而不是把窗口居中到别的屏幕（2026-09-10 用户要求）
    recordRestoreTarget(windowID: session.windowID, origin: clampedFrame.origin)

    // 小米互联红线（restoreMotion == .jump）：解除吸附必须单次写最终坐标。
    // 禁止写尺寸、禁止写屏幕外动画起点、禁止 60fps 滑入——对可见状态的
    // 镜像窗口连续 AX 写入会触发可见区保护争抢，每次调用阻塞 1~2 秒
    // （2026-08-21 实机日志：解除吸附卡死主线程 7.5 秒）。
    //
    // 且 AX 写入必须在后台队列执行：镜像 App 主线程拥塞时单次 AX 调用
    // 也可能阻塞 1~2 秒，同步调用会冻结主线程与事件 tap，造成系统级
    // 输入停顿。后台执行 = 无论目标 App 多慢，UI 与全系统输入都不受影响。
    if EdgeDockWindowCompatibility.restoreMotion(bundleID: session.bundleID) == .jump {
      let element = session.axElement
      let windowID = session.windowID
      let target = axTarget
      if synchronous {
        // 退出路径：同步写完再返回。进程随后立即退出，后台队列上的任务
        // 不会被调度；而「单次写入最终坐标」本身不构成 60fps 突发，
        // 不会触发小米的可见区保护争抢（争抢来自连续写入，不是这一次）。
        let t0 = CFAbsoluteTimeGetCurrent()
        let posOK = setAXPosition(element, position: target)
        showWindow(axElement: element, windowID: windowID)
        AXUIElementPerformAction(element, kAXRaiseAction as CFString)
        Logger.info(
          "Jump restore(sync): \(Int((CFAbsoluteTimeGetCurrent() - t0) * 1000))ms → \(target)",
          module: "EdgeDock"
        )
        return posOK
      } else {
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
          guard let self = self else { return }
          let t0 = CFAbsoluteTimeGetCurrent()
          self.setAXPosition(element, position: target)
          let t1 = CFAbsoluteTimeGetCurrent()
          self.showWindow(axElement: element, windowID: windowID)
          let t2 = CFAbsoluteTimeGetCurrent()
          AXUIElementPerformAction(element, kAXRaiseAction as CFString)
          let t3 = CFAbsoluteTimeGetCurrent()
          Logger.info(
            "Jump restore: pos=\(Int((t1 - t0) * 1000))ms alpha=\(Int((t2 - t1) * 1000))ms raise=\(Int((t3 - t2) * 1000))ms",
            module: "EdgeDock"
          )
        }
      }
      // 异步路径无法同步感知写入结果，按「已发起恢复」处理；真失败由
      // recoverPersistedSessions 在下次启动兜底。
      return true
    }

    // 1. Restore alpha
    showWindow(axElement: session.axElement, windowID: session.windowID)

    // 2. Restore size
    setAXSize(session.axElement, size: session.savedFrame.size)

    if animated {
      let startX = slideStartX(edge: session.edge, windowWidth: session.savedFrame.width, screen: restoreScreen)
      let windowID = session.windowID
      let axElement = session.axElement
      // 动画路径先把窗口写到屏幕外起点：起点写入失败（AX 拒绝）则视为恢复失败。
      let startOK = setAXPosition(axElement, position: CGPoint(x: startX, y: axTarget.y))

      let restoreAnimator = EdgeDockAnimator()
      restoreAnimators[windowID]?.cancelAnimation()
      restoreAnimators[windowID] = restoreAnimator
      restoreAnimator.animateSmoothX(
        from: startX, to: axTarget.x, y: axTarget.y,
        axElement: axElement, windowID: nil,
        alphaFrom: 1.0, alphaTo: 1.0,
        duration: 0.4, easeOut: true,
        setAXPosition: { [weak self] element, position in
          self?.setAXPosition(element, position: position)
        },
        completion: { [weak self] in
          // AX 位置更新偶发丢帧时，完成后再写一次最终坐标，确保窗口完全回到屏幕内。
          self?.setAXPosition(axElement, position: axTarget)
          self?.restoreAnimators.removeValue(forKey: windowID)
        }
      )

      // Raise window to front so it's always on top after undock
      AXUIElementPerformAction(session.axElement, kAXRaiseAction as CFString)
      Logger.info("Restoring \(session.appName) animated=\(animated) → \(axTarget)", module: "EdgeDock")
      // 动画已发起滑入（completion 里还会补写一次最终坐标），按起点写入结果处理。
      return startOK
    } else {
      let posOK = setAXPosition(session.axElement, position: axTarget)
      // Raise window to front so it's always on top after undock
      AXUIElementPerformAction(session.axElement, kAXRaiseAction as CFString)
      Logger.info("Restoring \(session.appName) animated=\(animated) → \(axTarget)", module: "EdgeDock")
      return posOK
    }
  }

  // MARK: - Peek

  private func displayID(for screen: NSScreen) -> CGDirectDisplayID {
    (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
  }

  /// 解析会话关联的屏幕。
  ///
  /// 返回可选值：`NSScreen.main` 是**可空**属性（唤醒瞬间 / 显示器重配置期间
  /// 可能为 nil），`NSScreen.screens` 也可能为空（全部显示器被拔掉）。
  /// 调用方必须降级处理，禁止再写 `?? NSScreen.main!`。
  private func screenForSession(_ session: EdgeDockSession) -> NSScreen? {
    if session.displayID != 0,
       let byID = NSScreen.screens.first(where: { displayID(for: $0) == session.displayID }) {
      return byID
    }
    return NSScreen.screens.first { $0.localizedName == session.screenID }
      ?? NSScreen.main
      ?? NSScreen.screens.first
  }

  private func peekWindow(key: String) {
    assertOnMainThread()
    guard !removeIfWindowDead(key: key, reason: "peek") else { return }
    performPeekWindow(key: key)
  }

  private func performPeekWindow(key: String) {
    assertOnMainThread()
    guard let session = sessions[key] else { return }
    // 屏幕在改动任何状态之前解析：无屏幕时直接放弃本次 peek，
    // 避免出现「已标记 isPeeking 但窗口没被摆位」的半截状态。
    guard let screen = screenForSession(session) else {
      Logger.warning("peekWindow: 无可用屏幕，跳过预览 \(session.appName)", module: "EdgeDock")
      return
    }

    // 让上一轮隐藏的 settle 回调彻底失效（2026-09-09 P1-2）。
    // hideWindow 的最终坐标校验是异步的（0.1/0.3/0.6/1.0s 重试链）；若用户在
    // 隐藏后 2 秒内再次悬停同一条线，旧回调会把刚 peek 出来的窗口重新写回
    // 屏幕外，并在重试耗尽后误弹"窗口吸附异常"。cancelHideSettle 的注释
    // 早已写明这是必须设防的场景，此前只有 restore/拖拽解锁接线，peek 漏了。
    cancelHideSettle(windowID: session.windowID)

    // v2 支持多窗同时呼出：不再隐藏其它已 peek 的窗口。
    // 只取消自己窗口的动画状态（按会话 key 各自持有动画器，BUG-13），
    // 避免与其它窗口正在进行的动画打架。
    let peekAnimator = EdgeDockAnimator()
    peekAnimators[key]?.cancelAnimation()
    peekAnimators[key] = peekAnimator

    session.isPeeking = true
    peekedSessionIDs.insert(key)

    showWindow(axElement: session.axElement, windowID: session.windowID)
    setAXSize(session.axElement, size: session.savedFrame.size)

    let axSavedPos = nsscreenToAXPosition(session.savedFrame.origin, windowSize: session.savedFrame.size)
    let startX = slideStartX(edge: session.edge, windowWidth: session.savedFrame.width, screen: screen)

    // Peek：贴死屏幕边缘（李工 2026-09-17 要求恢复原距离）。
    let screenFrame = screen.frame
    let visibleFrame = screen.visibleFrame
    let peekX: CGFloat = (session.edge == "left")
      ? screenFrame.minX
      : (screenFrame.maxX - session.savedFrame.width)

    // Ensure Y position keeps window fully on screen
    // visibleFrame is in AppKit coords (Y up from bottom); axSavedPos is in CG/AX coords (Y down from primary top).
    // Convert visibleFrame bounds to CG/AX coords before clamping.
    let windowH = session.savedFrame.height
    let primaryH = NSScreen.screens.first?.frame.height ?? 1080
    let cgVisTopY = primaryH - visibleFrame.maxY
    let cgVisBottomY = primaryH - visibleFrame.minY - windowH
    let peekY: CGFloat = min(max(axSavedPos.y, cgVisTopY), cgVisBottomY)

    if EdgeDockWindowCompatibility.peekMotion(bundleID: session.bundleID) == .jump {
      // 小米互联只允许一次最终坐标写入。不要先写 startX，也不要用
      // performPeek 闭包包装：前者会触发 40pt 钳制，后者曾破坏快捷键锁定时序。
      setAXPosition(session.axElement, position: CGPoint(x: peekX, y: peekY))
      Logger.info(
        "Peek[xiaomi] direct targetX=\(peekX) targetY=\(peekY) WID=\(session.windowID)",
        module: "EdgeDock"
      )
    } else {
      setAXPosition(session.axElement, position: CGPoint(x: startX, y: peekY))
      animatePeekX(key: key, from: startX, to: peekX, y: peekY,
                   axElement: session.axElement, windowID: session.windowID,
                   alphaFrom: 1.0, alphaTo: 1.0,
                   duration: 0.35, easeOut: true)
    }

    // Raise window to front so it's always on top of other peeked windows
    // EDGE-MULTI-1：这次 activate 是我们自己发的，先留标记让激活观察者不要
    // 把「同应用其它吸附窗」当成用户切应用而全部召回（否则点一条线弹一排窗口）。
    markSelfActivation(bundleID: session.bundleID)
    NSRunningApplication(processIdentifier: session.pid)?.activate()
    AXUIElementPerformAction(session.axElement, kAXRaiseAction as CFString)

    // Store the peek frame for later use when lock is toggled
    let peekNSY = primaryH - peekY - session.savedFrame.height
    session.lastPeekFrame = NSRect(x: peekX, y: peekNSY, width: session.savedFrame.width, height: session.savedFrame.height)

    Logger.debug("Peek: \(session.appName) x: \(startX) → \(peekX) screen=\(screen.localizedName)", module: "EdgeDock")
  }

  private func unpeekWindow(key targetKey: String, hideBack: Bool = true) {
    assertOnMainThread()
    guard let session = sessions[targetKey] else { return }

    // Don't unpeek if session is locked
    guard !session.isLocked else { return }

    // 只取消/清理自己窗口的动画器（BUG-13），并移除字典条目防积累
    peekAnimators[targetKey]?.cancelAnimation()
    peekAnimators.removeValue(forKey: targetKey)
    session.isPeeking = false

    let screen = screenForSession(session)
    if hideBack, let screen {
      let axSavedPos = nsscreenToAXPosition(session.savedFrame.origin, windowSize: session.savedFrame.size)
      // Use hideWindow() directly — same proven 3-step strategy as initial dock.
      hideWindow(axElement: session.axElement, windowID: session.windowID,
                 edge: session.edge, windowWidth: session.savedFrame.width,
                 axY: axSavedPos.y, screen: screen, bundleID: session.bundleID, pid: session.pid)
    } else if hideBack {
      Logger.warning("unpeekWindow: 无可用屏幕，跳过隐藏回边缘", module: "EdgeDock")
    }

    peekedSessionIDs.remove(targetKey)

    Logger.debug("Unpeek: \(session.appName) → hideBack=\(hideBack) edge=\(session.edge) screen=\(screen?.localizedName ?? "nil")", module: "EdgeDock")
  }

  private func cancelPeekAnimation() {
    // 无 key 的全量取消（uninstall/suspend/解锁路径）：逐个取消并清空字典，
    // 防止在飞 Timer 之后把窗口写回屏外，也防字典条目积累。
    for (key, animator) in peekAnimators {
      animator.cancelAnimation()
      peekAnimators.removeValue(forKey: key)
    }
  }

  // MARK: - Overlay Management

  private func overlay(for edge: String) -> EdgeDockOverlayWindow? {
    return (edge == "left") ? leftOverlay : rightOverlay
  }

  /// 更新指定边缘的 overlay（或悬浮球模式下的全局悬浮球）。
  ///
  /// v2：线条条是唯一静止态。吸附/解锁/恢复等场景都直接刷新 lineStrip，
  /// 不再播放「彩线→磨砂条」变形，也不再 2s 收拢。
  func updateOverlayForEdge(
    _ edge: String,
    animated: Bool = true,
    dockAnchorY: CGFloat? = nil,
    anchorScreen: NSScreen? = nil
  ) {
    assertOnMainThread()

    if isOrbDisplayMode {
      leftOverlay?.hideOverlay()
      rightOverlay?.hideOverlay()
      let allSnapped = sessions.values
        .filter { $0.isSnapped }
        .sorted { $0.dockSequence < $1.dockSequence }
      let newest = allSnapped.last
      let preferredScreen = newest.flatMap { screenForSession($0) }
      let entries = allSnapped.map { s in
        DockedWindowEntry(pid: s.pid, windowID: s.windowID, axElement: s.axElement,
                          bundleID: s.bundleID, appName: s.appName, windowTitle: s.windowTitle,
                          savedFrame: s.savedFrame, preDockFrame: s.preDockFrame,
                          edge: s.edge, screenID: s.screenID,
                          colorIndex: s.colorIndex, isLocked: s.isLocked)
      }
      let anchor: EdgeDockOrbAnchor? = (dockAnchorY != nil && anchorScreen != nil)
        ? EdgeDockOrbAnchor(screen: anchorScreen!, edge: edge, y: dockAnchorY!)
        : nil
      orbController.update(
        entries: entries,
        preferredScreen: preferredScreen,
        preferredEdge: newest?.edge ?? edge,
        dockAnchor: anchor
      )
      if animated && !entries.isEmpty {
        orbController.pulse()
      }
      return
    }

    orbController.hideAll()
    guard let ov = overlay(for: edge) else { return }
    let edgeSessions = sessions.values.filter { $0.edge == edge && $0.isSnapped }

    Logger.debug("updateOverlayForEdge(\(edge)): \(edgeSessions.count) snapped sessions, mode=\(ov.currentMode), animated=\(animated)", module: "EdgeDock")

    if edgeSessions.isEmpty {
      ov.hideOverlay()
      return
    }

    // 取"最新吸附"的会话决定 overlay 落屏：用 dockSequence 而不是 colorIndex
    // （后者会回收复用，最大值未必是最新会话，见 P1-9）。
    let newest = edgeSessions.max { $0.dockSequence < $1.dockSequence }!
    // 三级兜底全部可空：无可用屏幕时隐藏 overlay（后续 showLineStrip 依赖
    // associatedScreen，宁可什么都不显示，也不要强解包崩溃）。
    guard let screen = (newest.displayID != 0 ? NSScreen.screens.first(where: { displayID(for: $0) == newest.displayID }) : nil)
        ?? NSScreen.screens.first(where: { $0.localizedName == newest.screenID })
        ?? NSScreen.screens.first(where: { $0.frame.contains(NSPoint(x: newest.savedFrame.midX, y: newest.savedFrame.midY)) })
        ?? NSScreen.main
        ?? NSScreen.screens.first else {
      Logger.warning("updateOverlayForEdge: 无可用屏幕，隐藏 overlay", module: "EdgeDock")
      ov.hideOverlay()
      return
    }

    ov.associatedScreen = screen
    ov.associatedEdge = edge

    // Include all sessions — locked ones will be displayed differently
    let entries = edgeSessions.map { s in
      DockedWindowEntry(pid: s.pid, windowID: s.windowID, axElement: s.axElement,
                        bundleID: s.bundleID, appName: s.appName, windowTitle: s.windowTitle,
                        savedFrame: s.savedFrame, preDockFrame: s.preDockFrame,
                        edge: s.edge, screenID: s.screenID,
                        colorIndex: s.colorIndex, isLocked: s.isLocked)
    }

    ov.showLineStrip(entries: entries, edge: edge, screen: screen)
    ov.orderFrontRegardless()
    ensureOtherOverlayVisible(currentEdge: edge)
    Logger.debug("updateOverlayForEdge: line strip shown", module: "EdgeDock")
  }

  private func ensureOtherOverlayVisible(currentEdge: String) {
    if currentEdge == "right", let left = leftOverlay, left.isOverlayVisible, left.currentMode == .lineStrip { left.orderFrontRegardless() }
    else if currentEdge == "left", let right = rightOverlay, right.isOverlayVisible, right.currentMode == .lineStrip { right.orderFrontRegardless() }
  }

  // MARK: - Overlay Callbacks

  private func refreshPresentationForModeChange() {
    assertOnMainThread()
    if isOrbDisplayMode {
      updateOverlayForEdge("left", animated: false)
    } else {
      orbController.hideAll()
      leftOverlay?.hideOverlay()
      rightOverlay?.hideOverlay()
      let edges = Set(sessions.values.filter { $0.isSnapped }.map { $0.edge })
      for edge in edges {
        updateOverlayForEdge(edge, animated: false)
      }
    }
  }

  private func bindOverlayCallbacks() {
    leftOverlay?.onLineHover = { [weak self] e in self?.handleLineHover(entry: e) }
    rightOverlay?.onLineHover = { [weak self] e in self?.handleLineHover(entry: e) }
    leftOverlay?.onLineUnhover = { [weak self] e in self?.handleLineUnhover(entry: e) }
    rightOverlay?.onLineUnhover = { [weak self] e in self?.handleLineUnhover(entry: e) }
    leftOverlay?.onLineClicked = { [weak self] e in self?.handleLineClicked(entry: e) }
    rightOverlay?.onLineClicked = { [weak self] e in self?.handleLineClicked(entry: e) }
  }

  private func bindOrbCallbacks() {
    orbController.onWillOpenBubble = { [weak self] in
      _ = self?.pruneDeadSessions(refreshOverlay: true, reason: "orb-open")
    }
    orbController.onItemClicked = { [weak self] entry in
      self?.handleLineClicked(entry: entry, allowDoubleClickToUndock: false)
    }
    orbController.onItemUndock = { [weak self] entry in
      guard let self else { return }
      guard !self.settingsService.isPaused, self.settingsService.enableEdgeDock else { return }
      let key = "\(entry.pid)_\(entry.windowID)"
      guard !self.removeIfWindowDead(key: key, reason: "orb-undock") else { return }
      self.pendingRedockWork[key]?.cancel()
      self.pendingRedockWork[key] = nil
      self.lastGrayClick[key] = nil
      self.fnPeekedSessionIDs.remove(key)
      self.peekedSessionIDs.remove(key)
      if self.sessions[key]?.isLocked == true {
        self.unlockSession(sessionID: key, hideBack: false)
      }
      self.performUndock(key: key)
    }
    orbController.onItemHover = { [weak self] entry in
      self?.handleLineHover(entry: entry)
    }
    orbController.onItemUnhover = { [weak self] entry in
      self?.handleLineUnhover(entry: entry)
    }
    orbController.onUndockAll = { [weak self] in
      guard let self else { return }
      guard !self.settingsService.isPaused, self.settingsService.enableEdgeDock else { return }
      let keys = Array(self.sessions.keys)
      for key in keys {
        guard !self.removeIfWindowDead(key: key, reason: "orb-undock-all") else { continue }
        self.pendingRedockWork[key]?.cancel()
        self.pendingRedockWork[key] = nil
        self.lastGrayClick[key] = nil
        self.fnPeekedSessionIDs.remove(key)
        self.peekedSessionIDs.remove(key)
        if self.sessions[key]?.isLocked == true {
          self.unlockSession(sessionID: key, hideBack: false)
        }
        self.performUndock(key: key)
      }
    }
    orbController.onSwitchToLineMode = { [weak self] in
      self?.settingsService.edgeDockDisplayMode = EdgeDockDisplayMode.lineStrip.rawValue
    }
  }

  private func handleLineHover(entry: DockedWindowEntry) {
    guard !settingsService.isPaused, settingsService.enableEdgeDock else { return }
    let key = "\(entry.pid)_\(entry.windowID)"
    // 必须先核验窗口存活再写入 currentHoveredEntry，防止死窗口留下悬空引用
    guard !removeIfWindowDead(key: key, reason: "line-hover") else { return }
    currentHoveredEntry = entry

    // 保险网：会话应处于隐藏态却整窗回到屏内（系统/应用自行拉回）→ 立即收回。
    // 否则用户看到的就是「没做任何操作窗口自己出来了」（2026-09-17）。
    if let session = sessions[key], session.isSnapped,
       !session.isLocked, !session.isPeeking {
      rehideIfUnexpectedlyVisible(session)
    }

    // 锁定会话不做预览分层
    guard !entry.isLocked else { return }

    // 无 fn：仅线条自身视觉反馈（由 LineView 完成），不 peek 窗口。
    // fn 用实时修饰键判定，不依赖粘住的 isFnPressed 状态。
    guard NSEvent.modifierFlags.contains(.function) else { return }

    guard sessions[key]?.isLocked != true else { return }

    // v2 多窗呼出：已在呼出态则不重复动画
    guard sessions[key]?.isPeeking != true else { return }

    performPeekWindow(key: key)
    fnPeekedSessionIDs.insert(key)
    Logger.info("fn+hover peek \(entry.appName) key=\(key)", module: "EdgeDock")
  }

  /// 全量拉回检测 + 死会话清理：检查所有吸附中会话是否已关闭，以及隐藏态会话是否被外部拉回屏内。
  /// 由鼠标事件驱动（0.5s 节流），无吸附会话时立即早退，无常驻轮询。
  private var lastHiddenVerifyTime: Date = .distantPast
  private func verifyDockedSessionsHidden() {
    guard !sessions.isEmpty else { return }
    let now = Date()
    guard now.timeIntervalSince(lastHiddenVerifyTime) >= 0.5 else { return }
    lastHiddenVerifyTime = now
    pruneDeadSessions(reason: "drag-verify")
    for session in sessions.values where session.isSnapped && !session.isLocked && !session.isPeeking {
      rehideIfUnexpectedlyVisible(session)
    }
  }

  /// 吸附中（非呼出/非锁定）的窗口若整窗回到屏内，立即按吸附策略重新隐藏。
  private func rehideIfUnexpectedlyVisible(_ session: EdgeDockSession) {
    guard hideSettleWork[session.windowID] == nil else { return }
    guard let screen = screenForSession(session),
          let bounds = getCGWindowBounds(windowID: session.windowID) else { return }
    let f = screen.frame
    let screenBounds = CGRect(x: f.minX, y: f.minY, width: f.width, height: f.height)
    let visible = bounds.intersection(screenBounds)
    // visualHidden 只露 0~1px；露出超过 40px 视为被拉回
    guard visible.width > 40, visible.height > 40 else { return }
    Logger.warning(
      "Docked window unexpectedly visible — re-hiding \(session.appName) WID=\(session.windowID) x=\(bounds.origin.x)",
      module: "EdgeDock"
    )
    let axPos = nsscreenToAXPosition(session.savedFrame.origin, windowSize: session.savedFrame.size)
    hideWindow(
      axElement: session.axElement, windowID: session.windowID,
      edge: session.edge, windowWidth: session.savedFrame.width,
      axY: axPos.y, screen: screen,
      bundleID: session.bundleID, pid: session.pid
    )
  }

  private func handleLineUnhover(entry: DockedWindowEntry) {
    if currentHoveredEntry?.id == entry.id { currentHoveredEntry = nil }
    let key = "\(entry.pid)_\(entry.windowID)"
    // fn peek：离开该线条后按既有 0.18s 宽限缩回这一个；锁定呼出与其它窗不缩回
    guard fnPeekedSessionIDs.contains(key),
          let session = sessions[key],
          !session.isLocked else { return }
    session.startPeekLeaveTimer { [weak self] in
      guard let self = self else { return }
      // 宽限期内 fn 仍按着且仍停在同一线条上 → 不缩回
      if self.isFnPressed, let hovered = self.currentHoveredEntry,
         "\(hovered.pid)_\(hovered.windowID)" == key {
        return
      }
      self.fnPeekedSessionIDs.remove(key)
      if let s = self.sessions[key], s.isPeeking, !s.isLocked {
        self.unpeekWindow(key: key)
      }
    }
  }

  /// 灰线双击判定的待决任务与上次点击时间。
  private var pendingRedockWork: [String: DispatchWorkItem] = [:]
  private var lastGrayClick: [String: Date] = [:]

  private func handleLineClicked(entry: DockedWindowEntry, allowDoubleClickToUndock: Bool = true) {
    guard !settingsService.isPaused, settingsService.enableEdgeDock else { return }
    let key = "\(entry.pid)_\(entry.windowID)"
    // 必须在写入任何锁定/双击状态前先核验窗口存活，已关闭窗口当场清理消掉高亮条
    guard !removeIfWindowDead(key: key, reason: "line-click") else { return }

    if entry.isLocked || sessions[key]?.isLocked == true {
      if !allowDoubleClickToUndock {
        // 悬浮球气泡已单独提供右侧 × 解除按钮，单击已呼出项无需等 0.3s 双击判定，零延迟吸回
        pendingRedockWork[key]?.cancel()
        pendingRedockWork[key] = nil
        lastGrayClick[key] = nil
        Logger.info("Orb item clicked (locked): immediate re-dock \(entry.appName)", module: "EdgeDock")
        unlockSession(sessionID: key, hideBack: true)
        return
      }
      // 双击灰线 = 彻底解除吸附（解锁 + restore）；单击 = 再次吸附。
      // 单击需延迟判定，避免双击的第一击先把窗口缩回去。
      let now = Date()
      if let last = lastGrayClick[key], now.timeIntervalSince(last) < 0.3 {
        pendingRedockWork[key]?.cancel()
        pendingRedockWork[key] = nil
        lastGrayClick[key] = nil
        Logger.info("Line double-clicked (locked): undocking \(entry.appName)", module: "EdgeDock")
        fnPeekedSessionIDs.remove(key)
        peekedSessionIDs.remove(key)
        unlockSession(sessionID: key, hideBack: false)
        performUndock(key: key)
        return
      }
      lastGrayClick[key] = now
      Logger.info("Line clicked (locked): re-docking \(entry.appName) (awaiting double-click)", module: "EdgeDock")
      let work = DispatchWorkItem { [weak self] in
        guard let self = self else { return }
        self.pendingRedockWork[key] = nil
        self.lastGrayClick[key] = nil
        self.unlockSession(sessionID: key, hideBack: true)
      }
      pendingRedockWork[key] = work
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
      return
    }

    // v2：单击 = peek + 锁定（呼出后离开线条不自动缩回）；支持多窗同时呼出
    Logger.info("Line clicked: peek+lock \(entry.appName) key=\(key)", module: "EdgeDock")

    guard let session = sessions[key], session.isSnapped else { return }
    session.stopPeekLeaveTimer()
    session.isLocked = true
    lockedSessionIDs.insert(key)
    if !lockOrder.contains(key) { lockOrder.append(key) }
    overlay(for: session.edge)?.setLineLocked(true, for: session.windowID)
    if isOrbDisplayMode {
      orbController.setLocked(true, for: session.windowID)
    }
    if peekedSessionIDs.contains(key), session.isPeeking {
      fnPeekedSessionIDs.remove(key)
      markSelfActivation(bundleID: session.bundleID)
      NSRunningApplication(processIdentifier: session.pid)?.activate()
      AXUIElementPerformAction(session.axElement, kAXRaiseAction as CFString)
      Logger.debug("Line click: already peeking, converted to locked \(session.appName)", module: "EdgeDock")
    } else {
      performPeekWindow(key: key)
      session.isPeeking = true
      peekedSessionIDs.insert(key)
    }
  }

  // MARK: - Auto-Hide Timer (retired in v2 — line strip is the resting state)


  // MARK: - Smooth Easing Animation

  private func animatePeekX(key: String, from startX: CGFloat, to endX: CGFloat, y: CGFloat,
                            axElement: AXUIElement, windowID: CGWindowID?,
                            alphaFrom: Float, alphaTo: Float,
                            duration: TimeInterval, easeOut: Bool,
                            completion: (() -> Void)? = nil) {
    peekAnimators[key]?.animateSmoothX(
      from: startX, to: endX, y: y,
      axElement: axElement, windowID: windowID,
      alphaFrom: alphaFrom, alphaTo: alphaTo,
      duration: duration, easeOut: easeOut,
      setAXPosition: { [weak self] element, position in
        self?.setAXPosition(element, position: position)
      },
      completion: { [weak self] in
        // 动画完成后清理字典条目，防积累
        self?.peekAnimators.removeValue(forKey: key)
        completion?()
      }
    )
  }

  // MARK: - Persistence

  private func savePersistence() {
    let entries = sessions.values.filter { $0.isSnapped }.map { s in
      EdgeDockPersistedSession(pid: s.pid, windowID: s.windowID, bundleID: s.bundleID,
                       appName: s.appName, windowTitle: s.windowTitle,
                       savedFrameX: s.savedFrame.origin.x, savedFrameY: s.savedFrame.origin.y,
                       savedFrameW: s.savedFrame.width, savedFrameH: s.savedFrame.height,
                       edge: s.edge, screenID: s.screenID, colorIndex: s.colorIndex,
                       preDockFrameX: s.preDockFrame?.origin.x,
                       preDockFrameY: s.preDockFrame?.origin.y,
                       preDockFrameW: s.preDockFrame?.width,
                       preDockFrameH: s.preDockFrame?.height,
                       displayID: s.displayID != 0 ? s.displayID : nil)
    }
    if let data = try? JSONEncoder().encode(entries) {
      UserDefaults.standard.set(data, forKey: persistenceKey)
    }
  }

  private func recoverPersistedSessions() {
    assertOnMainThread()
    guard let data = UserDefaults.standard.data(forKey: persistenceKey),
          let entries = try? JSONDecoder().decode([EdgeDockPersistedSession].self, from: data),
          !entries.isEmpty else { return }

    var survivingEntries: [EdgeDockPersistedSession] = []

    for entry in entries {
      // P0-7 红线修复：必须按持久化的 windowID 在目标进程的 AX 窗口列表中
      // 精确匹配。应用重启后窗口顺序不可预测，绝不允许拿 axWindows[0] 顶替——
      // 那会把无关窗口扔出屏幕并透明化（"窗口凭空消失"级事故）。
      // 匹配不到（原窗口已关闭）则放弃该条目，绝不隐藏任何无关窗口。
      guard NSRunningApplication(processIdentifier: entry.pid) != nil,
            let axWindow = matchAXWindow(pid: entry.pid, windowID: entry.windowID) else {
        Logger.info("Recovery skipped (window gone): \(entry.appName) WID=\(entry.windowID)", module: "EdgeDock")
        continue
      }
      // 屏幕解析失败（无显示器）时同样放弃该条目：既不能算位置，也不该把
      // 窗口留在隐藏态。放在 append 之前，保证失败条目随后被剪除。
      guard let screen = ((entry.displayID ?? 0) != 0 ? NSScreen.screens.first(where: { displayID(for: $0) == entry.displayID }) : nil)
              ?? NSScreen.screens.first(where: { $0.localizedName == entry.screenID })
              ?? NSScreen.main
              ?? NSScreen.screens.first else {
        Logger.warning("Recovery skipped (no screen): \(entry.appName)", module: "EdgeDock")
        continue
      }
      survivingEntries.append(entry)

      let savedFrame = NSRect(x: entry.savedFrameX, y: entry.savedFrameY,
                              width: entry.savedFrameW, height: entry.savedFrameH)
      let screenInfo = ScreenInfo(screenID: entry.screenID, frame: screen.frame,
                                  visibleFrame: screen.visibleFrame,
                                  isPrimary: screen == NSScreen.screens.first)

      let session = EdgeDockSession(
        pid: entry.pid, windowID: entry.windowID, axElement: axWindow,
        bundleID: entry.bundleID, appName: entry.appName, windowTitle: entry.windowTitle,
        savedFrame: savedFrame, preDockFrame: entry.preDockFrame,
        edge: entry.edge, screenID: entry.screenID,
        displayID: displayID(for: screen),
        screenInfo: screenInfo, colorIndex: entry.colorIndex
      )
      // 恢复顺序即"吸附顺序"（持久化数组顺序），后恢复的更晚
      session.dockSequence = nextDockSequence()
      sessions[session.id] = session

      // Re-hide using SideBar approach
      let axPos = nsscreenToAXPosition(savedFrame.origin, windowSize: savedFrame.size)
      hideWindow(axElement: axWindow, windowID: entry.windowID,
                 edge: entry.edge, windowWidth: savedFrame.width, axY: axPos.y, screen: screen,
                 bundleID: entry.bundleID, pid: entry.pid)
      session.snap()
      Logger.info("Recovered: \(entry.appName) → \(entry.edge) edge", module: "EdgeDock")
    }

    // 持久化只保留成功恢复的条目：已关闭窗口的陈旧记录不再残留，
    // 避免无效条目无限累积。
    if survivingEntries.count != entries.count {
      if survivingEntries.isEmpty {
        UserDefaults.standard.removeObject(forKey: persistenceKey)
      } else if let data = try? JSONEncoder().encode(survivingEntries) {
        UserDefaults.standard.set(data, forKey: persistenceKey)
      }
      Logger.info("Persistence pruned: \(entries.count - survivingEntries.count) stale entr\(entries.count - survivingEntries.count == 1 ? "y" : "ies") removed", module: "EdgeDock")
    }

    if isOrbDisplayMode {
      updateOverlayForEdge("left", animated: false)
    } else {
      let edges = Set(sessions.values.filter { $0.isSnapped }.map { $0.edge })
      for edge in edges { updateOverlayForEdge(edge, animated: false) }
    }
    rebuildEventMonitor()
  }

  /// 在目标进程的 AX 窗口列表中按 CGWindowID 精确查找窗口（P0-7）。
  /// 找不到返回 nil，调用方必须放弃恢复而不是拿别的窗口顶替。
  private func matchAXWindow(pid: pid_t, windowID: CGWindowID) -> AXUIElement? {
    let axApp = AXUIElementCreateApplication(pid)
    var ref: AnyObject?
    guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &ref) == .success,
          let axWindows = ref as? [AXUIElement] else { return nil }
    for axWin in axWindows {
      var cgID: CGWindowID = 0
      if _AXUIElementGetWindow(axWin, &cgID) == .success, cgID == windowID {
        return axWin
      }
    }
    return nil
  }

  // MARK: - AX Utilities

  private func identifyWindow(at cgLocation: CGPoint) -> IdentifiedWindow? {
    guard let windowList = CGWindowHelpers.getCachedWindowList() else {
      return nil
    }
    for w in windowList {
      guard let pid = CGWindowHelpers.parsePID(from: w),
            let windowID = CGWindowHelpers.parseWindowID(from: w),
            let cgBounds = CGWindowHelpers.parseBounds(from: w) else { continue }
      if cgBounds.contains(cgLocation) {
        let bundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? "?"
        let appName = NSRunningApplication(processIdentifier: pid)?.localizedName ?? "Unknown"
        let title = w[kCGWindowName as String] as? String ?? ""

        let axApp = AXUIElementCreateApplication(pid)
        var ref: AnyObject?
        guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &ref) == .success,
              let axWindows = ref as? [AXUIElement], !axWindows.isEmpty else {
          continue
        }
        let tol: CGFloat = 10
        // cgBounds.origin 和 AX kAXPositionAttribute 都是 CG 坐标系，直接比较。
        // 坐标/尺寸读不到（值不是 AXValue）时视为不匹配——绝不拿 (0,0) 参与比较。
        if let match = axWindows.first(where: { axw in
          guard let pos = getAXPosition(axw), let size = getAXSize(axw) else { return false }
          return abs(pos.x - cgBounds.origin.x) < tol && abs(pos.y - cgBounds.origin.y) < tol &&
                 abs(size.width - cgBounds.width) < tol && abs(size.height - cgBounds.height) < tol
        }) {
          if !isResizable(match) { continue }
          return IdentifiedWindow(pid: pid, windowID: windowID, axElement: match, bundleID: bundleID, appName: appName, windowTitle: title)
        }
        // 兜底只在「该应用恰好只有一个 AX 窗口」时成立：此时不存在错配对象。
        // 多窗口下按顺序取 axWindows[0] 会造成 windowID（取自鼠标下的 CG 窗口）
        // 与 axElement（另一个窗口）错配——alpha 打在 A 窗口、位置写给 B 窗口，
        // 即 P0-7 红线注释定义的"窗口凭空消失级事故"。匹配不到宁可不动作。
        if axWindows.count == 1, isResizable(axWindows[0]) {
          return IdentifiedWindow(pid: pid, windowID: windowID, axElement: axWindows[0], bundleID: bundleID, appName: appName, windowTitle: title)
        }
        Logger.debug(
          "identifyWindow: \(appName) 有 \(axWindows.count) 个 AX 窗口，均未匹配 CG bounds \(cgBounds) — 放弃本次吸附",
          module: "EdgeDock"
        )
      }
    }
    return nil
  }

  private func isInTitleBar(mouseCG: CGPoint, windowID: CGWindowID) -> Bool {
    guard let list = CGWindowHelpers.getCachedWindowList() else { return false }
    for w in list {
      guard let wid = CGWindowHelpers.parseWindowID(from: w), wid == windowID,
            let cgBounds = CGWindowHelpers.parseBounds(from: w) else { continue }
      let appKitBounds = CGWindowHelpers.cgRectToFlipped(cgBounds)
      let mouseAppKit = CGWindowHelpers.cgToFlipped(mouseCG)
      let windowTop = appKitBounds.maxY
      let inH = mouseAppKit.x >= appKitBounds.minX && mouseAppKit.x <= appKitBounds.maxX
      let inV = mouseAppKit.y >= (windowTop - titleBarHeight) && mouseAppKit.y <= windowTop + 10
      return inH && inV
    }
    return false
  }

  private func isResizable(_ ax: AXUIElement) -> Bool {
    var s: DarwinBoolean = false
    AXUIElementIsAttributeSettable(ax, kAXSizeAttribute as CFString, &s)
    return s.boolValue
  }

  func getAXPosition(_ ax: AXUIElement) -> CGPoint? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(ax, kAXPositionAttribute as CFString, &value) == .success else { return nil }
    // 值不是 AXValue 时返回 nil（此前会返回 (0,0) 伪坐标，被当成真实位置参与判定）
    return AXValueHelpers.point(from: value)
  }

  func getAXSize(_ ax: AXUIElement) -> CGSize? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(ax, kAXSizeAttribute as CFString, &value) == .success else { return nil }
    // 值不是 AXValue 时返回 nil（此前会返回 0×0 伪尺寸）
    return AXValueHelpers.size(from: value)
  }

  /// AX 位置写入。返回是否成功（AXError == .success）：恢复路径要感知
  /// 「无辅助功能权限 / 镜像 App 拒绝写入」导致的静默失败，否则 uninstall
  /// 会在窗口实际没回到屏幕内时仍然删除持久化记录（BUG-12）。
  /// 现有调用方不关心结果，@discardableResult 保持接口兼容。
  @discardableResult
  func setAXPosition(_ ax: AXUIElement, position: CGPoint) -> Bool {
    var pos = position
    guard let value = AXValueCreate(.cgPoint, &pos) else { return false }
    return AXUIElementSetAttributeValue(ax, kAXPositionAttribute as CFString, value) == .success
  }

  @discardableResult
  func setAXSize(_ ax: AXUIElement, size: CGSize) -> Bool {
    var sz = size
    guard let value = AXValueCreate(.cgSize, &sz) else { return false }
    return AXUIElementSetAttributeValue(ax, kAXSizeAttribute as CFString, value) == .success
  }

  // MARK: - Coordinate Conversion

  private func axToNSScreenPosition(_ axPos: CGPoint, windowSize: CGSize) -> CGPoint {
    guard let ps = NSScreen.screens.first else { return axPos }
    return CGPoint(x: axPos.x, y: ps.frame.height - axPos.y - windowSize.height)
  }

  private func nsscreenToAXPosition(_ nsPos: CGPoint, windowSize: CGSize) -> CGPoint {
    guard let ps = NSScreen.screens.first else { return nsPos }
    return CGPoint(x: nsPos.x, y: ps.frame.height - nsPos.y - windowSize.height)
  }

  private func getCGWindowBounds(windowID: CGWindowID) -> CGRect? {
    guard let list = CGWindowHelpers.getCachedWindowList() else { return nil }
    for w in list { if let id = CGWindowHelpers.parseWindowID(from: w), id == windowID { return CGWindowHelpers.parseBounds(from: w) } }
    return nil
  }
}
