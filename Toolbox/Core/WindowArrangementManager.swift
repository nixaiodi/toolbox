import AppKit
import CoreGraphics

class WindowArrangementManager {

  private enum State {
    case idle
    case approaching
  }

  private let showFraction: CGFloat = 1.0 / 50.0

  private let overlayWindow = ArrangementOverlayWindow()
  private let executor = WindowArrangementExecutor()
  private let settingsService: SettingsService

  private var eventTap: CFMachPort?
  private var runLoopSource: CFRunLoopSource?
  private var state: State = .idle
  private var isDragging = false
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

  /// 排列功能状态变化回调（true = 正在追踪拖拽，false = 空闲）
  var onArrangementStateChange: ((Bool) -> Void)?

  /// 定期清理旧的 saved states（每 60 秒）
  private var cleanupTimer: Timer?
  /// 是否处于睡眠状态
  private var isSleeping = false

  init(settingsService: SettingsService) {
    self.settingsService = settingsService
    // 每 60 秒清理一次旧的 saved states，防止内存泄漏
    cleanupTimer = Timer.scheduledTimer(withTimeInterval: 60.0, repeats: true) { [weak self] _ in
      guard !(self?.isSleeping ?? true) else { return }
      self?.executor.clearAllSavedStates()
    }
    // 监听睡眠/唤醒
    let center = NSWorkspace.shared.notificationCenter
    center.addObserver(self, selector: #selector(systemWillSleep), name: NSWorkspace.willSleepNotification, object: nil)
    center.addObserver(self, selector: #selector(systemDidWake), name: NSWorkspace.didWakeNotification, object: nil)
  }
  
  @objc private func systemWillSleep() {
    isSleeping = true
    stopPolling()
  }
  
  @objc private func systemDidWake() {
    isSleeping = false
  }

  func install() -> Bool {
    let mask: CGEventMask =
      (1 << CGEventType.leftMouseDown.rawValue) |
      (1 << CGEventType.leftMouseDragged.rawValue) |
      (1 << CGEventType.leftMouseUp.rawValue)

    let tap = CGEvent.tapCreate(
      tap: .cgSessionEventTap,
      place: .headInsertEventTap,
      options: .listenOnly,
      eventsOfInterest: mask,
      callback: { (proxy, type, event, refcon) -> Unmanaged<CGEvent>? in
        guard let refcon = refcon else { return Unmanaged.passUnretained(event) }
        let mgr = Unmanaged<WindowArrangementManager>.fromOpaque(refcon).takeUnretainedValue()
        mgr.handleEvent(type: type, event: event)
        return Unmanaged.passUnretained(event)
      },
      userInfo: Unmanaged.passUnretained(self).toOpaque()
    )

    guard let tap = tap else {
      Logger.error("WindowArrangementManager: failed to create CGEvent Tap", module: "Arrange")
      return false
    }

    self.eventTap = tap
    let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
    self.runLoopSource = source
    CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
    CGEvent.tapEnable(tap: tap, enable: true)
    Logger.info("WindowArrangementManager: installed", module: "Arrange")
    return true
  }

  func uninstall() {
    stopPolling()
    cleanupTimer?.invalidate()
    cleanupTimer = nil
    executor.clearAllSavedStates()
    if let tap = eventTap { CGEvent.tapEnable(tap: tap, enable: false) }
    if let source = runLoopSource { CFRunLoopRemoveSource(CFRunLoopGetCurrent(), source, .commonModes) }
    eventTap = nil
    runLoopSource = nil
    hideOverlay()
    Logger.info("WindowArrangementManager: uninstalled", module: "Arrange")
  }

  func setMCActive(_ active: Bool) {
    if active { hideOverlay(); resetState() }
  }

  // MARK: - Event Handling

  private func handleEvent(type: CGEventType, event: CGEvent) {
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
      if let tap = eventTap { CGEvent.tapEnable(tap: tap, enable: true) }
      return
    }

    guard !settingsService.isPaused else { return }
    guard settingsService.enableWindowArrangement else { return }

    let loc = event.location
    switch type {
    case .leftMouseDown:
      handleMouseDown(loc)
    case .leftMouseDragged: handleMouseDragged(loc)
    case .leftMouseUp: handleMouseUp(loc)
    default: break
    }
  }

  private func handleMouseDown(_ loc: CGPoint) {
    resetState()

    guard let info = identifyWindow(at: loc) else { return }
    guard !shouldIgnore(pid: info.pid) else { return }
    guard isResizable(info.axElement) else { return }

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
    guard isDragging, draggedAXElement != nil else { return }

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
      Logger.info("Arrange: executing snap zone=\(seg) on \(screen.localizedName) after \(hoverDelay)s", module: "Arrange")
      // 保持覆层可见直到延伸动画完成，然后再执行排列并隐藏
      DispatchQueue.main.asyncAfter(deadline: .now() + hoverDelay) { [weak self] in
        self?.executor.arrangeWindow(axElement: axElement, screen: screen, zone: seg, windowID: capturedWindowID, pid: capturedPID)
        self?.hideOverlay()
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
        updateHoveredOption(cursorCG: cursorCG, screen: screen)
      }

    case .approaching:
      if !inShowZone {
        hideOverlay(); state = .idle; return
      }
      updateHoveredOption(cursorCG: cursorCG, screen: screen)
    }
  }

  private func updateHoveredOption(cursorCG: CGPoint, screen: NSScreen) {
    // 将 CG 光标转为 AppKit 全局坐标，再转为视图本地坐标
    // 这样命中检测与 draw() 使用完全相同的坐标系
    let cursorAppKit = CGWindowHelpers.cgToFlipped(cursorCG)
    let viewOrigin = overlayWindow.frame.origin
    let localX = cursorAppKit.x - viewOrigin.x

    guard let snapView = overlayWindow.snapLayoutsView else { return }
    let viewWidth = snapView.bounds.width

    let segmentWidth: CGFloat = 80
    let segmentGap: CGFloat = 28
    let totalContentWidth = 3 * segmentWidth + 2 * segmentGap
    let startX = (viewWidth - totalContentWidth) / 2

    let relativeX = localX - startX
    let inBar = relativeX >= -10 && relativeX <= totalContentWidth + 10

    guard inBar else {
      if hoveredOption != nil {
        hoveredOption = nil
        snapView.hoveredOption = nil
      }
      return
    }

    let third = totalContentWidth / 3
    let option: Int
    if relativeX < third { option = 0 }
    else if relativeX < third * 2 { option = 1 }
    else { option = 2 }

    if option != hoveredOption {
      hoveredOption = option
      snapView.hoveredOption = option
    }
  }

  // MARK: - Overlay

  private func showOverlay(on screen: NSScreen) {
    let frame = overlayFrame(for: screen)
    overlayWindow.setFrame(frame, display: true)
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
    guard let list = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] else {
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

        let appKitPos = CGWindowHelpers.cgToFlipped(bounds.origin)
        let tol: CGFloat = 10
        if let match = axWindows.first(where: { axw in
          var pos = CGPoint.zero; var posRef: AnyObject?
          AXUIElementCopyAttributeValue(axw, kAXPositionAttribute as CFString, &posRef)
          if let v = posRef { AXValueGetValue(v as! AXValue, .cgPoint, &pos) }
          var size = CGSize.zero; var sizeRef: AnyObject?
          AXUIElementCopyAttributeValue(axw, kAXSizeAttribute as CFString, &sizeRef)
          if let v = sizeRef { AXValueGetValue(v as! AXValue, .cgSize, &size) }
          return abs(pos.x - appKitPos.x) < tol && abs(pos.y - appKitPos.y) < tol &&
                 abs(size.width - bounds.width) < tol && abs(size.height - bounds.height) < tol
        }) {
          if !isResizable(match) { continue }
          return (pid, wid, match)
        }
        if !isResizable(axWindows[0]) { continue }
        return (pid, wid, axWindows[0])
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
    guard let list = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] else {
      return true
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

    return true
  }

  private func getCGWindowBounds(windowID: CGWindowID) -> CGRect? {
    guard let list = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] else { return nil }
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
