import AppKit
import CoreGraphics

class WindowArrangementManager: NSObject {

  private enum State {
    case idle
    case approaching
  }

  private let showFraction: CGFloat = 1.0 / 50.0

  private let overlayWindow = ArrangementOverlayWindow()
  private let executor = WindowArrangementExecutor()
  private let settingsService: SettingsService

  private var eventMonitor: Any?
  private var state: State = .idle
  private var isDragging = false
  private var ignoredWindowFeedbackDone = false
  private var mouseButtonHeld = false
  private var draggedAXElement: AXUIElement?
  private var draggedWindowID: CGWindowID?
  private var draggedWindowPID: pid_t?
  private var dragStartTime: Date?
  private var overlayVisible = false
  private var positionPollingTimer: Timer?
  private var ignoredBundleIDs: Set<String> = ["com.apple.dock", "com.apple.finder"]
  private var initialWindowPosition: CGPoint?
  private var hasWindowMoved = false
  private var hoveredOption: Int?
  private var pendingSnapID: UUID?

  /// 排列功能状态变化回调（true = 正在追踪拖拽，false = 空闲）
  var onArrangementStateChange: ((Bool) -> Void)?

  /// 是否处于睡眠状态
  private var isSleeping = false

  init(settingsService: SettingsService) {
    self.settingsService = settingsService
    super.init()
    // 监听睡眠/唤醒
    let center = NSWorkspace.shared.notificationCenter
    center.addObserver(self, selector: #selector(systemWillSleep), name: NSWorkspace.willSleepNotification, object: nil)
    center.addObserver(self, selector: #selector(systemDidWake), name: NSWorkspace.didWakeNotification, object: nil)
  }

  deinit {
    NSWorkspace.shared.notificationCenter.removeObserver(self)
    uninstall()
  }
  
  @objc private func systemWillSleep() {
    isSleeping = true
    suspend()
  }

  @objc private func systemDidWake() {
    isSleeping = false
    resume()
  }

  /// 合盖时：移除 NSEvent Monitor + 停止所有 Timer
  func suspend() {
    cancelPendingSnap()
    stopPolling()
    if let monitor = eventMonitor {
      NSEvent.removeMonitor(monitor)
      eventMonitor = nil
    }
    Logger.info("WindowArrangement suspended", module: "Arrange")
  }

  /// 开盖时：重新安装 NSEvent Monitor
  func resume() {
    guard eventMonitor == nil else { return }
    let eventMask: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseDragged, .leftMouseUp]
    eventMonitor = NSEvent.addGlobalMonitorForEvents(matching: eventMask) { [weak self] event in
      self?.handleNSEvent(event)
    }
    Logger.info("WindowArrangement resumed", module: "Arrange")
  }

  // MARK: - Install / Uninstall / Activate / Deactivate

  /// 初始安装：安装全局 NSEvent Monitor（被动事件驱动：仅鼠标操作时唤醒，idle 时不耗 CPU）
  func install() {
    activate()
    Logger.info("WindowArrangementManager: installed (NSEvent Monitor)", module: "Arrange")
  }

  /// MC 激活时：安装 NSEvent Monitor
  func activate() {
    guard eventMonitor == nil else { return }
    let eventMask: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseDragged, .leftMouseUp]
    eventMonitor = NSEvent.addGlobalMonitorForEvents(matching: eventMask) { [weak self] event in
      self?.handleNSEvent(event)
    }
    Logger.info("WindowArrangementManager activated (MC active)", module: "Arrange")
  }

  /// MC 退出时：移除 NSEvent Monitor
  func deactivate() {
    cancelPendingSnap()
    guard let monitor = eventMonitor else { return }
    NSEvent.removeMonitor(monitor)
    eventMonitor = nil
    stopPolling()
    hideOverlay()
    Logger.info("WindowArrangementManager deactivated (MC inactive)", module: "Arrange")
  }

  func uninstall() {
    cancelPendingSnap()
    stopPolling()
    executor.clearAllSavedStates()
    if let monitor = eventMonitor {
      NSEvent.removeMonitor(monitor)
      eventMonitor = nil
    }
    hideOverlay()
    Logger.info("WindowArrangementManager: uninstalled", module: "Arrange")
  }

  func setMCActive(_ active: Bool) {
    if active {
      cancelPendingSnap()
      hideOverlay()
      resetState()
    }
  }

  // MARK: - NSEvent Handling

  private func handleNSEvent(_ event: NSEvent) {
    guard !settingsService.isPaused else { return }
    guard settingsService.enableWindowArrangement else { return }

    // NSEvent.mouseLocation 是 AppKit 坐标，转换为 CG 坐标
    let cgLocation = CGWindowHelpers.flippedPointToCG(NSEvent.mouseLocation)

    switch event.type {
    case .leftMouseDown:
      handleMouseDown(cgLocation)
    case .leftMouseDragged:
      handleMouseDragged(cgLocation)
    case .leftMouseUp:
      handleMouseUp(cgLocation)
    default:
      break
    }
  }

  private func handleMouseDown(_ loc: CGPoint) {
    cancelPendingSnap()
    resetState()

    // 拖拽开始：窗口列表即将变化，使缓存失效
    CGWindowHelpers.invalidateWindowListCache()

    guard let info = identifyWindow(at: loc) else { return }
    // B-1：访达等忽略窗口——仍跟踪真实拖拽，仅用于失败反馈，不启动排列
    if shouldIgnore(pid: info.pid) || !isResizable(info.axElement) {
      // 只在标题栏按下时挂反馈跟踪（不显示 Snap 条）
      let mouseAppKitIgnored = CGWindowHelpers.cgToFlipped(loc)
      if isInTitleBar(mouseAppKit: mouseAppKitIgnored, axElement: info.axElement, windowID: info.windowID) {
        // 不设 mouseButtonHeld / draggedAXElement：evaluateState 不会进入排列
        isDragging = true
        draggedWindowID = info.windowID
        draggedWindowPID = info.pid
        hasWindowMoved = false
        ignoredWindowFeedbackDone = false
        if let bounds = getCGWindowBounds(windowID: info.windowID) {
          initialWindowPosition = bounds.origin
        }
      }
      return
    }

    // 只在窗口标题栏区域（顶部 60pt）内才启动排列追踪
    // 鼠标从 CGEvent 来是 CG 坐标，需要转为 AppKit 坐标后与窗口位置比较
    let mouseAppKit = CGWindowHelpers.cgToFlipped(loc)
    if !isInTitleBar(mouseAppKit: mouseAppKit, axElement: info.axElement, windowID: info.windowID) {
      return
    }

    isDragging = true
    mouseButtonHeld = true
    draggedAXElement = info.axElement
    draggedWindowID = info.windowID
    draggedWindowPID = info.pid
    dragStartTime = Date()
    hasWindowMoved = false

    // 记录窗口初始位置，等待实际移动后再启动轮询
    if let bounds = getCGWindowBounds(windowID: info.windowID) {
      initialWindowPosition = bounds.origin
    }

    Logger.debug("Arrange: mouseDown PID=\(info.pid) WID=\(info.windowID)", module: "Arrange")
    onArrangementStateChange?(true)
  }

  private func handleMouseDragged(_ loc: CGPoint) {
    guard isDragging else { return }

    // 忽略窗口（访达等）：仅在顶边进入排列触发区时提示一次（与正常排列同热区）
    // ——普通拖动不弹，避免「一拖就提示」的噪音（2026-09-09 李工反馈）
    if draggedAXElement == nil {
      if !ignoredWindowFeedbackDone, let windowID = draggedWindowID,
         let screen = showZoneScreen(forWindowID: windowID) {
        ignoredWindowFeedbackDone = true
        ToastHUD.show("该窗口不支持排列", on: screen)
        Logger.info("Arrange: ignored window entered show zone WID=\(windowID)", module: "Arrange")
      }
      return
    }

    // 检测窗口是否实际移动
    if !hasWindowMoved, let windowID = draggedWindowID, let initialPos = initialWindowPosition {
      if let currentBounds = getCGWindowBounds(windowID: windowID) {
        let dx = abs(currentBounds.origin.x - initialPos.x)
        let dy = abs(currentBounds.origin.y - initialPos.y)
        // 窗口移动超过 5pt 才认为是真正移动
        if dx > 5 || dy > 5 {
          hasWindowMoved = true
          startPolling()
          Logger.debug("Arrange: window started moving WID=\(windowID)", module: "Arrange")
        }
      }
    }
  }

  private func handleMouseUp(_ loc: CGPoint) {
    Logger.debug("Arrange: handleMouseUp isDragging=\(isDragging)", module: "Arrange")
    stopPolling()
    mouseButtonHeld = false

    guard isDragging, let axElement = draggedAXElement else {
      Logger.debug("Arrange: handleMouseUp guard failed, calling onArrangementStateChange(false)", module: "Arrange")
      onArrangementStateChange?(false)  // 确保通知 EdgeDock 排列结束
      resetState()
      return
    }

    let canSnap = (state == .approaching) && (hoveredOption != nil)

    if canSnap, let seg = hoveredOption, let screen = findScreenForCursor() {
      let capturedWindowID = draggedWindowID
      let capturedPID = draggedWindowPID
      let hoverDelay = overlayWindow.snapLayoutsView?.hoverDuration ?? 0.5
      let snapID = UUID()
      pendingSnapID = snapID
      Logger.info("Arrange: validating snap zone=\(seg) on \(screen.localizedName) after \(hoverDelay)s", module: "Arrange")
      // 只安排一次延迟校验；到期后重新读取鼠标位置，不增加常驻监听或轮询。
      DispatchQueue.main.asyncAfter(deadline: .now() + hoverDelay) { [weak self] in
        guard let self = self, self.pendingSnapID == snapID else { return }
        self.pendingSnapID = nil

        guard !self.isSleeping,
              !self.settingsService.isPaused,
              self.settingsService.enableWindowArrangement,
              self.currentHoveredOption() == seg else {
          Logger.info("Arrange: cancelled snap zone=\(seg), pointer left target", module: "Arrange")
          self.hideOverlay()
          return
        }

        self.executor.arrangeWindow(
          axElement: axElement, screen: screen, zone: seg,
          windowID: capturedWindowID, pid: capturedPID
        )
        self.hideOverlay()
      }
    } else {
      hideOverlay()
    }

    resetState()
  }

  // MARK: - State Machine

  private func resetState() {
    let wasDragging = isDragging
    Logger.debug("Arrange: resetState wasDragging=\(wasDragging)", module: "Arrange")
    state = .idle
    isDragging = false
    mouseButtonHeld = false
    draggedAXElement = nil
    draggedWindowID = nil
    draggedWindowPID = nil
    dragStartTime = nil
    initialWindowPosition = nil
    hasWindowMoved = false
    hoveredOption = nil
    ignoredWindowFeedbackDone = false
    overlayWindow.snapLayoutsView?.resetForHide()
    stopPolling()
    if wasDragging {
      Logger.debug("Arrange: calling onArrangementStateChange(false)", module: "Arrange")
      onArrangementStateChange?(false)
    }
  }

  private func evaluateState() {
    guard isDragging, mouseButtonHeld, let windowID = draggedWindowID else { return }

    guard let screen = findScreenForCursor(),
          let cgBounds = getCGWindowBounds(windowID: windowID) else {
      if state != .idle { hideOverlay(); state = .idle }
      return
    }

    let windowCGTop = cgBounds.origin.y
    let displayID = getDisplayID(for: screen)
    guard let did = displayID else { return }
    let displayBounds = CGDisplayBounds(did)
    let menuBarH = screen.frame.maxY - screen.visibleFrame.maxY
    let visibleTopCG = displayBounds.origin.y + menuBarH
    let distToTop = windowCGTop - visibleTopCG

    let showZoneHeight = displayBounds.size.height * showFraction

    let inShowZone = distToTop >= -showZoneHeight && distToTop <= showZoneHeight

    let cursorCG = getCurrentCGMousePosition()

    switch state {
    case .idle:
      if inShowZone {
        state = .approaching
        showOverlay(on: screen)
        updateHoveredOption(cursorCG: cursorCG)
      }

    case .approaching:
      if !inShowZone {
        hideOverlay(); state = .idle; return
      }
      updateHoveredOption(cursorCG: cursorCG)
    }
  }

  /// 窗口顶边是否落入排列触发热区；是则返回所在屏（与 evaluateState 同一几何）。
  private func showZoneScreen(forWindowID windowID: CGWindowID) -> NSScreen? {
    guard let screen = findScreenForCursor(),
          let cgBounds = getCGWindowBounds(windowID: windowID),
          let did = getDisplayID(for: screen) else { return nil }
    let displayBounds = CGDisplayBounds(did)
    let menuBarH = screen.frame.maxY - screen.visibleFrame.maxY
    let visibleTopCG = displayBounds.origin.y + menuBarH
    let distToTop = cgBounds.origin.y - visibleTopCG
    let showZoneHeight = displayBounds.size.height * showFraction
    guard distToTop >= -showZoneHeight && distToTop <= showZoneHeight else { return nil }
    return screen
  }

  private func updateHoveredOption(cursorCG: CGPoint) {
    guard let snapView = overlayWindow.snapLayoutsView else { return }
    let option = hoveredOption(atCGPoint: cursorCG)

    if option != hoveredOption {
      hoveredOption = option
      snapView.hoveredOption = option
    }
  }

  /// 使用覆层视图自身的二维命中区域检测目标，避免鼠标纵向离开后仍保留旧选项。
  private func hoveredOption(atCGPoint cgPoint: CGPoint) -> Int? {
    guard overlayVisible, let snapView = overlayWindow.snapLayoutsView else { return nil }
    let appKitPoint = CGWindowHelpers.cgToFlipped(cgPoint)
    let localPoint = NSPoint(
      x: appKitPoint.x - overlayWindow.frame.minX,
      y: appKitPoint.y - overlayWindow.frame.minY
    )
    return snapView.optionAtPoint(localPoint)
  }

  /// 延迟到期时读取一次当前鼠标位置，确认仍悬停在同一目标线上。
  private func currentHoveredOption() -> Int? {
    return hoveredOption(atCGPoint: getCurrentCGMousePosition())
  }

  private func cancelPendingSnap() {
    pendingSnapID = nil
  }

  // MARK: - Overlay

  private func showOverlay(on screen: NSScreen) {
    let frame = overlayFrame(for: screen)
    // 顺序很重要：先移动（不重绘）→ 同步 layer 渲染倍率 → 再重绘。
    // 若先 display 再改倍率，会先用上一块屏的倍率画一帧（1x 外接屏上表现为发虚）。
    overlayWindow.setFrame(frame, display: false)
    WindowBackingScale.apply(overlayWindow, for: screen)
    overlayWindow.display()
    overlayWindow.snapLayoutsView?.hoveredOption = nil

    if !overlayVisible {
      overlayWindow.alphaValue = 0
      overlayWindow.orderFrontRegardless()
      NSAnimationContext.runAnimationGroup { ctx in
        ctx.duration = 0.12
        ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
        overlayWindow.animator().alphaValue = 1
      }
      overlayWindow.snapLayoutsView?.playAppearAnimation()
      overlayVisible = true
    }
  }

  private func hideOverlay() {
    guard overlayVisible else { return }
    overlayWindow.snapLayoutsView?.resetForHide()
    NSAnimationContext.runAnimationGroup({ ctx in
      ctx.duration = 0.1
      overlayWindow.animator().alphaValue = 0
    }, completionHandler: { [weak self] in
      self?.overlayWindow.orderOut(nil)
      self?.overlayWindow.alphaValue = 1
      self?.overlayVisible = false
    })
  }

  private func overlayFrame(for screen: NSScreen) -> NSRect {
    let sf = screen.frame
    let menuBarH = sf.maxY - screen.visibleFrame.maxY
    let barWidth: CGFloat = 440
    let barHeight: CGFloat = 24
    let x = sf.midX - barWidth / 2
    let y = sf.maxY - menuBarH - barHeight - 15
    return NSRect(x: x, y: y, width: barWidth, height: barHeight)
  }

  // MARK: - Screen Detection

  private func findScreenForCursor() -> NSScreen? {
    let cursor = getCurrentCGMousePosition()
    let appKit = CGWindowHelpers.cgToFlipped(cursor)
    return NSScreen.screens.first { $0.frame.contains(appKit) } ?? NSScreen.main
  }

  // MARK: - Polling

  private func startPolling() {
    guard !isSleeping else { return }
    stopPolling()
    positionPollingTimer = Timer.scheduledTimer(withTimeInterval: 0.03, repeats: true) { [weak self] _ in
      guard !(self?.isSleeping ?? true) else { return }
      self?.evaluateState()
    }
    RunLoop.main.add(positionPollingTimer!, forMode: .common)
  }

  private func stopPolling() {
    positionPollingTimer?.invalidate()
    positionPollingTimer = nil
  }

  // MARK: - Window Identification

  private func identifyWindow(at cgPoint: CGPoint) -> (pid: pid_t, windowID: CGWindowID, axElement: AXUIElement)? {
    guard let list = CGWindowHelpers.getCachedWindowList() else {
      return nil
    }
    for w in list {
      guard let pid = CGWindowHelpers.parsePID(from: w),
            let wid = CGWindowHelpers.parseWindowID(from: w),
            let bounds = CGWindowHelpers.parseBounds(from: w) else { continue }

      if bounds.contains(cgPoint) {
        let axApp = AXUIElementCreateApplication(pid)
        var ref: AnyObject?
        guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &ref) == .success,
              let axWindows = ref as? [AXUIElement], !axWindows.isEmpty else {
          continue
        }

        let tol: CGFloat = 10
        // bounds.origin 和 AX kAXPositionAttribute 都是 CG 坐标系，直接比较。
        // 坐标/尺寸读不到（值不是 AXValue）时视为不匹配——绝不拿 (0,0) 参与比较。
        if let match = axWindows.first(where: { axw in
          var posRef: AnyObject?
          AXUIElementCopyAttributeValue(axw, kAXPositionAttribute as CFString, &posRef)
          var sizeRef: AnyObject?
          AXUIElementCopyAttributeValue(axw, kAXSizeAttribute as CFString, &sizeRef)
          guard let pos = AXValueHelpers.point(from: posRef),
                let size = AXValueHelpers.size(from: sizeRef) else { return false }
          return abs(pos.x - bounds.origin.x) < tol && abs(pos.y - bounds.origin.y) < tol &&
                 abs(size.width - bounds.width) < tol && abs(size.height - bounds.height) < tol
        }) {
          if !isResizable(match) { continue }
          return (pid, wid, match)
        }
        // 兜底只在「该应用恰好只有一个 AX 窗口」时成立：此时不存在错配对象。
        // 多窗口下按顺序取 axWindows[0] 会把无关窗口当成目标，造成
        // "无关窗口被甩出屏幕"级事故（同 EdgeDock 的 P0-7 红线）。
        if axWindows.count == 1, isResizable(axWindows[0]) {
          return (pid, wid, axWindows[0])
        }
        Logger.debug(
          "identifyWindow: \(axWindows.count) AX windows, none matched CG bounds \(bounds) — 放弃本次操作",
          module: "Arrangement"
        )
      }
    }
    return nil
  }

  private func shouldIgnore(pid: pid_t) -> Bool {
    guard let app = NSRunningApplication(processIdentifier: pid),
          let bid = app.bundleIdentifier else { return false }
    return ignoredBundleIDs.contains(bid) || bid == "com.toolbox.app"
  }

  private func isResizable(_ el: AXUIElement) -> Bool {
    var settable: DarwinBoolean = false
    AXUIElementIsAttributeSettable(el, kAXSizeAttribute as CFString, &settable)
    return settable.boolValue
  }

  /// 检查鼠标（AppKit 坐标）是否在窗口标题栏区域（顶部 60pt）
  /// 使用 CGWindowList 获取窗口实际可视位置（AX 在副屏坐标不可靠）
  private func isInTitleBar(mouseAppKit: CGPoint, axElement: AXUIElement, windowID: CGWindowID) -> Bool {
    guard let list = CGWindowHelpers.getCachedWindowList() else {
      return false
    }

    for w in list {
      guard let wid = CGWindowHelpers.parseWindowID(from: w), wid == windowID,
            let cgBounds = CGWindowHelpers.parseBounds(from: w) else { continue }

      let appKitBounds = CGWindowHelpers.cgRectToFlipped(cgBounds)

      let windowTop = appKitBounds.maxY
      let dragZoneHeight: CGFloat = 60
      let dragZoneBottom = windowTop - dragZoneHeight

      let inHorizontal = mouseAppKit.x >= appKitBounds.minX && mouseAppKit.x <= appKitBounds.maxX
      let inVertical = mouseAppKit.y >= dragZoneBottom && mouseAppKit.y <= windowTop + 10

      return inHorizontal && inVertical
    }

    return false
  }

  private func getCGWindowBounds(windowID: CGWindowID) -> CGRect? {
    guard let list = CGWindowHelpers.getCachedWindowList() else { return nil }
    for w in list {
      if let id = CGWindowHelpers.parseWindowID(from: w), id == windowID {
        return CGWindowHelpers.parseBounds(from: w)
      }
    }
    return nil
  }

  private func getCurrentCGMousePosition() -> CGPoint {
    CGEvent(source: nil)?.location ?? .zero
  }

  private func getDisplayID(for screen: NSScreen) -> CGDirectDisplayID? {
    screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
  }
}
