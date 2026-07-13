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
import CoreGraphics

// MARK: - Private APIs

@_silgen_name("CGSMainConnectionID")
func CGSMainConnectionID() -> CInt

@_silgen_name("CGSSetWindowAlpha")
private func CGSSetWindowAlpha(_ cid: CInt, _ wid: CInt, _ alpha: Float) -> CGError

@_silgen_name("_AXUIElementGetWindow")
private func _AXUIElementGetWindow(_ element: AXUIElement, _ id: UnsafeMutablePointer<CGWindowID>) -> AXError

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

private struct PersistedSession: Codable {
  let pid: pid_t
  let windowID: CGWindowID
  let bundleID: String
  let appName: String
  let windowTitle: String
  let savedFrameX: CGFloat
  let savedFrameY: CGFloat
  let savedFrameW: CGFloat
  let savedFrameH: CGFloat
  let edge: String
  let screenID: String
  let colorIndex: Int
}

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

  // MARK: - Overlays (one per screen edge)
  private var leftOverlay: EdgeDockOverlayWindow?
  private var rightOverlay: EdgeDockOverlayWindow?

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

  // MARK: - Drag Indicator
  private var dragIndicatorWindow: NSWindow?

  // MARK: - Peek State
  private var peekedSessionID: String?
  private var peekAnimationTimer: Timer?
  private var peekColorBorder: EdgeDockPeekBorder?
  
  // MARK: - Lock State
  private var lockedSessionIDs: Set<String> = []
  private var lockOrder: [String] = [] // Tracks order of locked sessions (for z-order)
  private var targetSessionID: String? // Session targeted by user click (for hotkey)
  private var lockPositionTimers: [String: Timer] = [:] // Track locked window positions
  private var highlightBorders: [String: EdgeDockHighlightBorder] = [:] // sessionID -> border
  private var lockedDragSessionID: String? // Session being dragged while locked
  private var lockedDragInitialEdgeX: CGFloat = 0 // Edge X position at drag start
  private var appActivationObserver: NSObjectProtocol?
  private var appTerminationObserver: NSObjectProtocol?

  // MARK: - Auto-Hide Timer (2s)
  private var autoHideTimer: Timer?

  // MARK: - Mutual Exclusion
  private var isMCActive = false
  private var isArrangementActive = false

  // MARK: - Persistence
  private let persistenceKey = "com.toolbox.edgeDock.v2.sessions"

  // MARK: - Configuration
  private static let approachDistance: CGFloat = 60
  private static let dockDistance: CGFloat = 5
  private static let unlockDistance: CGFloat = 100
  private let titleBarHeight: CGFloat = 60
  private let pollingInterval: TimeInterval = 0.03
  private let ignoredBundleIDs: Set<String> = ["com.apple.dock", "com.apple.finder", "com.toolbox.app"]
  private let deepHideOffset: CGFloat = 20000
  private var hideSettleWork: [CGWindowID: DispatchWorkItem] = [:]

  // MARK: - Init

  init(settingsService: SettingsService) {
    self.settingsService = settingsService
  }

  // MARK: - Install / Uninstall

  func install() {
    // 使用 NSEvent Monitor 替代 CGEvent Tap（更轻量，不需要 AX 权限）
    let eventMask: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseDragged, .leftMouseUp, .flagsChanged]
    eventMonitor = NSEvent.addGlobalMonitorForEvents(matching: eventMask) { [weak self] event in
      self?.handleNSEvent(event)
    }

    leftOverlay = EdgeDockOverlayWindow(edge: "left")
    rightOverlay = EdgeDockOverlayWindow(edge: "right")
    bindOverlayCallbacks()

    recoverPersistedSessions()
    
    // Monitor app activation to show/hide highlight borders
    appActivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
    ) { [weak self] notification in
      self?.handleAppActivated(notification: notification)
    }

    // 监听应用退出，清理对应的 EdgeDock session
    appTerminationObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main
    ) { [weak self] notification in
      guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
      self?.handleAppTerminated(pid: app.processIdentifier)
    }
    
    Logger.info("EdgeDock coordinator installed (v2.1, recovered \(sessions.count) sessions)", module: "EdgeDock")
  }

  func uninstall() {
    assertOnMainThread()
    stopPolling()
    stopAutoHideTimer()
    cancelPeekAnimation()
    dragIndicatorWindow?.orderOut(nil)
    dragIndicatorWindow = nil
    
    // Clean up all highlight borders
    for (_, border) in highlightBorders { border.orderOut(nil) }
    highlightBorders.removeAll()
    lockedSessionIDs.removeAll()
    lockOrder.removeAll()
    targetSessionID = nil
    lockedDragSessionID = nil
    
    // Clean up position tracking timers
    for (_, timer) in lockPositionTimers { timer.invalidate() }
    lockPositionTimers.removeAll()
    
    // Clean up observers
    if let observer = appActivationObserver {
      NSWorkspace.shared.notificationCenter.removeObserver(observer)
      appActivationObserver = nil
    }
    if let observer = appTerminationObserver {
      NSWorkspace.shared.notificationCenter.removeObserver(observer)
      appTerminationObserver = nil
    }

    // 移除 NSEvent Monitor
    if let monitor = eventMonitor {
      NSEvent.removeMonitor(monitor)
      eventMonitor = nil
    }

    // Restore all docked windows
    for session in sessions.values where session.isSnapped {
      restoreWindowToVisible(session: session)
    }
    sessions.removeAll()

    leftOverlay?.hideOverlay()
    rightOverlay?.hideOverlay()
    leftOverlay = nil; rightOverlay = nil
    UserDefaults.standard.removeObject(forKey: persistenceKey)
    Logger.info("EdgeDock coordinator uninstalled", module: "EdgeDock")
  }

  // MARK: - Mutual Exclusion

  func setMCActive(_ active: Bool) { isMCActive = active; if active { resetDragState() } }
  func setArrangementActive(_ active: Bool) { isArrangementActive = active }

  // MARK: - Suspend / Resume (合盖休眠)

  /// 合盖时：移除 NSEvent Monitor + 停止所有 Timer
  func suspend() {
    stopPolling()
    stopAutoHideTimer()
    cancelPeekAnimation()
    // 停止所有锁定窗口的位置追踪 Timer
    for (_, timer) in lockPositionTimers { timer.invalidate() }
    lockPositionTimers.removeAll()
    if let monitor = eventMonitor {
      NSEvent.removeMonitor(monitor)
      eventMonitor = nil
    }
    Logger.info("EdgeDock suspended", module: "EdgeDock")
  }

  /// 开盖时：重新安装 NSEvent Monitor + 重新隐藏所有吸附窗口
  func resume() {
    guard eventMonitor == nil else { return }
    let eventMask: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseDragged, .leftMouseUp, .flagsChanged]
    eventMonitor = NSEvent.addGlobalMonitorForEvents(matching: eventMask) { [weak self] event in
      self?.handleNSEvent(event)
    }

    // 重新隐藏所有已吸附的窗口（防止合盖期间系统将窗口移回屏幕内）
    for session in sessions.values where session.isSnapped {
      let screen = screenForSession(session)
      let axPos = nsscreenToAXPosition(session.savedFrame.origin, windowSize: session.savedFrame.size)
      hideWindow(axElement: session.axElement, windowID: session.windowID,
                 edge: session.edge, windowWidth: session.savedFrame.width,
                 axY: axPos.y, screen: screen)
    }

    Logger.info("EdgeDock resumed (\(sessions.count) docked windows re-hidden)", module: "EdgeDock")
  }

  /// 恢复所有已吸附的窗口到可见状态（用于崩溃恢复或用户手动恢复）
  func restoreAllWindows() {
    assertOnMainThread()
    let snappedSessions = sessions.values.filter { $0.isSnapped }
    guard !snappedSessions.isEmpty else { return }

    for session in snappedSessions {
      restoreWindowToVisible(session: session, animated: false)
    }
    sessions.removeAll()
    UserDefaults.standard.removeObject(forKey: persistenceKey)

    // 更新 overlay
    let edges = Set(snappedSessions.map { $0.edge })
    for edge in edges { updateOverlayForEdge(edge) }

    Logger.info("Restored \(snappedSessions.count) docked windows", module: "EdgeDock")
  }

  /// 当前吸附的窗口数量
  var dockedWindowCount: Int {
    return sessions.values.filter { $0.isSnapped }.count
  }

  // MARK: - NSEvent Handling

  private func handleNSEvent(_ event: NSEvent) {
    guard !isMCActive else { return }
    guard !settingsService.isPaused else { return }
    guard settingsService.enableEdgeDock else { return }

    // NSEvent.mouseLocation 是 AppKit 坐标（左下角原点），转换为 CG 坐标（左上角原点）
    let cgLocation = CGWindowHelpers.flippedPointToCG(NSEvent.mouseLocation)

    switch event.type {
    case .leftMouseDown:
      handleMouseDown(cgLocation: cgLocation, modifiers: event.modifierFlags)
    case .leftMouseDragged:
      handleMouseDragged(cgLocation: cgLocation)
    case .leftMouseUp:
      handleMouseUp(cgLocation: cgLocation)
    case .flagsChanged:
      handleFlagsChanged(modifiers: event.modifierFlags)
    default:
      break
    }
  }

  private func handleMouseDown(cgLocation: CGPoint, modifiers: NSEvent.ModifierFlags) {
    resetDragState()
    guard let identified = identifyWindow(at: cgLocation) else { return }
    
    // Check if clicking on a locked session
    let key = "\(identified.pid)_\(identified.windowID)"
    if lockedSessionIDs.contains(key) {
      targetSessionID = key
      // Set up drag-to-unlock tracking
      lockedDragSessionID = key
      if let session = sessions[key], let screen = NSScreen.screens.first(where: { $0.localizedName == session.screenID }) {
        lockedDragInitialEdgeX = (session.edge == "left") ? screen.frame.minX : screen.frame.maxX
      }
      isDragging = true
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
    draggedWindow = identified
    hasWindowMoved = false
    if let cgBounds = getCGWindowBounds(windowID: identified.windowID) {
      initialWindowPosition = cgBounds.origin
    }
  }
  
  private func handleMouseDragged(cgLocation: CGPoint) {
    guard isDragging, let identified = draggedWindow, let initialPos = initialWindowPosition else { return }
    
    // Drag-to-unlock: check if locked window moved far enough from edge
    if let sessionID = lockedDragSessionID, let session = sessions[sessionID] {
      if let currentBounds = getCGWindowBounds(windowID: identified.windowID) {
        let distFromEdge: CGFloat
        if session.edge == "left" {
          let screenMinX = NSScreen.screens.first(where: { $0.localizedName == session.screenID })?.frame.minX ?? 0
          distFromEdge = currentBounds.origin.x - screenMinX
        } else {
          let screenMaxX = NSScreen.screens.first(where: { $0.localizedName == session.screenID })?.frame.maxX ?? 0
          distFromEdge = screenMaxX - (currentBounds.origin.x + currentBounds.width)
        }
        if distFromEdge > Self.unlockDistance {
          Logger.info("Drag-to-unlock: \(session.appName) moved \(distFromEdge)px from edge", module: "EdgeDock")
          // Clean up lock state directly (skip unlockSession's hide animation)
          session.isLocked = false
          session.isPeeking = false
          lockedSessionIDs.remove(sessionID)
          lockOrder.removeAll { $0 == sessionID }
          if targetSessionID == sessionID { targetSessionID = nil }
          stopLockPositionTracking(sessionID: sessionID)
          highlightBorders[sessionID]?.orderOut(nil)
          highlightBorders.removeValue(forKey: sessionID)
          performUndock(key: sessionID, animated: false)
          resetDragState()
        }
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
    defer { resetDragState() }
    guard isDragging, hasWindowMoved else { return }
    guard lockedDragSessionID == nil else { return }

    guard let edgeInfo = getScreenEdgeInfo(for: cgLocation, threshold: Self.dockDistance) else { return }
    performDock(edge: edgeInfo.edge, screen: edgeInfo.screen)
  }
  
  // MARK: - Control+Option Hotkey
  
  // MARK: - Control+Option Hotkey (via NSEvent flagsChanged)

  private var wasControlOptionPressed = false

  private func handleFlagsChanged(modifiers: NSEvent.ModifierFlags) {
    let controlOptionPressed = modifiers.contains(.control) && modifiers.contains(.option)
    
    // Only trigger on the transition: not pressed → pressed
    if controlOptionPressed && !wasControlOptionPressed {
      wasControlOptionPressed = true
      // Priority: peekedSessionID (hovering) > targetSessionID (clicked locked window)
      if let sessionID = peekedSessionID ?? targetSessionID {
        toggleLock(sessionID: sessionID)
      }
    } else if !controlOptionPressed {
      wasControlOptionPressed = false
    }
  }
  
  private func toggleLock(sessionID: String) {
    guard let session = sessions[sessionID] else { return }
    
    if session.isLocked {
      unlockSession(sessionID: sessionID)
    } else {
      lockSession(sessionID: sessionID)
    }
  }
  
  private func lockSession(sessionID: String) {
    guard let session = sessions[sessionID], !session.isLocked else { return }
    
    // Cancel any in-flight peek animation — two competing timers would fight
    // over the window position, leaving ~40px visible after unlock.
    if peekedSessionID == sessionID {
      peekAnimationTimer?.invalidate(); peekAnimationTimer = nil
      peekColorBorder?.orderOut(nil); peekColorBorder = nil
      session.stopPeekLeaveTimer()
    }
    
    session.isLocked = true
    lockedSessionIDs.insert(sessionID)
    lockOrder.append(sessionID)
    
    // Show highlight border at window position
    showHighlightBorder(session: session)
    
    // Start tracking locked window position
    startLockPositionTracking(sessionID: sessionID)
    
    // Stop auto-hide timer for locked session
    stopAutoHideTimer()
    
    // Update line strip to show locked state
    updateOverlayForEdge(session.edge)
    
    // Ensure locked window is raised to front
    NSRunningApplication(processIdentifier: session.pid)?.activate()
    AXUIElementPerformAction(session.axElement, kAXRaiseAction as CFString)
    
    Logger.info("Session locked: \(session.appName)", module: "EdgeDock")
  }
  
  private func showHighlightBorder(session: EdgeDockSession) {
    highlightBorders[session.id]?.orderOut(nil)
    
    // Get current window position
    guard let axPos = getAXPosition(session.axElement),
          let axSize = getAXSize(session.axElement) else { return }
    
    let primaryH = NSScreen.screens.first?.frame.height ?? 1080
    let nsY = primaryH - axPos.y - axSize.height
    let frame = NSRect(x: axPos.x, y: nsY, width: axSize.width, height: axSize.height)
    
    let border = EdgeDockHighlightBorder(frame: frame)
    highlightBorders[session.id] = border
  }
  
  // MARK: - Lock Position Tracking
  
  private func startLockPositionTracking(sessionID: String) {
    stopLockPositionTracking(sessionID: sessionID)
    
    let timer = Timer(timeInterval: 0.2, target: self, selector: #selector(lockPositionTick(_:)), userInfo: sessionID, repeats: true)
    RunLoop.main.add(timer, forMode: .common)
    lockPositionTimers[sessionID] = timer
  }
  
  private func stopLockPositionTracking(sessionID: String) {
    lockPositionTimers[sessionID]?.invalidate()
    lockPositionTimers.removeValue(forKey: sessionID)
  }
  
  @objc private func lockPositionTick(_ timer: Timer) {
    guard let sessionID = timer.userInfo as? String,
          let session = sessions[sessionID],
          session.isLocked else {
      timer.invalidate()
      return
    }
    
    // Get current window position and update highlight border
    guard let currentPos = getAXPosition(session.axElement),
          let currentSize = getAXSize(session.axElement) else { return }
    
    let primaryH = NSScreen.screens.first?.frame.height ?? 1080
    let nsY = primaryH - currentPos.y - currentSize.height
    let borderFrame = NSRect(x: currentPos.x, y: nsY, width: currentSize.width, height: currentSize.height)
    
    highlightBorders[sessionID]?.updateFrame(borderFrame)
  }
  
  private func unlockSession(sessionID: String) {
    guard let session = sessions[sessionID], session.isLocked else { return }
    
    session.isLocked = false
    session.isPeeking = false
    lockedSessionIDs.remove(sessionID)
    lockOrder.removeAll { $0 == sessionID }
    if targetSessionID == sessionID { targetSessionID = nil }
    
    // Stop position tracking and remove highlight border
    stopLockPositionTracking(sessionID: sessionID)
    highlightBorders[sessionID]?.orderOut(nil)
    highlightBorders.removeValue(forKey: sessionID)
    
    // Stop any in-flight peek leave timer so it doesn't interfere
    session.stopPeekLeaveTimer()
    
    // Clear peekedSessionID BEFORE hiding, so overlay rebuild
    // won't trigger handleLineHover → peekWindow to re-peek this window.
    if peekedSessionID == sessionID { peekedSessionID = nil }
    
    // Use hideWindow() (same 3-step strategy as initial dock) instead of
    // animateSmoothX(). Special windows like phone-mirror can lag behind
    // during rapid AX position changes in animation, leaving ~40px visible.
    let screen = screenForSession(session)
    let axSavedPos = nsscreenToAXPosition(session.savedFrame.origin, windowSize: session.savedFrame.size)
    hideWindow(axElement: session.axElement, windowID: session.windowID,
               edge: session.edge, windowWidth: session.savedFrame.width,
               axY: axSavedPos.y, screen: screen)
    
    // Defer overlay rebuild to avoid showLineStrip() triggering mouseEntered
    // which would re-peek the window via handleLineHover → peekWindow.
    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      self.updateOverlayForEdge(session.edge)
      
      // Start auto-hide timer if no other sessions are locked
      if self.lockedSessionIDs.isEmpty {
        self.startAutoHideTimer()
      }
    }
    
    Logger.info("Session unlocked: \(session.appName)", module: "EdgeDock")
  }
  
  // MARK: - App Activation (show/hide highlight borders based on focus)
  
  private func handleAppActivated(notification: Notification) {
    guard !lockedSessionIDs.isEmpty else { return }
    
    guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
    let activatedPID = app.processIdentifier
    
    // Check if the activated app owns any locked session
    let isLockedApp = sessions.values.contains { $0.isLocked && $0.pid == activatedPID }
    
    if isLockedApp {
      // Show highlight borders for locked sessions of this app
      for (id, session) in sessions where session.isLocked && session.pid == activatedPID {
        if let border = highlightBorders[id], let pos = getAXPosition(session.axElement), let size = getAXSize(session.axElement) {
          let primaryH = NSScreen.screens.first?.frame.height ?? 1080
          let nsY = primaryH - pos.y - size.height
          border.updateFrame(NSRect(x: pos.x, y: nsY, width: size.width, height: size.height))
          border.orderFrontRegardless()
        }
      }
    } else {
      // Another app activated — hide all highlight borders
      for (_, border) in highlightBorders { border.orderOut(nil) }
    }
  }

  /// 应用退出时：清理对应的 EdgeDock session，恢复窗口
  private func handleAppTerminated(pid: pid_t) {
    let terminatedSessions = sessions.filter { $0.value.pid == pid && $0.value.isSnapped }
    guard !terminatedSessions.isEmpty else { return }

    let affectedEdges = Set(terminatedSessions.values.map { $0.edge })

    for (key, session) in terminatedSessions {
      restoreWindowToVisible(session: session, animated: false)
      sessions.removeValue(forKey: key)
      Logger.info("Session cleaned up (app terminated): \(session.appName)", module: "EdgeDock")
    }

    for edge in affectedEdges { updateOverlayForEdge(edge) }
    savePersistence()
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

    // Capture window position before significant drag (first poll after movement detected)
    if !preDockFrameCaptured, let identified = draggedWindow {
      preDockFrameCaptured = true
      if let axPos = getAXPosition(identified.axElement),
         let axSize = getAXSize(identified.axElement) {
        let nsPos = axToNSScreenPosition(axPos, windowSize: axSize)
        preDockFrame = NSRect(origin: nsPos, size: axSize)
        Logger.debug("Pre-dock frame captured: \(identified.appName) \(preDockFrame!)", module: "EdgeDock")
      }
    }

    let mouseLoc = NSEvent.mouseLocation
    let cgLoc = CGWindowHelpers.flippedPointToCG(mouseLoc)

    if let info = getScreenEdgeInfo(for: cgLoc, threshold: Self.approachDistance) {
      if currentEdgeInfo?.edge != info.edge || currentEdgeInfo?.screen != info.screen {
        currentEdgeInfo = (info.edge, info.screen)
        showDragIndicator(edge: info.edge, screen: info.screen)
      }
    } else if currentEdgeInfo != nil {
      currentEdgeInfo = nil
      hideDragIndicator()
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

  // MARK: - Drag Indicator (amber glow during drag)

  private func showDragIndicator(edge: String, screen: NSScreen) {
    hideDragIndicator()

    // Always use independent window for drag indicator (don't interfere with overlays)
    let frame = screen.frame
    let indicatorWidth: CGFloat = 4
    let x: CGFloat = (edge == "left") ? frame.minX : (frame.maxX - indicatorWidth)

    let window = NSWindow(
      contentRect: NSRect(x: x, y: frame.minY, width: indicatorWidth, height: frame.height),
      styleMask: .borderless, backing: .buffered, defer: false
    )
    window.isOpaque = false
    window.backgroundColor = .clear
    window.hasShadow = false
    window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.floatingWindow)) + 2)
    window.ignoresMouseEvents = true
    window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]

    let glowView = NSView(frame: NSRect(origin: .zero, size: window.frame.size))
    glowView.wantsLayer = true
    let glowLayer = CALayer()
    glowLayer.backgroundColor = NSColor(calibratedRed: 245/255, green: 158/255, blue: 11/255, alpha: 0.6).cgColor
    glowLayer.shadowColor = NSColor(calibratedRed: 245/255, green: 158/255, blue: 11/255, alpha: 0.4).cgColor
    glowLayer.shadowOffset = .zero; glowLayer.shadowRadius = 8; glowLayer.shadowOpacity = 1.0
    glowView.layer = glowLayer
    window.contentView = glowView
    window.orderFrontRegardless()
    dragIndicatorWindow = window
  }

  private func hideDragIndicator() {
    dragIndicatorWindow?.orderOut(nil)
    dragIndicatorWindow = nil
  }

  private func resetDragState() {
    isDragging = false; hasWindowMoved = false; draggedWindow = nil
    initialWindowPosition = nil; currentEdgeInfo = nil
    preDockFrame = nil; preDockFrameCaptured = false
    lockedDragSessionID = nil
    stopPolling()
    hideDragIndicator()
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

  private func hideWindow(axElement: AXUIElement, windowID: CGWindowID, edge: String, windowWidth: CGFloat, axY: CGFloat, screen: NSScreen) {
    let visX = visualHiddenX(edge: edge, windowWidth: windowWidth, screen: screen)
    let deepX = deepHiddenX(edge: edge, windowWidth: windowWidth, screen: screen)

    // Cancel any pending settle for this window
    hideSettleWork[windowID]?.cancel()
    hideSettleWork.removeValue(forKey: windowID)

    // 1. Move to deep storage first (ensures it's completely off-screen during transition)
    setAXPosition(axElement, position: CGPoint(x: deepX, y: axY))

    // 2. Set alpha to 0.01 (makes window truly invisible at WindowServer level)
    let cid = CGSMainConnectionID()
    let err = CGSSetWindowAlpha(cid, CInt(windowID), 0.01)
    Logger.debug("CGSSetWindowAlpha(0.01) WID=\(windowID) err=\(err)", module: "EdgeDock")

    // 3. After brief delay, settle to visualHidden position (1px off-screen)
    let work = DispatchWorkItem { [weak self] in
      self?.setAXPosition(axElement, position: CGPoint(x: visX, y: axY))
    }
    hideSettleWork[windowID] = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: work)

    Logger.info("Hide: deepX=\(deepX) visX=\(visX) edge=\(edge) screen=\(screen.localizedName) WID=\(windowID)", module: "EdgeDock")
  }

  private func showWindow(axElement: AXUIElement, windowID: CGWindowID) {
    // Restore alpha to fully visible
    let cid = CGSMainConnectionID()
    let err = CGSSetWindowAlpha(cid, CInt(windowID), 1.0)
    Logger.debug("CGSSetWindowAlpha(1.0) WID=\(windowID) err=\(err)", module: "EdgeDock")
  }

  // MARK: - Perform Dock

  private func performDock(edge: String, screen: NSScreen) {
    assertOnMainThread()
    guard let identified = draggedWindow else { return }
    guard let axPos = getAXPosition(identified.axElement),
          let axSize = getAXSize(identified.axElement) else {
      Logger.warning("performDock: cannot get AX position/size", module: "EdgeDock")
      return
    }

    let nsScreenPos = axToNSScreenPosition(axPos, windowSize: axSize)
    let savedFrame = NSRect(origin: nsScreenPos, size: axSize)

    let screenInfo = ScreenInfo(
      screenID: screen.localizedName, frame: screen.frame,
      visibleFrame: screen.visibleFrame, isPrimary: screen == NSScreen.screens.first
    )
    if screenInfo.isAtScreenBoundary(point: NSEvent.mouseLocation) {
      Logger.info("Blocked snap at screen boundary", module: "EdgeDock"); return
    }

    let edgeSessions = sessions.values.filter { $0.edge == edge && $0.isSnapped }
    let colorIndex = edgeSessions.count

    let session = EdgeDockSession(
      pid: identified.pid, windowID: identified.windowID,
      axElement: identified.axElement, bundleID: identified.bundleID,
      appName: identified.appName, windowTitle: identified.windowTitle,
      savedFrame: savedFrame, preDockFrame: preDockFrame,
      edge: edge, screenID: screen.localizedName,
      screenInfo: screenInfo, colorIndex: colorIndex
    )
    sessions[session.id] = session

    // Hide window using SideBar approach
    hideWindow(axElement: identified.axElement, windowID: identified.windowID,
               edge: edge, windowWidth: axSize.width, axY: axPos.y, screen: screen)

    session.snap()
    savePersistence()

    // Show overlay with dock animation (this is the frosted bar)
    Logger.info("performDock: calling updateOverlayForEdge(\(edge))", module: "EdgeDock")
    updateOverlayForEdge(edge)

    Logger.info("Window docked: \(identified.appName) (\(identified.windowID)) to \(edge)", module: "EdgeDock")
  }

  // MARK: - Perform Undock

  func performUndock(key: String, animated: Bool = true) {
    assertOnMainThread()
    guard let session = sessions[key] else {
      Logger.warning("performUndock: no session for key=\(key)", module: "EdgeDock")
      return
    }

    // If the window is currently peeking, hide it back to docked position first
    if session.isPeeking {
      session.isPeeking = false
      if peekedSessionID == key {
        peekedSessionID = nil
      }
      cancelPeekAnimation()

      // Hide back to docked position (alpha=0.01 + visualHidden)
      let screen = screenForSession(session)
      let axPos = nsscreenToAXPosition(session.savedFrame.origin, windowSize: session.savedFrame.size)
      let hideX = visualHiddenX(edge: session.edge, windowWidth: session.savedFrame.width, screen: screen)
      let cid = CGSMainConnectionID()
      _ = CGSSetWindowAlpha(cid, CInt(session.windowID), 0.01)
      setAXPosition(session.axElement, position: CGPoint(x: hideX, y: axPos.y))
      Logger.debug("performUndock: hid peeked \(session.appName) → x=\(hideX)", module: "EdgeDock")
    }
    
    // Clean up highlight border for this session
    highlightBorders[key]?.orderOut(nil)
    highlightBorders.removeValue(forKey: key)

    cancelPeekAnimation()
    session.unsnap()
    
    // Clean up lock state before removing session
    if session.isLocked {
      session.isLocked = false
      lockedSessionIDs.remove(key)
      lockOrder.removeAll { $0 == key }
      if targetSessionID == key { targetSessionID = nil }
      stopLockPositionTracking(sessionID: key)
    }
    
    restoreWindowToVisible(session: session, animated: animated)
    sessions.removeValue(forKey: key)
    updateOverlayForEdge(session.edge)
    savePersistence()
    NSRunningApplication(processIdentifier: session.pid)?.activate()
    Logger.info("Undocked: \(session.appName) (\(session.windowID))", module: "EdgeDock")
  }

  private func restoreWindowToVisible(session: EdgeDockSession, animated: Bool = true) {
    // Cancel any pending hide settle — prevents async setAXPosition(visX) from
    // firing during the restore animation and pulling the window back off-screen
    hideSettleWork[session.windowID]?.cancel()
    hideSettleWork.removeValue(forKey: session.windowID)

    // 1. Restore alpha
    showWindow(axElement: session.axElement, windowID: session.windowID)

    // 2. Restore size
    setAXSize(session.axElement, size: session.savedFrame.size)

    // 3. Determine restore target:
    //    - Prefer preDockFrame (position before drag) if available
    //    - Otherwise center the window on the associated screen
    let targetFrame: NSRect
    if let preDock = session.preDockFrame, preDock.width > 0, preDock.height > 0 {
      targetFrame = preDock
      Logger.debug("Restoring to pre-dock position: \(preDock)", module: "EdgeDock")
    } else {
      // Center on the screen where the window was docked
      let screen = NSScreen.screens.first { $0.localizedName == session.screenID } ?? NSScreen.main!
      let sf = screen.visibleFrame
      let w = session.savedFrame.width
      let h = session.savedFrame.height
      let cx = sf.midX - w / 2
      let cy = sf.midY - h / 2
      targetFrame = NSRect(x: cx, y: cy, width: w, height: h)
      Logger.debug("Restoring to screen center: \(targetFrame)", module: "EdgeDock")
    }

    // 4. Clamp target position to visible screen area
    let restoreScreen = screenForSession(session)
    let vf = restoreScreen.visibleFrame
    let w = targetFrame.width
    let h = targetFrame.height
    let clampedX = max(vf.minX, min(targetFrame.origin.x, vf.maxX - w))
    let clampedY = max(vf.minY, min(targetFrame.origin.y, vf.maxY - h))
    let clampedFrame = NSRect(x: clampedX, y: clampedY, width: w, height: h)

    // 5. Position window
    let axTarget = nsscreenToAXPosition(clampedFrame.origin, windowSize: clampedFrame.size)

    if animated {
      let startX = slideStartX(edge: session.edge, windowWidth: session.savedFrame.width, screen: restoreScreen)
      setAXPosition(session.axElement, position: CGPoint(x: startX, y: axTarget.y))
      animateSmoothX(from: startX, to: axTarget.x, y: axTarget.y,
                     axElement: session.axElement, windowID: nil,
                     alphaFrom: 1.0, alphaTo: 1.0,
                     duration: 0.4, easeOut: true)
    } else {
      setAXPosition(session.axElement, position: axTarget)
    }

    // Raise window to front so it's always on top after undock
    AXUIElementPerformAction(session.axElement, kAXRaiseAction as CFString)

    Logger.info("Restoring \(session.appName) animated=\(animated) → \(axTarget)", module: "EdgeDock")
  }

  // MARK: - Peek

  /// Resolve the NSScreen associated with a session's screenID
  private func screenForSession(_ session: EdgeDockSession) -> NSScreen {
    return NSScreen.screens.first { $0.localizedName == session.screenID } ?? NSScreen.main!
  }

  private func peekWindow(key: String) {
    assertOnMainThread()
    guard let session = sessions[key] else { return }

    // Instantly hide any previously peeked window (no animation — must not coexist)
    // But skip if the previous session is locked — keep it visible
    if let prevKey = peekedSessionID, prevKey != key,
       let prevSession = sessions[prevKey], prevSession.isPeeking, !prevSession.isLocked {
      prevSession.isPeeking = false
      let cid = CGSMainConnectionID()
      _ = CGSSetWindowAlpha(cid, CInt(prevSession.windowID), 0.01)
      let prevScreen = screenForSession(prevSession)
      let prevHideX = visualHiddenX(edge: prevSession.edge, windowWidth: prevSession.savedFrame.width, screen: prevScreen)
      let prevAxY = nsscreenToAXPosition(prevSession.savedFrame.origin, windowSize: prevSession.savedFrame.size).y
      setAXPosition(prevSession.axElement, position: CGPoint(x: prevHideX, y: prevAxY))
      Logger.debug("Instant hide previous peek: \(prevSession.appName)", module: "EdgeDock")
    }

    // Only cancel animation if previous session is not locked
    // (locked sessions should keep their overlay and border)
    if let prevKey = peekedSessionID, let prevSession = sessions[prevKey], prevSession.isLocked {
      // Just invalidate the timer, don't destroy overlay/border
      peekAnimationTimer?.invalidate(); peekAnimationTimer = nil
    } else {
      cancelPeekAnimation()
    }

    session.isPeeking = true
    peekedSessionID = key

    showWindow(axElement: session.axElement, windowID: session.windowID)
    setAXSize(session.axElement, size: session.savedFrame.size)

    let screen = screenForSession(session)
    let axSavedPos = nsscreenToAXPosition(session.savedFrame.origin, windowSize: session.savedFrame.size)
    let startX = slideStartX(edge: session.edge, windowWidth: session.savedFrame.width, screen: screen)
    setAXPosition(session.axElement, position: CGPoint(x: startX, y: axSavedPos.y))

    // Peek: fully visible, flush against the session's screen edge (not global edge)
    let screenFrame = screen.frame
    let visibleFrame = screen.visibleFrame
    let peekX: CGFloat = (session.edge == "left")
      ? screenFrame.minX                                    // window's left edge at screen left
      : (screenFrame.maxX - session.savedFrame.width)       // window's right edge at screen right
    
    // Ensure Y position keeps window fully on screen
    // visibleFrame is in AppKit coords (Y up from bottom); axSavedPos is in CG/AX coords (Y down from primary top).
    // Convert visibleFrame bounds to CG/AX coords before clamping.
    let windowH = session.savedFrame.height
    let primaryH = NSScreen.screens.first?.frame.height ?? 1080
    let cgVisTopY = primaryH - visibleFrame.maxY
    let cgVisBottomY = primaryH - visibleFrame.minY - windowH
    let peekY: CGFloat = min(max(axSavedPos.y, cgVisTopY), cgVisBottomY)

    animateSmoothX(from: startX, to: peekX, y: peekY,
                   axElement: session.axElement, windowID: session.windowID,
                   alphaFrom: 1.0, alphaTo: 1.0,
                   duration: 0.35, easeOut: true)

    // Raise window to front so it's always on top of other peeked windows
    NSRunningApplication(processIdentifier: session.pid)?.activate()
    AXUIElementPerformAction(session.axElement, kAXRaiseAction as CFString)

    // Hide highlight borders — peeked window should be on top
    for (_, border) in highlightBorders { border.orderOut(nil) }

    showPeekColorBorder(session: session, peekX: peekX, peekY: peekY, screen: screen)
    
    // Don't show overlay on peek — only show on Control+Option
    // Store the peek frame for later use when lock is toggled
    let peekNSY = primaryH - peekY - session.savedFrame.height
    session.lastPeekFrame = NSRect(x: peekX, y: peekNSY, width: session.savedFrame.width, height: session.savedFrame.height)
    
    Logger.debug("Peek: \(session.appName) x: \(startX) → \(peekX) screen=\(screen.localizedName)", module: "EdgeDock")
  }

  private func unpeekWindow() {
    assertOnMainThread()
    guard let key = peekedSessionID, let session = sessions[key] else { return }
    
    // Don't unpeek if session is locked
    guard !session.isLocked else { return }
    
    cancelPeekAnimation()
    session.isPeeking = false

    let screen = screenForSession(session)
    let axSavedPos = nsscreenToAXPosition(session.savedFrame.origin, windowSize: session.savedFrame.size)

    // Use hideWindow() directly — same proven 3-step strategy as initial dock.
    hideWindow(axElement: session.axElement, windowID: session.windowID,
               edge: session.edge, windowWidth: session.savedFrame.width,
               axY: axSavedPos.y, screen: screen)

    peekedSessionID = nil
    
    // Re-show highlight borders for any remaining locked sessions
    for (id, border) in highlightBorders {
      if let s = sessions[id], s.isLocked, let pos = getAXPosition(s.axElement), let size = getAXSize(s.axElement) {
        let primaryH = NSScreen.screens.first?.frame.height ?? 1080
        let nsY = primaryH - pos.y - size.height
        border.updateFrame(NSRect(x: pos.x, y: nsY, width: size.width, height: size.height))
        border.orderFrontRegardless()
      }
    }
    
    Logger.debug("Unpeek: \(session.appName) → hideWindow edge=\(session.edge) screen=\(screen.localizedName)", module: "EdgeDock")
  }

  private func cancelPeekAnimation() {
    peekAnimationTimer?.invalidate(); peekAnimationTimer = nil
    peekColorBorder?.orderOut(nil); peekColorBorder = nil
  }

  private func showPeekColorBorder(session: EdgeDockSession, peekX: CGFloat, peekY: CGFloat, screen: NSScreen) {
    peekColorBorder?.orderOut(nil)
    let color = EdgeDockColors.nsColor(at: session.colorIndex)
    let bw: CGFloat = 3
    let primaryH = NSScreen.screens.first?.frame.height ?? 1080
    let nsY = primaryH - peekY - session.savedFrame.height

    let borderFrame: NSRect = (session.edge == "left")
      ? NSRect(x: peekX - bw, y: nsY, width: bw, height: session.savedFrame.height)
      : NSRect(x: peekX + session.savedFrame.width, y: nsY, width: bw, height: session.savedFrame.height)

    peekColorBorder = EdgeDockPeekBorder(frame: borderFrame, color: color)
  }

  // MARK: - Overlay Management

  private func overlay(for edge: String) -> EdgeDockOverlayWindow? {
    return (edge == "left") ? leftOverlay : rightOverlay
  }

  func updateOverlayForEdge(_ edge: String) {
    assertOnMainThread()
    guard let ov = overlay(for: edge) else { return }
    let edgeSessions = sessions.values.filter { $0.edge == edge && $0.isSnapped }

    Logger.debug("updateOverlayForEdge(\(edge)): \(edgeSessions.count) snapped sessions, mode=\(ov.currentMode)", module: "EdgeDock")

    if edgeSessions.isEmpty {
      ov.hideOverlay()
      stopAutoHideTimer()
      return
    }

    let newest = edgeSessions.max { $0.colorIndex < $1.colorIndex }!
    let screen = NSScreen.screens.first { $0.localizedName == newest.screenID }
      ?? NSScreen.screens.first { $0.frame.contains(NSPoint(x: newest.savedFrame.midX, y: newest.savedFrame.midY)) }
      ?? NSScreen.main!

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

    switch ov.currentMode {
    case .hidden, .bar:
      ov.showDockAnimation(entries: entries, edge: edge, screen: screen)
    case .lineStrip:
      ov.showLineStrip(entries: entries, edge: edge, screen: screen)
    }

    // bar 模式由 BarClickWindow 处理视觉，overlay 保持隐藏不拦截事件
    if ov.currentMode == .lineStrip {
      ov.orderFrontRegardless()
    }
    ensureOtherOverlayVisible(currentEdge: edge)
    startAutoHideTimer()
    Logger.debug("updateOverlayForEdge: overlay shown, mode=\(ov.currentMode)", module: "EdgeDock")
  }

  private func ensureOtherOverlayVisible(currentEdge: String) {
    if currentEdge == "right", let left = leftOverlay, left.isOverlayVisible, left.currentMode == .lineStrip { left.orderFrontRegardless() }
    else if currentEdge == "left", let right = rightOverlay, right.isOverlayVisible, right.currentMode == .lineStrip { right.orderFrontRegardless() }
  }

  // MARK: - Overlay Callbacks

  private func bindOverlayCallbacks() {
    leftOverlay?.onBarClicked = { [weak self] in self?.handleBarClicked(edge: "left") }
    rightOverlay?.onBarClicked = { [weak self] in self?.handleBarClicked(edge: "right") }
    leftOverlay?.onLineHover = { [weak self] e in self?.handleLineHover(entry: e) }
    rightOverlay?.onLineHover = { [weak self] e in self?.handleLineHover(entry: e) }
    leftOverlay?.onLineUnhover = { [weak self] in self?.handleLineUnhover() }
    rightOverlay?.onLineUnhover = { [weak self] in self?.handleLineUnhover() }
    leftOverlay?.onLineClicked = { [weak self] e in self?.handleLineClicked(entry: e) }
    rightOverlay?.onLineClicked = { [weak self] e in self?.handleLineClicked(entry: e) }
  }

  private func handleBarClicked(edge: String) {
    guard let ov = overlay(for: edge) else { return }
    let edgeSessions = sessions.values.filter { $0.edge == edge && $0.isSnapped }
    guard !edgeSessions.isEmpty else { return }

    // Include all sessions — locked ones will be displayed differently
    let entries = edgeSessions.map { s in
      DockedWindowEntry(pid: s.pid, windowID: s.windowID, axElement: s.axElement,
                        bundleID: s.bundleID, appName: s.appName, windowTitle: s.windowTitle,
                        savedFrame: s.savedFrame, preDockFrame: s.preDockFrame,
                        edge: s.edge, screenID: s.screenID,
                        colorIndex: s.colorIndex, isLocked: s.isLocked)
    }

    Logger.info("Bar clicked: \(edge) edge, \(entries.count) entries", module: "EdgeDock")
    ov.hideBar()
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in
      guard let self = self, let screen = ov.associatedScreen else { return }
      ov.showLineStrip(entries: entries, edge: edge, screen: screen)
      self.startAutoHideTimer()
    }
  }

  private func handleLineHover(entry: DockedWindowEntry) {
    // Skip locked sessions — don't trigger peek
    guard !entry.isLocked else { return }
    
    stopAutoHideTimer()
    let key = "\(entry.pid)_\(entry.windowID)"
    // Stop the PREVIOUS peeked session's leave timer (not the new entry's),
    // because handleLineUnhover started the timer on the old session
    if let prevKey = peekedSessionID, prevKey != key {
      sessions[prevKey]?.stopPeekLeaveTimer()
      
      // If previous session is locked, ensure new peek appears above it
      if let prevSession = sessions[prevKey], prevSession.isLocked {
        // The new peek will automatically be on top due to window ordering
        Logger.debug("Peeking over locked session: \(prevSession.appName)", module: "EdgeDock")
      }
    }
    peekWindow(key: key)
  }

  private func handleLineUnhover() {
    guard let key = peekedSessionID, let session = sessions[key] else { return }
    session.startPeekLeaveTimer { [weak self] in
      self?.unpeekWindow()
      // Only start auto-hide timer when mouse has left the overlay entirely
      let mouseLoc = NSEvent.mouseLocation
      let stillOverLeft = self?.leftOverlay?.frame.contains(mouseLoc) ?? false
      let stillOverRight = self?.rightOverlay?.frame.contains(mouseLoc) ?? false
      if !stillOverLeft && !stillOverRight {
        self?.startAutoHideTimer()
      }
    }
  }

  private func handleLineClicked(entry: DockedWindowEntry) {
    let key = "\(entry.pid)_\(entry.windowID)"
    
    if entry.isLocked {
      Logger.info("Line clicked (locked): unlocking and undocking \(entry.appName)", module: "EdgeDock")
      unlockSession(sessionID: key)
      performUndock(key: key)
    } else {
      Logger.info("Line clicked: \(entry.appName) key=\(key)", module: "EdgeDock")
      unpeekWindow()
      performUndock(key: key)
    }
  }

  // MARK: - Auto-Hide Timer (2s)

  private func startAutoHideTimer() {
    stopAutoHideTimer()
    autoHideTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: false) { [weak self] _ in
      self?.collapseAllOverlays()
    }
  }
  private func stopAutoHideTimer() { autoHideTimer?.invalidate(); autoHideTimer = nil }
  private func collapseAllOverlays() {
    if leftOverlay?.currentMode == .lineStrip { leftOverlay?.collapseToBar() }
    if rightOverlay?.currentMode == .lineStrip { rightOverlay?.collapseToBar() }
  }

  // MARK: - Smooth Easing Animation

  private func animateSmoothX(from startX: CGFloat, to endX: CGFloat, y: CGFloat,
                              axElement: AXUIElement, windowID: CGWindowID?,
                              alphaFrom: Float, alphaTo: Float,
                              duration: TimeInterval, easeOut: Bool,
                              completion: (() -> Void)? = nil) {
    let fps: CGFloat = 60
    let totalFrames = max(Int(duration * Double(fps)), 1)
    var frame = 0
    let cid = windowID != nil ? CGSMainConnectionID() : 0

    let timer = Timer(timeInterval: 1.0 / Double(fps), repeats: true) { t in
      frame += 1
      let rawProgress = min(CGFloat(frame) / CGFloat(totalFrames), 1.0)
      // Cubic ease-out: fast start, smooth deceleration
      // Cubic ease-in: smooth acceleration, fast end
      let easedProgress: CGFloat = easeOut
        ? (1.0 - pow(1.0 - rawProgress, 3))
        : (rawProgress * rawProgress * rawProgress)
      let x = startX + (endX - startX) * easedProgress
      self.setAXPosition(axElement, position: CGPoint(x: x, y: y))
      if windowID != nil {
        let alpha = alphaFrom + (alphaTo - alphaFrom) * Float(easedProgress)
        _ = CGSSetWindowAlpha(cid, CInt(windowID!), alpha)
      }
      if frame >= totalFrames {
        t.invalidate()
        self.setAXPosition(axElement, position: CGPoint(x: endX, y: y))
        if windowID != nil { _ = CGSSetWindowAlpha(cid, CInt(windowID!), alphaTo) }
        completion?()
      }
    }
    RunLoop.main.add(timer, forMode: .common)
    peekAnimationTimer?.invalidate()
    peekAnimationTimer = timer
  }

  // MARK: - Spring Animation (X-axis)

  private func animateSpringX(from startX: CGFloat, to endX: CGFloat, y: CGFloat,
                              axElement: AXUIElement, duration: TimeInterval,
                              damping: CGFloat, stiffness: CGFloat,
                              completion: (() -> Void)? = nil) {
    let fps: CGFloat = 60; let dt: CGFloat = 1.0 / fps
    let totalFrames = Int(duration * Double(fps))
    var position = startX; var velocity: CGFloat = 0; var frame = 0

    let timer = Timer(timeInterval: 1.0 / Double(fps), repeats: true) { t in
      frame += 1
      let displacement = position - endX
      velocity += (-stiffness * displacement - damping * velocity) * dt
      position += velocity * dt
      self.setAXPosition(axElement, position: CGPoint(x: position, y: y))
      if frame >= totalFrames {
        t.invalidate()
        self.setAXPosition(axElement, position: CGPoint(x: endX, y: y))
        completion?()
      }
    }
    RunLoop.main.add(timer, forMode: .common)
  }

  private func animateSpringWithAlpha(from startX: CGFloat, to endX: CGFloat, y: CGFloat,
                                      axElement: AXUIElement, windowID: CGWindowID,
                                      alphaFrom: Float, alphaTo: Float,
                                      duration: TimeInterval, damping: CGFloat, stiffness: CGFloat,
                                      completion: (() -> Void)? = nil) {
    let fps: CGFloat = 60; let dt: CGFloat = 1.0 / fps
    let totalFrames = Int(duration * Double(fps))
    var position = startX; var velocity: CGFloat = 0; var frame = 0
    let cid = CGSMainConnectionID()

    let timer = Timer(timeInterval: 1.0 / Double(fps), repeats: true) { t in
      frame += 1
      let progress = CGFloat(frame) / CGFloat(totalFrames)
      let displacement = position - endX
      velocity += (-stiffness * displacement - damping * velocity) * dt
      position += velocity * dt
      self.setAXPosition(axElement, position: CGPoint(x: position, y: y))
      _ = CGSSetWindowAlpha(cid, CInt(windowID), alphaFrom + (alphaTo - alphaFrom) * Float(progress))
      if frame >= totalFrames {
        t.invalidate()
        self.setAXPosition(axElement, position: CGPoint(x: endX, y: y))
        _ = CGSSetWindowAlpha(cid, CInt(windowID), alphaTo)
        completion?()
      }
    }
    RunLoop.main.add(timer, forMode: .common)
    peekAnimationTimer = timer
  }

  // MARK: - Persistence

  private func savePersistence() {
    let entries = sessions.values.filter { $0.isSnapped }.map { s in
      PersistedSession(pid: s.pid, windowID: s.windowID, bundleID: s.bundleID,
                       appName: s.appName, windowTitle: s.windowTitle,
                       savedFrameX: s.savedFrame.origin.x, savedFrameY: s.savedFrame.origin.y,
                       savedFrameW: s.savedFrame.width, savedFrameH: s.savedFrame.height,
                       edge: s.edge, screenID: s.screenID, colorIndex: s.colorIndex)
    }
    if let data = try? JSONEncoder().encode(entries) {
      UserDefaults.standard.set(data, forKey: persistenceKey)
    }
  }

  private func recoverPersistedSessions() {
    assertOnMainThread()
    guard let data = UserDefaults.standard.data(forKey: persistenceKey),
          let entries = try? JSONDecoder().decode([PersistedSession].self, from: data) else { return }

    for entry in entries {
      guard NSRunningApplication(processIdentifier: entry.pid) != nil else { continue }
      let axApp = AXUIElementCreateApplication(entry.pid)
      var ref: AnyObject?
      guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &ref) == .success,
            let axWindows = ref as? [AXUIElement], !axWindows.isEmpty else { continue }

      let savedFrame = NSRect(x: entry.savedFrameX, y: entry.savedFrameY,
                              width: entry.savedFrameW, height: entry.savedFrameH)
      let screen = NSScreen.screens.first { $0.localizedName == entry.screenID } ?? NSScreen.main!
      let screenInfo = ScreenInfo(screenID: entry.screenID, frame: screen.frame,
                                  visibleFrame: screen.visibleFrame,
                                  isPrimary: screen == NSScreen.screens.first)

      let session = EdgeDockSession(
        pid: entry.pid, windowID: entry.windowID, axElement: axWindows[0],
        bundleID: entry.bundleID, appName: entry.appName, windowTitle: entry.windowTitle,
        savedFrame: savedFrame, preDockFrame: nil,
        edge: entry.edge, screenID: entry.screenID,
        screenInfo: screenInfo, colorIndex: entry.colorIndex
      )
      sessions[session.id] = session

      // Re-hide using SideBar approach
      let axPos = nsscreenToAXPosition(savedFrame.origin, windowSize: savedFrame.size)
      hideWindow(axElement: axWindows[0], windowID: entry.windowID,
                 edge: entry.edge, windowWidth: savedFrame.width, axY: axPos.y, screen: screen)
      session.snap()
      Logger.info("Recovered: \(entry.appName) → \(entry.edge) edge", module: "EdgeDock")
    }

    let edges = Set(sessions.values.filter { $0.isSnapped }.map { $0.edge })
    for edge in edges { updateOverlayForEdge(edge) }
  }

  // MARK: - AX Utilities

  private func identifyWindow(at cgLocation: CGPoint) -> IdentifiedWindow? {
    guard let windowList = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] else {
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
        // cgBounds.origin 和 AX kAXPositionAttribute 都是 CG 坐标系，直接比较
        if let match = axWindows.first(where: { axw in
          var pos = CGPoint.zero; var posRef: AnyObject?
          AXUIElementCopyAttributeValue(axw, kAXPositionAttribute as CFString, &posRef)
          if let v = posRef { AXValueGetValue(v as! AXValue, .cgPoint, &pos) }
          var size = CGSize.zero; var sizeRef: AnyObject?
          AXUIElementCopyAttributeValue(axw, kAXSizeAttribute as CFString, &sizeRef)
          if let v = sizeRef { AXValueGetValue(v as! AXValue, .cgSize, &size) }
          return abs(pos.x - cgBounds.origin.x) < tol && abs(pos.y - cgBounds.origin.y) < tol &&
                 abs(size.width - cgBounds.width) < tol && abs(size.height - cgBounds.height) < tol
        }) {
          if !isResizable(match) { continue }
          return IdentifiedWindow(pid: pid, windowID: windowID, axElement: match, bundleID: bundleID, appName: appName, windowTitle: title)
        }
        if !isResizable(axWindows[0]) { continue }
        return IdentifiedWindow(pid: pid, windowID: windowID, axElement: axWindows[0], bundleID: bundleID, appName: appName, windowTitle: title)
      }
    }
    return nil
  }

  private func isInTitleBar(mouseCG: CGPoint, windowID: CGWindowID) -> Bool {
    guard let list = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] else { return false }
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
    guard AXUIElementCopyAttributeValue(ax, kAXPositionAttribute as CFString, &value) == .success, let v = value else { return nil }
    var p = CGPoint.zero; AXValueGetValue(v as! AXValue, .cgPoint, &p); return p
  }

  func getAXSize(_ ax: AXUIElement) -> CGSize? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(ax, kAXSizeAttribute as CFString, &value) == .success, let v = value else { return nil }
    var s = CGSize.zero; AXValueGetValue(v as! AXValue, .cgSize, &s); return s
  }

  func setAXPosition(_ ax: AXUIElement, position: CGPoint) {
    var pos = position
    if let value = AXValueCreate(.cgPoint, &pos) { AXUIElementSetAttributeValue(ax, kAXPositionAttribute as CFString, value) }
  }

  func setAXSize(_ ax: AXUIElement, size: CGSize) {
    var sz = size
    if let value = AXValueCreate(.cgSize, &sz) { AXUIElementSetAttributeValue(ax, kAXSizeAttribute as CFString, value) }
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
    guard let list = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] else { return nil }
    for w in list { if let id = CGWindowHelpers.parseWindowID(from: w), id == windowID { return CGWindowHelpers.parseBounds(from: w) } }
    return nil
  }
}
