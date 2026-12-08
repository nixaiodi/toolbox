// Copyright 2026 Toolbox. All rights reserved.
//
// EdgeDockOrbView.swift
// EdgeDock 悬浮球与窗口气泡交互控制器（EDGEDOCK-ORB-1）
//
// 设计原则：
// 1. 零常驻功耗（R1）：平时静态悬浮窗无任何定时器或轮询，外部点击/Esc 监听仅在气泡展开时挂载、关闭即拆；
// 2. 层级安全（EDGE-MC-1）：悬浮球与气泡窗口层级均在 EdgeDockWindowLevels 登记（22 > 19），绝不触发 MC 假信号；
// 3. 跨屏/1x 外接屏兼容：所有透明窗口 hasShadow = false，移动或换屏时同步 WindowBackingScale.apply。

import AppKit
import CoreGraphics
import Foundation

// MARK: - Persisted Orb Location

private struct PersistedOrbPosition: Codable {
  let displayID: UInt32
  let screenName: String
  let rx: Double
  let ry: Double
  let snappedEdge: EdgeDockOrbSnapEdge
}

// MARK: - App Icon Cache

private enum EdgeDockOrbIconCache {
  private static let cache: NSCache<NSString, NSImage> = {
    let c = NSCache<NSString, NSImage>()
    c.countLimit = 64
    return c
  }()

  static func icon(for pid: pid_t) -> NSImage? {
    guard let app = NSRunningApplication(processIdentifier: pid),
          let path = app.bundleURL?.path else { return nil }
    let key = path as NSString
    if let cached = cache.object(forKey: key) {
      return cached
    }
    let img = NSWorkspace.shared.icon(forFile: path)
    cache.setObject(img, forKey: key)
    return img
  }
}

// MARK: - EdgeDockOrbController

/// 管理桌面悬浮球窗口、气泡菜单弹窗及用户交互回调（全部在主线程调用）。
final class EdgeDockOrbController {

  var onWillOpenBubble: (() -> Void)?
  var onItemClicked: ((DockedWindowEntry) -> Void)?
  var onItemUndock: ((DockedWindowEntry) -> Void)?
  var onItemHover: ((DockedWindowEntry) -> Void)?
  var onItemUnhover: ((DockedWindowEntry) -> Void)?

  private var entries: [DockedWindowEntry] = []
  private var isVisible = false
  private var isBubbleOpen = false
  private var bubbleOpenedByHover = false
  private var isOrbHovered = false

  private var orbWindow: EdgeDockOrbWindow?
  private var bubbleWindow: EdgeDockOrbBubbleWindow?

  private var currentScreen: NSScreen?
  private var baseOrigin: CGPoint?
  private var snappedEdge: EdgeDockOrbSnapEdge = .none

  /// 气泡展开期间的临时外部点击 / Esc 监听（关闭气泡立即拆除）
  private var globalOutsideMonitor: Any?
  private var localOutsideMonitor: Any?
  private var hoverLeaveWork: DispatchWorkItem?

  // MARK: - Public

  /// 按当前全部已吸附会话刷新悬浮球展示状态；无会话时自动隐藏并关闭气泡。
  func update(entries: [DockedWindowEntry], preferredScreen: NSScreen?, preferredEdge: String) {
    assert(Thread.isMainThread, "EdgeDockOrbController must run on main thread")
    self.entries = entries

    guard !entries.isEmpty else {
      hideAll()
      return
    }

    let screen = resolveScreen(preferred: preferredScreen)
    guard let screen else {
      hideAll()
      return
    }
    currentScreen = screen

    let orb = ensureOrbWindow()
    if baseOrigin == nil {
      loadOrInitOrigin(on: screen, preferredEdge: preferredEdge)
    } else if let origin = baseOrigin {
      let clamped = EdgeDockOrbPolicy.clampedOrbOrigin(
        origin,
        in: screen.visibleFrame,
        snapToEdge: snappedEdge != .none
      )
      baseOrigin = clamped.origin
      if snappedEdge != .none { snappedEdge = clamped.snappedEdge }
    }

    isVisible = true
    orb.updateEntries(entries)
    applyOrbFrame(on: screen, animated: false)
    orb.orderFrontRegardless()

    if isBubbleOpen {
      refreshBubble(on: screen)
    }
  }

  /// 热插拔显示器或屏幕变化后重新校验悬浮球与气泡落点。
  func reconcileScreens(preferredScreen: NSScreen?) {
    guard isVisible, !entries.isEmpty else { return }
    guard let screen = resolveScreen(preferred: preferredScreen) else {
      hideAll()
      return
    }
    currentScreen = screen
    if let saved = loadPersistedPosition() {
      let mapped = EdgeDockOrbPolicy.origin(fromNormalized: saved.rx, ry: saved.ry, in: screen.visibleFrame)
      let clamped = EdgeDockOrbPolicy.clampedOrbOrigin(
        mapped,
        in: screen.visibleFrame,
        snapToEdge: saved.snappedEdge != .none
      )
      baseOrigin = clamped.origin
      snappedEdge = saved.snappedEdge == .none ? .none : clamped.snappedEdge
    } else if let origin = baseOrigin {
      let clamped = EdgeDockOrbPolicy.clampedOrbOrigin(origin, in: screen.visibleFrame, snapToEdge: snappedEdge != .none)
      baseOrigin = clamped.origin
    }
    applyOrbFrame(on: screen, animated: false)
    if isBubbleOpen {
      refreshBubble(on: screen)
    }
  }

  /// 更新单个窗口锁定状态（刷新角标颜色及已展开的气泡行状态）。
  func setLocked(_ locked: Bool, for windowID: CGWindowID) {
    var changed = false
    for idx in entries.indices where entries[idx].windowID == windowID {
      if entries[idx].isLocked != locked {
        entries[idx].isLocked = locked
        changed = true
      }
    }
    guard changed else { return }
    orbWindow?.updateEntries(entries)
    bubbleWindow?.updateEntries(entries)
  }

  /// 脉冲提醒（新吸附入球或调度中心高亮关联窗口）。
  func pulse() {
    guard isVisible else { return }
    orbWindow?.playPulse()
  }

  /// 关闭气泡（供 MC 激活、合盖休眠、外部点击等调用）。
  func closeBubble() {
    hoverLeaveWork?.cancel()
    hoverLeaveWork = nil
    removeOutsideMonitors()
    guard isBubbleOpen else { return }
    isBubbleOpen = false
    bubbleOpenedByHover = false
    bubbleWindow?.hideBubble()
    if let screen = currentScreen, isVisible {
      applyOrbFrame(on: screen, animated: true)
    }
  }

  /// 隐藏悬浮球及气泡。
  func hideAll() {
    closeBubble()
    isVisible = false
    isOrbHovered = false
    orbWindow?.orderOut(nil)
  }

  /// 彻底销毁（应用退出 / uninstall 时调用）。
  func teardown() {
    hideAll()
    orbWindow = nil
    bubbleWindow = nil
  }

  /// 处理 fn 键按下：若鼠标正停在悬浮球上且气泡未展开，自动展开预览气泡。
  func handleFnPressed() {
    if isVisible, isOrbHovered, !isBubbleOpen {
      openBubble(byHover: true)
    }
  }

  /// 处理 fn 键松开：若气泡是通过 fn+悬停自动展开的，则自动收起。
  func handleFnReleased() {
    if isBubbleOpen, bubbleOpenedByHover, !isOrbHovered {
      closeBubble()
    } else if isBubbleOpen, bubbleOpenedByHover, bubbleWindow?.isMouseInside != true {
      closeBubble()
    }
  }

  // MARK: - Private Window Creation & Layout

  private func ensureOrbWindow() -> EdgeDockOrbWindow {
    if let existing = orbWindow { return existing }
    let w = EdgeDockOrbWindow()
    w.onTapped = { [weak self] in self?.handleOrbTapped() }
    w.onDragBegan = { [weak self] in
      self?.hoverLeaveWork?.cancel()
      self?.closeBubble()
    }
    w.onDraggedTo = { [weak self] newOrigin in self?.handleOrbDragged(to: newOrigin) }
    w.onDragEnded = { [weak self] finalOrigin in self?.handleOrbDragEnded(at: finalOrigin) }
    w.onHoverChanged = { [weak self] hovered in self?.handleOrbHoverChanged(hovered) }
    orbWindow = w
    return w
  }

  private func ensureBubbleWindow() -> EdgeDockOrbBubbleWindow {
    if let existing = bubbleWindow { return existing }
    let w = EdgeDockOrbBubbleWindow()
    w.onItemClicked = { [weak self] entry in
      guard let self else { return }
      // 未锁定项点击后直接呼出并收起气泡，方便用户立即操作该窗口；
      // 已锁定项点击可能是单击吸回或 0.3s 双击解除，稍后自动刷新的气泡会呈现结果，
      // 如果要快速再点一次吸回/双击解除，气泡在未锁定前保持开启或点击后关闭？
      // 若为已锁定项：先不立刻强制关气泡，让用户可连续双击彻底解除，若仅单击吸回 0.32s 后更新；
      // 若为未锁定项：呼出后立即关气泡不挡操作。
      let wasLocked = entry.isLocked
      self.onItemClicked?(entry)
      if !wasLocked {
        self.closeBubble()
      }
    }
    w.onItemUndock = { [weak self] entry in
      guard let self else { return }
      self.onItemUndock?(entry)
    }
    w.onItemHover = { [weak self] entry in
      self?.onItemHover?(entry)
    }
    w.onItemUnhover = { [weak self] entry in
      self?.onItemUnhover?(entry)
    }
    w.onHoverChanged = { [weak self] inside in
      guard let self else { return }
      if inside {
        self.hoverLeaveWork?.cancel()
        self.hoverLeaveWork = nil
      } else if self.bubbleOpenedByHover, !self.isOrbHovered {
        self.scheduleHoverAutoClose()
      }
    }
    bubbleWindow = w
    return w
  }

  private func applyOrbFrame(on screen: NSScreen, animated: Bool) {
    guard let orb = orbWindow, let base = baseOrigin else { return }
    let active = isOrbHovered || isBubbleOpen
    let targetOrigin = EdgeDockOrbPolicy.presentationOrigin(
      baseOrigin: base,
      snappedEdge: snappedEdge,
      screenFrame: screen.frame,
      visibleFrame: screen.visibleFrame,
      isActive: active
    )
    let targetRect = NSRect(
      x: targetOrigin.x,
      y: targetOrigin.y,
      width: EdgeDockOrbPolicy.orbWindowSize,
      height: EdgeDockOrbPolicy.orbWindowSize
    )
    WindowBackingScale.apply(orb, for: screen)
    orb.setVisualActive(active, snappedEdge: snappedEdge)
    if animated {
      NSAnimationContext.runAnimationGroup { ctx in
        ctx.duration = 0.18
        ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
        orb.animator().setFrame(targetRect, display: true)
      }
    } else {
      orb.setFrame(targetRect, display: true)
    }
  }

  private func handleOrbTapped() {
    if isBubbleOpen {
      closeBubble()
      return
    }
    openBubble(byHover: false)
  }

  private func handleOrbHoverChanged(_ hovered: Bool) {
    isOrbHovered = hovered
    hoverLeaveWork?.cancel()
    hoverLeaveWork = nil

    if let screen = currentScreen {
      applyOrbFrame(on: screen, animated: true)
    }

    if hovered {
      if !isBubbleOpen, NSEvent.modifierFlags.contains(.function) {
        openBubble(byHover: true)
      }
    } else if isBubbleOpen, bubbleOpenedByHover {
      scheduleHoverAutoClose()
    }
  }

  private func scheduleHoverAutoClose() {
    hoverLeaveWork?.cancel()
    let work = DispatchWorkItem { [weak self] in
      guard let self else { return }
      if !self.isOrbHovered, self.bubbleWindow?.isMouseInside != true, self.bubbleOpenedByHover {
        self.closeBubble()
      }
    }
    hoverLeaveWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.22, execute: work)
  }

  private func handleOrbDragged(to rawOrigin: CGPoint) {
    guard let orb = orbWindow else { return }
    let center = NSPoint(
      x: rawOrigin.x + EdgeDockOrbPolicy.orbWindowSize / 2,
      y: rawOrigin.y + EdgeDockOrbPolicy.orbWindowSize / 2
    )
    let screen = NSScreen.screens.first(where: { $0.frame.contains(center) }) ?? currentScreen ?? NSScreen.main ?? NSScreen.screens.first
    guard let screen else { return }
    currentScreen = screen
    let clamped = EdgeDockOrbPolicy.clampedOrbOrigin(rawOrigin, in: screen.visibleFrame, snapToEdge: false)
    baseOrigin = clamped.origin
    snappedEdge = .none
    WindowBackingScale.apply(orb, for: screen)
    orb.setVisualActive(true, snappedEdge: .none)
    orb.setFrameOrigin(clamped.origin)
  }

  private func handleOrbDragEnded(at rawOrigin: CGPoint) {
    let center = NSPoint(
      x: rawOrigin.x + EdgeDockOrbPolicy.orbWindowSize / 2,
      y: rawOrigin.y + EdgeDockOrbPolicy.orbWindowSize / 2
    )
    let screen = NSScreen.screens.first(where: { $0.frame.contains(center) }) ?? currentScreen ?? NSScreen.main ?? NSScreen.screens.first
    guard let screen else { return }
    currentScreen = screen
    let clamped = EdgeDockOrbPolicy.clampedOrbOrigin(rawOrigin, in: screen.visibleFrame, snapToEdge: true)
    baseOrigin = clamped.origin
    snappedEdge = clamped.snappedEdge
    savePersistedPosition(origin: clamped.origin, snappedEdge: clamped.snappedEdge, on: screen)
    applyOrbFrame(on: screen, animated: true)
  }

  private func openBubble(byHover: Bool) {
    guard !entries.isEmpty else {
      hideAll()
      return
    }
    guard let screen = currentScreen ?? resolveScreen(preferred: nil) else { return }
    currentScreen = screen
    isBubbleOpen = true
    bubbleOpenedByHover = byHover
    applyOrbFrame(on: screen, animated: false)
    refreshBubble(on: screen)
    installOutsideMonitors()
    // 死会话校验延后至弹窗显示后的下一帧，避免系统 IPC 阻塞点击弹出瞬间的响应
    DispatchQueue.main.async { [weak self] in
      self?.onWillOpenBubble?()
    }
  }

  private func refreshBubble(on screen: NSScreen) {
    guard let base = baseOrigin else { return }
    let activeOrbOrigin = EdgeDockOrbPolicy.presentationOrigin(
      baseOrigin: base,
      snappedEdge: snappedEdge,
      screenFrame: screen.frame,
      visibleFrame: screen.visibleFrame,
      isActive: true
    )
    let orbRect = CGRect(
      origin: activeOrbOrigin,
      size: CGSize(width: EdgeDockOrbPolicy.orbWindowSize, height: EdgeDockOrbPolicy.orbWindowSize)
    )
    let frame = EdgeDockOrbPolicy.bubbleFrame(
      orbFrame: orbRect,
      snappedEdge: snappedEdge,
      itemCount: entries.count,
      visibleFrame: screen.visibleFrame
    )
    let bubble = ensureBubbleWindow()
    WindowBackingScale.apply(bubble, for: screen)
    bubble.showBubble(entries: entries, frame: frame)
  }

  // MARK: - Outside Click / Esc Monitor (only active while bubble is open)

  private func installOutsideMonitors() {
    removeOutsideMonitors()
    globalOutsideMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
      DispatchQueue.main.async { self?.closeBubble() }
    }
    localOutsideMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
      guard let self else { return event }
      if event.type == .keyDown {
        if event.keyCode == 53 { // Esc
          self.closeBubble()
          return nil
        }
        return event
      }
      let loc = NSEvent.mouseLocation
      let inOrb = self.orbWindow?.frame.contains(loc) == true
      let inBubble = self.bubbleWindow?.frame.contains(loc) == true
      if !inOrb && !inBubble {
        self.closeBubble()
      }
      return event
    }
  }

  private func removeOutsideMonitors() {
    if let g = globalOutsideMonitor {
      NSEvent.removeMonitor(g)
      globalOutsideMonitor = nil
    }
    if let l = localOutsideMonitor {
      NSEvent.removeMonitor(l)
      localOutsideMonitor = nil
    }
  }

  // MARK: - Screen & Persistence Helpers

  private func resolveScreen(preferred: NSScreen?) -> NSScreen? {
    if let saved = loadPersistedPosition() {
      if let byID = NSScreen.screens.first(where: { displayID(for: $0) == saved.displayID }) {
        return byID
      }
      if let byName = NSScreen.screens.first(where: { $0.localizedName == saved.screenName }) {
        return byName
      }
    }
    return preferred ?? NSScreen.main ?? NSScreen.screens.first
  }

  private func loadOrInitOrigin(on screen: NSScreen, preferredEdge: String) {
    if let saved = loadPersistedPosition() {
      let mapped = EdgeDockOrbPolicy.origin(fromNormalized: saved.rx, ry: saved.ry, in: screen.visibleFrame)
      let clamped = EdgeDockOrbPolicy.clampedOrbOrigin(
        mapped,
        in: screen.visibleFrame,
        snapToEdge: saved.snappedEdge != .none
      )
      baseOrigin = clamped.origin
      snappedEdge = saved.snappedEdge == .none ? .none : clamped.snappedEdge
      return
    }
    let def = EdgeDockOrbPolicy.defaultOrbOrigin(edge: preferredEdge, visibleFrame: screen.visibleFrame)
    baseOrigin = def.origin
    snappedEdge = def.snappedEdge
  }

  private func savePersistedPosition(origin: CGPoint, snappedEdge: EdgeDockOrbSnapEdge, on screen: NSScreen) {
    let norm = EdgeDockOrbPolicy.normalizedPosition(origin: origin, in: screen.visibleFrame)
    let payload = PersistedOrbPosition(
      displayID: displayID(for: screen),
      screenName: screen.localizedName,
      rx: Double(norm.rx),
      ry: Double(norm.ry),
      snappedEdge: snappedEdge
    )
    if let data = try? JSONEncoder().encode(payload) {
      UserDefaults.standard.set(data, forKey: AppSettings.edgeDockOrbPosition)
    }
  }

  private func loadPersistedPosition() -> PersistedOrbPosition? {
    guard let data = UserDefaults.standard.data(forKey: AppSettings.edgeDockOrbPosition) else {
      return nil
    }
    return try? JSONDecoder().decode(PersistedOrbPosition.self, from: data)
  }

  private func displayID(for screen: NSScreen) -> UInt32 {
    (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
  }
}

// MARK: - EdgeDockOrbWindow

private final class EdgeDockOrbWindow: NSWindow {

  var onTapped: (() -> Void)?
  var onDragBegan: (() -> Void)?
  var onDraggedTo: ((CGPoint) -> Void)?
  var onDragEnded: ((CGPoint) -> Void)?
  var onHoverChanged: ((Bool) -> Void)?

  private let orbView = EdgeDockOrbContentView()

  init() {
    let size = EdgeDockOrbPolicy.orbWindowSize
    super.init(
      contentRect: NSRect(x: 0, y: 0, width: size, height: size),
      styleMask: .borderless,
      backing: .buffered,
      defer: false
    )
    isOpaque = false
    backgroundColor = .clear
    hasShadow = false
    level = NSWindow.Level(rawValue: EdgeDockWindowLevels.floatingOrb)
    ignoresMouseEvents = false
    acceptsMouseMovedEvents = true
    isMovableByWindowBackground = false
    collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]

    orbView.onTapped = { [weak self] in self?.onTapped?() }
    orbView.onDragBegan = { [weak self] in self?.onDragBegan?() }
    orbView.onDraggedTo = { [weak self] pt in self?.onDraggedTo?(pt) }
    orbView.onDragEnded = { [weak self] pt in self?.onDragEnded?(pt) }
    orbView.onHoverChanged = { [weak self] hovered in self?.onHoverChanged?(hovered) }
    contentView = orbView
    orderOut(nil)
  }

  func updateEntries(_ entries: [DockedWindowEntry]) {
    orbView.updateEntries(entries)
  }

  func setVisualActive(_ active: Bool, snappedEdge: EdgeDockOrbSnapEdge) {
    orbView.setVisualActive(active, snappedEdge: snappedEdge)
  }

  func playPulse() {
    orbView.playPulse()
  }
}

private final class EdgeDockOrbContentView: NSView {

  var onTapped: (() -> Void)?
  var onDragBegan: (() -> Void)?
  var onDraggedTo: ((CGPoint) -> Void)?
  var onDragEnded: ((CGPoint) -> Void)?
  var onHoverChanged: ((Bool) -> Void)?

  private let ballLayer = CALayer()
  private let ringLayer = CAShapeLayer()
  private let dotsLayer = CALayer()
  private let badgeLayer = CALayer()
  private let badgeTextLayer = CATextLayer()

  private var entries: [DockedWindowEntry] = []
  private var isActive = false
  private var dragStartMouse: NSPoint?
  private var dragStartOrigin: NSPoint?
  private var hasDragged = false

  override init(frame frameRect: NSRect) {
    let size = EdgeDockOrbPolicy.orbWindowSize
    super.init(frame: NSRect(x: 0, y: 0, width: size, height: size))
    wantsLayer = true
    setupLayers()
  }

  required init?(coder: NSCoder) { return nil }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    for area in trackingAreas { removeTrackingArea(area) }
    addTrackingArea(NSTrackingArea(
      rect: bounds,
      options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
      owner: self,
      userInfo: nil
    ))
  }

  override func mouseEntered(with event: NSEvent) {
    onHoverChanged?(true)
  }

  override func mouseExited(with event: NSEvent) {
    onHoverChanged?(false)
  }

  override func mouseDown(with event: NSEvent) {
    dragStartMouse = NSEvent.mouseLocation
    dragStartOrigin = window?.frame.origin
    hasDragged = false
    CATransaction.begin()
    CATransaction.setAnimationDuration(0.06)
    ballLayer.transform = CATransform3DMakeScale(0.94, 0.94, 1)
    CATransaction.commit()
  }

  override func mouseDragged(with event: NSEvent) {
    guard let startMouse = dragStartMouse, let startOrigin = dragStartOrigin else { return }
    let now = NSEvent.mouseLocation
    let dx = now.x - startMouse.x
    let dy = now.y - startMouse.y
    let dist = hypot(dx, dy)
    if !hasDragged {
      guard EdgeDockOrbPolicy.isDragGesture(distance: dist) else { return }
      hasDragged = true
      setVisualActive(true, snappedEdge: .none)
      onDragBegan?()
    }
    onDraggedTo?(CGPoint(x: startOrigin.x + dx, y: startOrigin.y + dy))
  }

  override func mouseUp(with event: NSEvent) {
    defer {
      dragStartMouse = nil
      dragStartOrigin = nil
      hasDragged = false
    }
    if hasDragged, let origin = window?.frame.origin {
      onDragEnded?(origin)
    } else {
      onTapped?()
    }
  }

  private func setupLayers() {
    let total = EdgeDockOrbPolicy.orbWindowSize
    let body = EdgeDockOrbPolicy.orbBodySize
    let inset = (total - body) / 2

    ballLayer.frame = CGRect(x: inset, y: inset, width: body, height: body)
    ballLayer.cornerRadius = body / 2
    ballLayer.backgroundColor = NSColor(calibratedRed: 22/255, green: 24/255, blue: 32/255, alpha: 0.92).cgColor
    ballLayer.borderWidth = 1.0
    ballLayer.borderColor = NSColor.white.withAlphaComponent(0.24).cgColor
    layer?.addSublayer(ballLayer)

    let ringRect = CGRect(x: 2.5, y: 2.5, width: body - 5, height: body - 5)
    ringLayer.frame = ballLayer.bounds
    ringLayer.path = CGPath(ellipseIn: ringRect, transform: nil)
    ringLayer.fillColor = nil
    ringLayer.strokeColor = NSColor(calibratedRed: 111/255, green: 211/255, blue: 1, alpha: 0.55).cgColor
    ringLayer.lineWidth = 1.6
    ballLayer.addSublayer(ringLayer)

    dotsLayer.frame = ballLayer.bounds
    ballLayer.addSublayer(dotsLayer)

    let badgeSize: CGFloat = 16
    badgeLayer.frame = CGRect(x: total - badgeSize - 3, y: total - badgeSize - 3, width: badgeSize, height: badgeSize)
    badgeLayer.cornerRadius = badgeSize / 2
    badgeLayer.backgroundColor = NSColor(calibratedRed: 10/255, green: 132/255, blue: 1, alpha: 0.95).cgColor
    badgeLayer.borderWidth = 1
    badgeLayer.borderColor = NSColor(calibratedRed: 12/255, green: 16/255, blue: 24/255, alpha: 0.9).cgColor
    layer?.addSublayer(badgeLayer)

    badgeTextLayer.frame = CGRect(x: 0, y: 2, width: badgeSize, height: badgeSize - 3)
    badgeTextLayer.alignmentMode = .center
    badgeTextLayer.fontSize = 10
    badgeTextLayer.font = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .bold)
    badgeTextLayer.foregroundColor = NSColor.white.cgColor
    badgeTextLayer.contentsScale = NSScreen.main?.backingScaleFactor ?? 2.0
    badgeLayer.addSublayer(badgeTextLayer)
  }

  func updateEntries(_ newEntries: [DockedWindowEntry]) {
    entries = newEntries
    badgeTextLayer.string = "\(newEntries.count)"
    badgeTextLayer.contentsScale = window?.backingScaleFactor ?? (NSScreen.main?.backingScaleFactor ?? 2.0)

    let hasLocked = newEntries.contains(where: \.isLocked)
    if let first = newEntries.first {
      let c = EdgeDockColors.nsColor(at: first.colorIndex)
      ringLayer.strokeColor = (hasLocked ? NSColor.white.withAlphaComponent(0.75) : c.withAlphaComponent(0.8)).cgColor
    }

    dotsLayer.sublayers?.forEach { $0.removeFromSuperlayer() }
    let shown = Array(newEntries.prefix(4))
    let dotSize: CGFloat = shown.count == 1 ? 10 : 6.5
    let center = CGPoint(x: dotsLayer.bounds.midX, y: dotsLayer.bounds.midY)
    for (idx, entry) in shown.enumerated() {
      let dot = CALayer()
      let color = entry.isLocked ? NSColor.white.withAlphaComponent(0.45) : EdgeDockColors.nsColor(at: entry.colorIndex)
      dot.backgroundColor = color.cgColor
      dot.cornerRadius = dotSize / 2
      if shown.count == 1 {
        dot.frame = CGRect(x: center.x - dotSize / 2, y: center.y - dotSize / 2, width: dotSize, height: dotSize)
      } else {
        let angle = CGFloat(idx) * (.pi * 2 / CGFloat(shown.count)) - .pi / 2
        let radius: CGFloat = 6.5
        let cx = center.x + cos(angle) * radius - dotSize / 2
        let cy = center.y + sin(angle) * radius - dotSize / 2
        dot.frame = CGRect(x: cx, y: cy, width: dotSize, height: dotSize)
      }
      dotsLayer.addSublayer(dot)
    }
  }

  func setVisualActive(_ active: Bool, snappedEdge: EdgeDockOrbSnapEdge) {
    isActive = active
    CATransaction.begin()
    CATransaction.setAnimationDuration(0.16)
    ballLayer.borderColor = NSColor.white.withAlphaComponent(active ? 0.45 : 0.24).cgColor
    ballLayer.transform = active ? CATransform3DMakeScale(1.06, 1.06, 1) : CATransform3DIdentity
    badgeLayer.opacity = (!active && snappedEdge != .none) ? 0.88 : 1.0
    CATransaction.commit()
  }

  func playPulse() {
    let anim = CABasicAnimation(keyPath: "transform.scale")
    anim.fromValue = 1.0
    anim.toValue = 1.18
    anim.duration = 0.16
    anim.autoreverses = true
    anim.timingFunction = CAMediaTimingFunction(name: .easeOut)
    ballLayer.add(anim, forKey: "orbPulse")
  }
}

// MARK: - EdgeDockOrbBubbleWindow

private final class EdgeDockOrbBubbleWindow: NSWindow {

  var onItemClicked: ((DockedWindowEntry) -> Void)?
  var onItemUndock: ((DockedWindowEntry) -> Void)?
  var onItemHover: ((DockedWindowEntry) -> Void)?
  var onItemUnhover: ((DockedWindowEntry) -> Void)?
  var onHoverChanged: ((Bool) -> Void)?

  var isMouseInside: Bool { bubbleContent.isMouseInside }

  private let bubbleContent = EdgeDockOrbBubbleContentView()

  init() {
    super.init(
      contentRect: NSRect(x: 0, y: 0, width: EdgeDockOrbPolicy.bubbleWidth, height: 120),
      styleMask: .borderless,
      backing: .buffered,
      defer: false
    )
    isOpaque = false
    backgroundColor = .clear
    hasShadow = false
    level = NSWindow.Level(rawValue: EdgeDockWindowLevels.orbBubble)
    ignoresMouseEvents = false
    acceptsMouseMovedEvents = true
    collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]

    bubbleContent.onItemClicked = { [weak self] e in self?.onItemClicked?(e) }
    bubbleContent.onItemUndock = { [weak self] e in self?.onItemUndock?(e) }
    bubbleContent.onItemHover = { [weak self] e in self?.onItemHover?(e) }
    bubbleContent.onItemUnhover = { [weak self] e in self?.onItemUnhover?(e) }
    bubbleContent.onHoverChanged = { [weak self] inside in self?.onHoverChanged?(inside) }
    contentView = bubbleContent
    orderOut(nil)
  }

  func showBubble(entries: [DockedWindowEntry], frame: CGRect) {
    setFrame(frame, display: false)
    bubbleContent.frame = NSRect(origin: .zero, size: frame.size)
    bubbleContent.updateEntries(entries)
    alphaValue = 1
    orderFrontRegardless()
  }

  func updateEntries(_ entries: [DockedWindowEntry]) {
    bubbleContent.updateEntries(entries)
  }

  func hideBubble() {
    bubbleContent.clearHover()
    orderOut(nil)
  }
}

private final class EdgeDockOrbBubbleContentView: NSView {

  var onItemClicked: ((DockedWindowEntry) -> Void)?
  var onItemUndock: ((DockedWindowEntry) -> Void)?
  var onItemHover: ((DockedWindowEntry) -> Void)?
  var onItemUnhover: ((DockedWindowEntry) -> Void)?
  var onHoverChanged: ((Bool) -> Void)?

  private(set) var isMouseInside = false

  private let headerLabel = NSTextField(labelWithString: "已收纳窗口")
  private let countLabel = NSTextField(labelWithString: "")
  private let scrollView = NSScrollView()
  private let listContainer = NSView()
  private var rowViews: [EdgeDockOrbRowView] = []
  private var hoveredEntry: DockedWindowEntry?

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
    layer?.cornerRadius = 14
    layer?.backgroundColor = NSColor(calibratedRed: 22/255, green: 22/255, blue: 29/255, alpha: 0.94).cgColor
    layer?.borderWidth = 0.75
    layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor

    headerLabel.font = .systemFont(ofSize: 11, weight: .semibold)
    headerLabel.textColor = NSColor.white.withAlphaComponent(0.75)
    addSubview(headerLabel)

    countLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)
    countLabel.textColor = NSColor(calibratedRed: 111/255, green: 211/255, blue: 1, alpha: 0.9)
    countLabel.alignment = .right
    addSubview(countLabel)

    scrollView.drawsBackground = false
    scrollView.hasVerticalScroller = true
    scrollView.autohidesScrollers = true
    scrollView.borderType = .noBorder
    scrollView.documentView = listContainer
    addSubview(scrollView)
  }

  required init?(coder: NSCoder) { return nil }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    for area in trackingAreas { removeTrackingArea(area) }
    addTrackingArea(NSTrackingArea(
      rect: bounds,
      options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
      owner: self,
      userInfo: nil
    ))
  }

  override func mouseEntered(with event: NSEvent) {
    isMouseInside = true
    onHoverChanged?(true)
  }

  override func mouseExited(with event: NSEvent) {
    isMouseInside = false
    clearHover()
    onHoverChanged?(false)
  }

  func clearHover() {
    if let prev = hoveredEntry {
      hoveredEntry = nil
      onItemUnhover?(prev)
    }
    rowViews.forEach { $0.setHovered(false) }
  }

  func updateEntries(_ entries: [DockedWindowEntry]) {
    let w = bounds.width
    let h = bounds.height
    let headerH = EdgeDockOrbPolicy.bubbleHeaderHeight
    headerLabel.frame = NSRect(x: 12, y: h - headerH + 6, width: w - 80, height: 16)
    countLabel.stringValue = "\(entries.count) 个"
    countLabel.frame = NSRect(x: w - 72, y: h - headerH + 6, width: 60, height: 16)

    let pad = EdgeDockOrbPolicy.bubbleVerticalPadding
    let scrollH = max(0, h - headerH - pad / 2)
    scrollView.frame = NSRect(x: 0, y: pad / 2, width: w, height: scrollH)

    rowViews.forEach { $0.removeFromSuperview() }
    rowViews.removeAll()

    let rowH = EdgeDockOrbPolicy.bubbleRowHeight
    let totalListH = CGFloat(entries.count) * rowH
    listContainer.frame = NSRect(x: 0, y: 0, width: w, height: max(scrollH, totalListH))

    for (idx, entry) in entries.enumerated() {
      let y = listContainer.frame.height - CGFloat(idx + 1) * rowH
      let row = EdgeDockOrbRowView(
        entry: entry,
        frame: NSRect(x: 6, y: y + 2, width: w - 12, height: rowH - 4)
      )
      row.onClicked = { [weak self] e in self?.onItemClicked?(e) }
      row.onUndock = { [weak self] e in self?.onItemUndock?(e) }
      row.onHover = { [weak self] e, hovered in
        guard let self else { return }
        if hovered {
          if let prev = self.hoveredEntry, prev.id != e.id {
            self.onItemUnhover?(prev)
          }
          self.hoveredEntry = e
          self.onItemHover?(e)
        } else if self.hoveredEntry?.id == e.id {
          self.hoveredEntry = nil
          self.onItemUnhover?(e)
        }
      }
      listContainer.addSubview(row)
      rowViews.append(row)
    }

    if totalListH > scrollH {
      let topPoint = NSPoint(x: 0, y: totalListH - scrollH)
      scrollView.contentView.scroll(to: topPoint)
    }
  }
}

private final class EdgeDockOrbRowView: NSView {

  let entry: DockedWindowEntry
  var onClicked: ((DockedWindowEntry) -> Void)?
  var onUndock: ((DockedWindowEntry) -> Void)?
  var onHover: ((DockedWindowEntry, Bool) -> Void)?

  private let dotLayer = CALayer()
  private let undockButton = NSButton()
  private var isHovered = false

  init(entry: DockedWindowEntry, frame: NSRect) {
    self.entry = entry
    super.init(frame: frame)
    wantsLayer = true
    layer?.cornerRadius = 9
    setupSubviews()
  }

  required init?(coder: NSCoder) { return nil }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    for area in trackingAreas { removeTrackingArea(area) }
    addTrackingArea(NSTrackingArea(
      rect: bounds,
      options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
      owner: self,
      userInfo: nil
    ))
  }

  override func mouseEntered(with event: NSEvent) {
    setHovered(true)
    onHover?(entry, true)
  }

  override func mouseExited(with event: NSEvent) {
    setHovered(false)
    onHover?(entry, false)
  }

  override func mouseDown(with event: NSEvent) {
    let pt = convert(event.locationInWindow, from: nil)
    if !undockButton.isHidden, undockButton.frame.contains(pt) {
      return
    }
    onClicked?(entry)
  }

  func setHovered(_ hovered: Bool) {
    guard hovered != isHovered else { return }
    isHovered = hovered
    layer?.backgroundColor = hovered
      ? NSColor.white.withAlphaComponent(0.11).cgColor
      : NSColor.clear.cgColor
    undockButton.isHidden = !hovered
  }

  private func setupSubviews() {
    let h = bounds.height
    let w = bounds.width

    dotLayer.frame = CGRect(x: 8, y: (h - 7) / 2, width: 7, height: 7)
    dotLayer.cornerRadius = 3.5
    dotLayer.backgroundColor = entry.isLocked
      ? NSColor.white.withAlphaComponent(0.35).cgColor
      : EdgeDockColors.nsColor(at: entry.colorIndex).cgColor
    layer?.addSublayer(dotLayer)

    let iconView = NSImageView(frame: NSRect(x: 20, y: (h - 22) / 2, width: 22, height: 22))
    iconView.imageScaling = .scaleProportionallyUpOrDown
    iconView.image = EdgeDockOrbIconCache.icon(for: entry.pid)
    addSubview(iconView)

    let titleText = entry.windowTitle.isEmpty ? entry.appName : entry.appName
    let appLabel = NSTextField(labelWithString: titleText)
    appLabel.font = .systemFont(ofSize: 12, weight: .medium)
    appLabel.textColor = .white
    appLabel.lineBreakMode = .byTruncatingTail
    appLabel.frame = NSRect(x: 48, y: entry.windowTitle.isEmpty ? (h - 16) / 2 : (h / 2 - 1), width: w - 106, height: 16)
    addSubview(appLabel)

    if !entry.windowTitle.isEmpty {
      let subLabel = NSTextField(labelWithString: entry.windowTitle)
      subLabel.font = .systemFont(ofSize: 10, weight: .regular)
      subLabel.textColor = NSColor.white.withAlphaComponent(0.55)
      subLabel.lineBreakMode = .byTruncatingTail
      subLabel.frame = NSRect(x: 48, y: 4, width: w - 106, height: 14)
      addSubview(subLabel)
    }

    if entry.isLocked {
      let badge = NSTextField(labelWithString: "已呼出")
      badge.font = .systemFont(ofSize: 9.5, weight: .medium)
      badge.textColor = NSColor(calibratedRed: 111/255, green: 211/255, blue: 1, alpha: 0.95)
      badge.alignment = .right
      badge.frame = NSRect(x: w - 64, y: (h - 14) / 2, width: 38, height: 14)
      addSubview(badge)
    }

    undockButton.title = "×"
    undockButton.bezelStyle = .inline
    undockButton.isBordered = false
    undockButton.font = .systemFont(ofSize: 13, weight: .semibold)
    undockButton.contentTintColor = NSColor.white.withAlphaComponent(0.75)
    undockButton.target = self
    undockButton.action = #selector(handleUndockClick)
    undockButton.frame = NSRect(x: w - 24, y: (h - 20) / 2, width: 18, height: 20)
    undockButton.toolTip = "解除吸附"
    undockButton.isHidden = true
    addSubview(undockButton)
  }

  @objc private func handleUndockClick() {
    onUndock?(entry)
  }
}
