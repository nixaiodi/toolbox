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
import UniformTypeIdentifiers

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

  private static let fallbackIcon: NSImage = NSWorkspace.shared.icon(for: .applicationBundle)

  static func icon(for pid: pid_t) -> NSImage {
    guard let app = NSRunningApplication(processIdentifier: pid),
          let path = app.bundleURL?.path else {
      return fallbackIcon
    }
    let key = path as NSString
    if let cached = cache.object(forKey: key) {
      return cached
    }
    let img = NSWorkspace.shared.icon(forFile: path)
    cache.setObject(img, forKey: key)
    return img
  }
}

// MARK: - Dock Anchor

struct EdgeDockOrbAnchor {
  let screen: NSScreen
  let edge: String
  let y: CGFloat
}

// MARK: - EdgeDockOrbController

/// 管理桌面悬浮球窗口、气泡菜单弹窗及用户交互回调（全部在主线程调用）。
final class EdgeDockOrbController {

  var onWillOpenBubble: (() -> Void)?
  var onItemClicked: ((DockedWindowEntry) -> Void)?
  var onItemUndock: ((DockedWindowEntry) -> Void)?
  var onItemHover: ((DockedWindowEntry) -> Void)?
  var onItemUnhover: ((DockedWindowEntry) -> Void)?
  var onUndockAll: (() -> Void)?
  var onSwitchToLineMode: (() -> Void)?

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
  private var hasUserPositionedOrb = false

  /// 气泡展开期间的临时外部点击 / Esc 监听（关闭气泡立即拆除）
  private var globalOutsideMonitor: Any?
  private var localOutsideMonitor: Any?
  private var hoverLeaveWork: DispatchWorkItem?

  // MARK: - Public

  /// 按当前全部已吸附会话刷新悬浮球展示状态；无会话时自动隐藏并关闭气泡。
  /// 当传入 `dockAnchor`（用户刚完成一次窗口吸附）时：
  /// - 若原本处于隐藏态（0→1）、或跨到了不同屏幕、或同屏未手动固定位置，悬浮球直接跟随到本次吸附的屏幕/边缘/高度。
  func update(
    entries: [DockedWindowEntry],
    preferredScreen: NSScreen?,
    preferredEdge: String,
    dockAnchor: EdgeDockOrbAnchor? = nil
  ) {
    assert(Thread.isMainThread, "EdgeDockOrbController must run on main thread")
    self.entries = entries

    guard !entries.isEmpty else {
      hideAll()
      return
    }

    let screen: NSScreen?
    if let anchor = dockAnchor {
      let sameScreen = currentScreen.map { displayID(for: $0) == displayID(for: anchor.screen) } ?? false
      let shouldFollowAnchor = !isVisible || baseOrigin == nil || !sameScreen || !hasUserPositionedOrb
      if shouldFollowAnchor {
        if !sameScreen && isBubbleOpen {
          closeBubble()
        }
        currentScreen = anchor.screen
        let allowance = edgeAllowance(on: anchor.screen)
        let snapped = EdgeDockOrbPolicy.orbOriginForDockAnchor(
          edge: anchor.edge,
          anchorY: anchor.y,
          visibleFrame: anchor.screen.visibleFrame,
          allowLeftSnap: allowance.allowLeft,
          allowRightSnap: allowance.allowRight
        )
        baseOrigin = snapped.origin
        snappedEdge = snapped.snappedEdge
        hasUserPositionedOrb = false
        savePersistedPosition(origin: snapped.origin, snappedEdge: snapped.snappedEdge, on: anchor.screen)
        screen = anchor.screen
      } else {
        screen = currentScreen
      }
    } else if baseOrigin != nil, let existing = currentScreen, NSScreen.screens.contains(existing) {
      screen = existing
    } else {
      screen = resolveScreen(preferred: preferredScreen)
    }

    guard let screen else {
      hideAll()
      return
    }
    currentScreen = screen

    let orb = ensureOrbWindow()
    let allowance = edgeAllowance(on: screen)
    if baseOrigin == nil {
      loadOrInitOrigin(on: screen, preferredEdge: preferredEdge, allowance: allowance)
    } else if let origin = baseOrigin {
      let clamped = EdgeDockOrbPolicy.clampedOrbOrigin(
        origin,
        in: screen.visibleFrame,
        snapToEdge: snappedEdge != .none,
        allowLeftSnap: allowance.allowLeft,
        allowRightSnap: allowance.allowRight
      )
      baseOrigin = clamped.origin
      if snappedEdge != .none { snappedEdge = clamped.snappedEdge }
    }

    isVisible = true
    orb.updateEntries(entries)
    applyOrbFrame(on: screen, animated: false)
    orb.orderFrontRegardless()

    if isBubbleOpen {
      refreshBubble(on: screen, isInitialOpen: false)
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
    let allowance = edgeAllowance(on: screen)
    if let saved = loadPersistedPosition() {
      let mapped = EdgeDockOrbPolicy.origin(fromNormalized: saved.rx, ry: saved.ry, in: screen.visibleFrame)
      let clamped = EdgeDockOrbPolicy.clampedOrbOrigin(
        mapped,
        in: screen.visibleFrame,
        snapToEdge: saved.snappedEdge != .none,
        allowLeftSnap: allowance.allowLeft,
        allowRightSnap: allowance.allowRight
      )
      baseOrigin = clamped.origin
      snappedEdge = saved.snappedEdge == .none ? .none : clamped.snappedEdge
    } else if let origin = baseOrigin {
      let clamped = EdgeDockOrbPolicy.clampedOrbOrigin(
        origin,
        in: screen.visibleFrame,
        snapToEdge: snappedEdge != .none,
        allowLeftSnap: allowance.allowLeft,
        allowRightSnap: allowance.allowRight
      )
      baseOrigin = clamped.origin
      if snappedEdge != .none { snappedEdge = clamped.snappedEdge }
    }
    applyOrbFrame(on: screen, animated: false)
    if isBubbleOpen {
      refreshBubble(on: screen, isInitialOpen: false)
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
    bubbleWindow?.updateEntries(entries, scrollToTop: false)
  }

  /// 脉冲提醒（新吸附入球或调度中心高亮关联窗口）。
  func pulse() {
    guard isVisible else { return }
    orbWindow?.playPulse()
  }

  /// 关闭气泡（供 MC 激活、合盖休眠、暂停、外部点击等调用）。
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
    baseOrigin = nil
    hasUserPositionedOrb = false
    orbWindow?.cancelPendingDrag()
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
    if isBubbleOpen, bubbleOpenedByHover {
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
    w.onContextMenuRequested = { [weak self, weak w] event in
      guard let self, let w else { return }
      self.showOrbContextMenu(from: w, event: event)
    }
    orbWindow = w
    return w
  }

  private func ensureBubbleWindow() -> EdgeDockOrbBubbleWindow {
    if let existing = bubbleWindow { return existing }
    let w = EdgeDockOrbBubbleWindow()
    w.onItemClicked = { [weak self] entry in
      guard let self else { return }
      let wasLocked = entry.isLocked
      self.onItemClicked?(entry)
      // 若点击的条目已因窗口销毁被清理，且列表中仍有其它窗口，则保留气泡供继续操作
      let stillExists = self.entries.contains { $0.id == entry.id }
      if !wasLocked, stillExists {
        self.closeBubble()
      }
    }
    w.onItemUndock = { [weak self] entry in
      guard let self else { return }
      self.onItemUndock?(entry)
    }
    w.onUndockAll = { [weak self] in
      guard let self else { return }
      self.onUndockAll?()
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

  private func edgeAllowance(on screen: NSScreen) -> (allowLeft: Bool, allowRight: Bool) {
    EdgeDockOrbPolicy.allowedEdgePeeks(
      for: screen.frame,
      allScreenFrames: NSScreen.screens.map(\.frame)
    )
  }

  private func applyOrbFrame(on screen: NSScreen, animated: Bool) {
    guard let orb = orbWindow, let base = baseOrigin else { return }
    let active = isOrbHovered || isBubbleOpen
    let allowance = edgeAllowance(on: screen)
    let targetOrigin = EdgeDockOrbPolicy.presentationOrigin(
      baseOrigin: base,
      snappedEdge: snappedEdge,
      screenFrame: screen.frame,
      visibleFrame: screen.visibleFrame,
      isActive: active,
      allowLeftPeek: allowance.allowLeft,
      allowRightPeek: allowance.allowRight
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

  private func screenForDrag(rawOrigin: CGPoint) -> NSScreen? {
    let mouse = NSEvent.mouseLocation
    if let byMouse = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) {
      return byMouse
    }
    let center = NSPoint(
      x: rawOrigin.x + EdgeDockOrbPolicy.orbWindowSize / 2,
      y: rawOrigin.y + EdgeDockOrbPolicy.orbWindowSize / 2
    )
    return NSScreen.screens.first(where: { $0.frame.contains(center) })
      ?? currentScreen
      ?? NSScreen.main
      ?? NSScreen.screens.first
  }

  private func handleOrbDragged(to rawOrigin: CGPoint) {
    guard let orb = orbWindow, let screen = screenForDrag(rawOrigin: rawOrigin) else { return }
    currentScreen = screen
    let clamped = EdgeDockOrbPolicy.clampedOrbOrigin(rawOrigin, in: screen.visibleFrame, snapToEdge: false)
    baseOrigin = clamped.origin
    snappedEdge = .none
    WindowBackingScale.apply(orb, for: screen)
    orb.setVisualActive(true, snappedEdge: .none)
    orb.setFrameOrigin(clamped.origin)
  }

  private func handleOrbDragEnded(at rawOrigin: CGPoint) {
    guard let screen = screenForDrag(rawOrigin: rawOrigin) else { return }
    currentScreen = screen
    let allowance = edgeAllowance(on: screen)
    let clamped = EdgeDockOrbPolicy.clampedOrbOrigin(
      rawOrigin,
      in: screen.visibleFrame,
      snapToEdge: true,
      allowLeftSnap: allowance.allowLeft,
      allowRightSnap: allowance.allowRight
    )
    baseOrigin = clamped.origin
    snappedEdge = clamped.snappedEdge
    hasUserPositionedOrb = true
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
    refreshBubble(on: screen, isInitialOpen: true)
    installOutsideMonitors()
    // 死会话校验延后至弹窗显示后的下一帧，避免系统 IPC 阻塞点击弹出瞬间的响应
    DispatchQueue.main.async { [weak self] in
      self?.onWillOpenBubble?()
    }
  }

  private func refreshBubble(on screen: NSScreen, isInitialOpen: Bool) {
    guard let base = baseOrigin else { return }
    let allowance = edgeAllowance(on: screen)
    let activeOrbOrigin = EdgeDockOrbPolicy.presentationOrigin(
      baseOrigin: base,
      snappedEdge: snappedEdge,
      screenFrame: screen.frame,
      visibleFrame: screen.visibleFrame,
      isActive: true,
      allowLeftPeek: allowance.allowLeft,
      allowRightPeek: allowance.allowRight
    )
    let orbRect = CGRect(
      origin: activeOrbOrigin,
      size: CGSize(width: EdgeDockOrbPolicy.orbWindowSize, height: EdgeDockOrbPolicy.orbWindowSize)
    )
    let preferredTopY = (!isInitialOpen && bubbleWindow?.isVisible == true) ? bubbleWindow?.frame.maxY : nil
    let frame = EdgeDockOrbPolicy.bubbleFrame(
      orbFrame: orbRect,
      snappedEdge: snappedEdge,
      itemCount: entries.count,
      visibleFrame: screen.visibleFrame,
      preferredTopY: preferredTopY
    )
    let bubble = ensureBubbleWindow()
    WindowBackingScale.apply(bubble, for: screen)
    bubble.showBubble(entries: entries, frame: frame, animateOpening: isInitialOpen)
  }

  // MARK: - Context Menu

  private func showOrbContextMenu(from window: EdgeDockOrbWindow, event: NSEvent) {
    let menu = NSMenu()
    let toggleTitle = isBubbleOpen ? "收起窗口列表" : "展开窗口列表（\(entries.count)）"
    let toggleItem = ClosureMenuItem(title: toggleTitle) { [weak self] in
      self?.handleOrbTapped()
    }
    menu.addItem(toggleItem)
    menu.addItem(.separator())

    let undockAllItem = ClosureMenuItem(title: "全部解除吸附（\(entries.count) 个）") { [weak self] in
      self?.closeBubble()
      self?.onUndockAll?()
    }
    menu.addItem(undockAllItem)

    let switchModeItem = ClosureMenuItem(title: "切换为侧边细线") { [weak self] in
      self?.closeBubble()
      self?.onSwitchToLineMode?()
    }
    menu.addItem(switchModeItem)

    if let contentView = window.contentView {
      NSMenu.popUpContextMenu(menu, with: event, for: contentView)
    }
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
        // 仅当本气泡或悬浮球本身是当前 keyWindow 时消费 Esc，绝不拦截截图/OCR/设置页的 Esc
        if event.keyCode == 53,
           NSApp.isActive,
           let keyWin = NSApp.keyWindow,
           keyWin === self.bubbleWindow || keyWin === self.orbWindow {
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

  private func loadOrInitOrigin(
    on screen: NSScreen,
    preferredEdge: String,
    allowance: (allowLeft: Bool, allowRight: Bool)
  ) {
    if let saved = loadPersistedPosition() {
      let mapped = EdgeDockOrbPolicy.origin(fromNormalized: saved.rx, ry: saved.ry, in: screen.visibleFrame)
      let clamped = EdgeDockOrbPolicy.clampedOrbOrigin(
        mapped,
        in: screen.visibleFrame,
        snapToEdge: saved.snappedEdge != .none,
        allowLeftSnap: allowance.allowLeft,
        allowRightSnap: allowance.allowRight
      )
      baseOrigin = clamped.origin
      snappedEdge = saved.snappedEdge == .none ? .none : clamped.snappedEdge
      return
    }
    let def = EdgeDockOrbPolicy.defaultOrbOrigin(edge: preferredEdge, visibleFrame: screen.visibleFrame)
    let clamped = EdgeDockOrbPolicy.clampedOrbOrigin(
      def.origin,
      in: screen.visibleFrame,
      snapToEdge: true,
      allowLeftSnap: allowance.allowLeft,
      allowRightSnap: allowance.allowRight
    )
    baseOrigin = clamped.origin
    snappedEdge = clamped.snappedEdge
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
  var onContextMenuRequested: ((NSEvent) -> Void)?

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
    orbView.onContextMenuRequested = { [weak self] event in self?.onContextMenuRequested?(event) }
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

  func cancelPendingDrag() {
    orbView.cancelPendingDrag()
  }
}

private final class EdgeDockOrbContentView: NSView {

  var onTapped: (() -> Void)?
  var onDragBegan: (() -> Void)?
  var onDraggedTo: ((CGPoint) -> Void)?
  var onDragEnded: ((CGPoint) -> Void)?
  var onHoverChanged: ((Bool) -> Void)?
  var onContextMenuRequested: ((NSEvent) -> Void)?

  private let ballLayer = CALayer()
  private let ringLayer = CAShapeLayer()
  private let dotsLayer = CALayer()
  private let badgeLayer = CALayer()
  private let badgeTextLayer = CATextLayer()

  private var entries: [DockedWindowEntry] = []
  private var isActive = false
  private var currentSnappedEdge: EdgeDockOrbSnapEdge = .none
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

  override func rightMouseDown(with event: NSEvent) {
    onContextMenuRequested?(event)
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
    let didTrackDown = (dragStartMouse != nil)
    let dragged = hasDragged
    dragStartMouse = nil
    dragStartOrigin = nil
    hasDragged = false
    guard didTrackDown else { return }
    if dragged, let origin = window?.frame.origin {
      onDragEnded?(origin)
    } else {
      onTapped?()
    }
  }

  func cancelPendingDrag() {
    dragStartMouse = nil
    dragStartOrigin = nil
    hasDragged = false
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    ballLayer.transform = CATransform3DIdentity
    CATransaction.commit()
  }

  private func setupLayers() {
    let total = EdgeDockOrbPolicy.orbWindowSize
    let body = EdgeDockOrbPolicy.orbBodySize
    let inset = (total - body) / 2

    ballLayer.frame = CGRect(x: inset, y: inset, width: body, height: body)
    ballLayer.cornerRadius = body / 2
    ballLayer.backgroundColor = NSColor(srgbRed: 22/255, green: 24/255, blue: 32/255, alpha: 0.90).cgColor
    ballLayer.borderWidth = 1.0
    ballLayer.borderColor = NSColor.white.withAlphaComponent(0.24).cgColor
    layer?.addSublayer(ballLayer)

    let ringRect = CGRect(x: 2.5, y: 2.5, width: body - 5, height: body - 5)
    ringLayer.frame = ballLayer.bounds
    ringLayer.path = CGPath(ellipseIn: ringRect, transform: nil)
    ringLayer.fillColor = nil
    ringLayer.strokeColor = ToolboxGlassTheme.accentBlue.withAlphaComponent(0.65).cgColor
    ringLayer.lineWidth = 1.6
    ballLayer.addSublayer(ringLayer)

    dotsLayer.frame = ballLayer.bounds
    ballLayer.addSublayer(dotsLayer)

    let badgeSize: CGFloat = 16
    badgeLayer.frame = badgeFrame(for: .none)
    badgeLayer.cornerRadius = badgeSize / 2
    badgeLayer.backgroundColor = ToolboxGlassTheme.accentBlue.cgColor
    badgeLayer.borderWidth = 1
    badgeLayer.borderColor = NSColor(srgbRed: 12/255, green: 16/255, blue: 24/255, alpha: 0.9).cgColor
    layer?.addSublayer(badgeLayer)

    badgeTextLayer.frame = CGRect(x: 0, y: 2, width: badgeSize, height: badgeSize - 3)
    badgeTextLayer.alignmentMode = .center
    badgeTextLayer.fontSize = 10
    badgeTextLayer.font = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .bold)
    badgeTextLayer.foregroundColor = NSColor.white.cgColor
    badgeTextLayer.contentsScale = NSScreen.main?.backingScaleFactor ?? 2.0
    badgeLayer.addSublayer(badgeTextLayer)
  }

  /// 右贴边时角标镜像至左上角（朝向屏幕内侧），避免半贴边静息态被右侧屏幕裁切
  private func badgeFrame(for snappedEdge: EdgeDockOrbSnapEdge) -> CGRect {
    let total = EdgeDockOrbPolicy.orbWindowSize
    let badgeSize: CGFloat = 16
    let x: CGFloat = (snappedEdge == .right) ? 3 : (total - badgeSize - 3)
    let y: CGFloat = total - badgeSize - 3
    return CGRect(x: x, y: y, width: badgeSize, height: badgeSize)
  }

  func updateEntries(_ newEntries: [DockedWindowEntry]) {
    entries = newEntries
    badgeTextLayer.string = "\(newEntries.count)"
    badgeTextLayer.contentsScale = window?.backingScaleFactor ?? (NSScreen.main?.backingScaleFactor ?? 2.0)

    let hasLocked = newEntries.contains(where: \.isLocked)
    if let newest = newEntries.last {
      let c = EdgeDockColors.nsColor(at: newest.colorIndex)
      ringLayer.strokeColor = (hasLocked ? NSColor.white.withAlphaComponent(0.75) : c.withAlphaComponent(0.8)).cgColor
    }

    dotsLayer.sublayers?.forEach { $0.removeFromSuperlayer() }
    let shown = Array(newEntries.suffix(4))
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
    currentSnappedEdge = snappedEdge
    CATransaction.begin()
    CATransaction.setAnimationDuration(0.16)
    ballLayer.borderColor = NSColor.white.withAlphaComponent(active ? 0.45 : 0.24).cgColor
    ballLayer.transform = active ? CATransform3DMakeScale(1.06, 1.06, 1) : CATransform3DIdentity
    badgeLayer.frame = badgeFrame(for: snappedEdge)
    badgeLayer.opacity = (!active && snappedEdge != .none) ? 0.92 : 1.0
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
  var onUndockAll: (() -> Void)?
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
    bubbleContent.onUndockAll = { [weak self] in self?.onUndockAll?() }
    bubbleContent.onItemHover = { [weak self] e in self?.onItemHover?(e) }
    bubbleContent.onItemUnhover = { [weak self] e in self?.onItemUnhover?(e) }
    bubbleContent.onHoverChanged = { [weak self] inside in self?.onHoverChanged?(inside) }
    contentView = bubbleContent
    orderOut(nil)
  }

  func showBubble(entries: [DockedWindowEntry], frame: CGRect, animateOpening: Bool) {
    let wasHidden = !isVisible
    setFrame(frame, display: false)
    bubbleContent.frame = NSRect(origin: .zero, size: frame.size)
    bubbleContent.updateEntries(entries, scrollToTop: wasHidden || animateOpening)
    if wasHidden && animateOpening {
      alphaValue = 0
      orderFrontRegardless()
      NSAnimationContext.runAnimationGroup { ctx in
        ctx.duration = 0.14
        ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
        self.animator().alphaValue = 1
      }
    } else {
      alphaValue = 1
      orderFrontRegardless()
    }
  }

  func updateEntries(_ entries: [DockedWindowEntry], scrollToTop: Bool = false) {
    bubbleContent.updateEntries(entries, scrollToTop: scrollToTop)
  }

  func hideBubble() {
    bubbleContent.clearHover()
    orderOut(nil)
  }
}

private final class EdgeDockOrbBubbleContentView: NSView {

  var onItemClicked: ((DockedWindowEntry) -> Void)?
  var onItemUndock: ((DockedWindowEntry) -> Void)?
  var onUndockAll: (() -> Void)?
  var onItemHover: ((DockedWindowEntry) -> Void)?
  var onItemUnhover: ((DockedWindowEntry) -> Void)?
  var onHoverChanged: ((Bool) -> Void)?

  private(set) var isMouseInside = false

  private var backdropView: NSView!
  private var contentHost: NSView!
  private let headerLabel = NSTextField(labelWithString: "已收纳窗口")
  private let countLabel = NSTextField(labelWithString: "")
  private let undockAllButton = NSButton()
  private let scrollView = NSScrollView()
  private let listContainer = NSView()
  private var rowViews: [EdgeDockOrbRowView] = []
  private var rowViewsByID: [String: EdgeDockOrbRowView] = [:]
  private var hoveredEntry: DockedWindowEntry?
  private var isUndockAllHovered = false

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true

    let glass = ToolboxGlass.installGlass(
      in: self,
      cornerRadius: 14,
      style: .clear,
      tint: nil,
      interactive: true
    )
    backdropView = glass.backdrop
    contentHost = glass.contentHost

    headerLabel.font = .systemFont(ofSize: 11, weight: .semibold)
    headerLabel.textColor = ToolboxGlassTheme.labelPrimary
    contentHost.addSubview(headerLabel)

    countLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)
    countLabel.textColor = ToolboxGlassTheme.accentBlue
    countLabel.alignment = .left
    contentHost.addSubview(countLabel)

    undockAllButton.title = "全部解除"
    undockAllButton.bezelStyle = .inline
    undockAllButton.isBordered = false
    undockAllButton.wantsLayer = true
    undockAllButton.layer?.cornerRadius = 5
    undockAllButton.layer?.backgroundColor = ToolboxGlassTheme.plainWellFill.cgColor
    undockAllButton.font = .systemFont(ofSize: 10, weight: .medium)
    undockAllButton.contentTintColor = ToolboxGlassTheme.labelPrimary
    undockAllButton.target = self
    undockAllButton.action = #selector(handleUndockAllClick)
    undockAllButton.toolTip = "全部恢复并解除吸附"
    contentHost.addSubview(undockAllButton)

    scrollView.drawsBackground = false
    scrollView.hasVerticalScroller = true
    scrollView.autohidesScrollers = true
    scrollView.borderType = .noBorder
    scrollView.documentView = listContainer
    contentHost.addSubview(scrollView)
  }

  required init?(coder: NSCoder) { return nil }

  @objc private func handleUndockAllClick() {
    onUndockAll?()
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    for area in trackingAreas { removeTrackingArea(area) }
    addTrackingArea(NSTrackingArea(
      rect: bounds,
      options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
      owner: self,
      userInfo: nil
    ))
    addTrackingArea(NSTrackingArea(
      rect: .zero,
      options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
      owner: self,
      userInfo: ["undockAll": true]
    ))
    if !undockAllButton.isHidden {
      undockAllButton.trackingAreas.forEach { undockAllButton.removeTrackingArea($0) }
      undockAllButton.addTrackingArea(NSTrackingArea(
        rect: .zero,
        options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
        owner: self,
        userInfo: ["undockAll": true]
      ))
    }
  }

  override func mouseEntered(with event: NSEvent) {
    if event.trackingArea?.userInfo?["undockAll"] != nil {
      isUndockAllHovered = true
      undockAllButton.layer?.backgroundColor = ToolboxGlassTheme.labelPrimary.withAlphaComponent(0.14).cgColor
      return
    }
    isMouseInside = true
    onHoverChanged?(true)
  }

  override func mouseExited(with event: NSEvent) {
    if event.trackingArea?.userInfo?["undockAll"] != nil {
      isUndockAllHovered = false
      undockAllButton.layer?.backgroundColor = ToolboxGlassTheme.plainWellFill.cgColor
      return
    }
    isMouseInside = false
    clearHover()
    onHoverChanged?(false)
  }

  func clearHover() {
    if isUndockAllHovered {
      isUndockAllHovered = false
      undockAllButton.layer?.backgroundColor = ToolboxGlassTheme.plainWellFill.cgColor
    }
    if let prev = hoveredEntry {
      hoveredEntry = nil
      onItemUnhover?(prev)
    }
    rowViews.forEach { $0.setHovered(false) }
  }

  func updateEntries(_ entries: [DockedWindowEntry], scrollToTop: Bool) {
    let w = bounds.width
    let h = bounds.height
    backdropView.frame = bounds
    contentHost.frame = bounds

    let headerH = EdgeDockOrbPolicy.bubbleHeaderHeight
    headerLabel.frame = NSRect(x: 12, y: h - headerH + 6, width: 68, height: 16)
    countLabel.stringValue = "(\(entries.count))"
    countLabel.frame = NSRect(x: 78, y: h - headerH + 6, width: 42, height: 16)
    undockAllButton.frame = NSRect(x: w - 68, y: h - headerH + 5, width: 58, height: 18)
    undockAllButton.isHidden = entries.isEmpty

    let pad = EdgeDockOrbPolicy.bubbleVerticalPadding
    let scrollH = max(0, h - headerH - pad / 2)
    scrollView.frame = NSRect(x: 0, y: pad / 2, width: w, height: scrollH)

    let previousOffsetY = scrollView.contentView.bounds.origin.y
    let rowH = EdgeDockOrbPolicy.bubbleRowHeight
    let totalListH = CGFloat(entries.count) * rowH
    listContainer.frame = NSRect(x: 0, y: 0, width: w, height: max(scrollH, totalListH))

    let incomingIDs = Set(entries.map(\.id))
    for (id, obsoleteView) in rowViewsByID where !incomingIDs.contains(id) {
      if hoveredEntry?.id == id {
        if let prev = hoveredEntry { onItemUnhover?(prev) }
        hoveredEntry = nil
      }
      obsoleteView.removeFromSuperview()
      rowViewsByID.removeValue(forKey: id)
    }

    var newRowViews: [EdgeDockOrbRowView] = []
    newRowViews.reserveCapacity(entries.count)

    for (idx, entry) in entries.enumerated() {
      let y = listContainer.frame.height - CGFloat(idx + 1) * rowH
      let rowFrame = NSRect(x: 6, y: y + 2, width: w - 12, height: rowH - 4)
      let row: EdgeDockOrbRowView
      if let existing = rowViewsByID[entry.id] {
        row = existing
        row.frame = rowFrame
        row.update(entry: entry)
      } else {
        row = EdgeDockOrbRowView(entry: entry, frame: rowFrame)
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
        rowViewsByID[entry.id] = row
      }
      newRowViews.append(row)
    }
    rowViews = newRowViews

    let maxScrollY = max(0, totalListH - scrollH)
    if scrollToTop {
      scrollView.contentView.scroll(to: NSPoint(x: 0, y: maxScrollY))
    } else {
      let clampedY = min(max(0, previousOffsetY), maxScrollY)
      scrollView.contentView.scroll(to: NSPoint(x: 0, y: clampedY))
    }

    syncHoverUnderMouse()
  }

  /// 行重排/更新后按当前光标位置即时同步悬停行，避免吸回或删行后 `×` 按钮闪隐
  private func syncHoverUnderMouse() {
    guard let win = window, win.isVisible else { return }
    let ptInSelf = convert(win.mouseLocationOutsideOfEventStream, from: nil)
    guard bounds.contains(ptInSelf) else { return }
    let ptInList = listContainer.convert(win.mouseLocationOutsideOfEventStream, from: nil)
    var matchedRow: EdgeDockOrbRowView?
    for row in rowViews {
      let hit = row.frame.contains(ptInList)
      row.setHovered(hit)
      if hit { matchedRow = row }
    }
    if let matched = matchedRow {
      if hoveredEntry?.id != matched.entry.id {
        if let prev = hoveredEntry { onItemUnhover?(prev) }
        hoveredEntry = matched.entry
        onItemHover?(matched.entry)
      } else {
        hoveredEntry = matched.entry
      }
    } else if let prev = hoveredEntry {
      hoveredEntry = nil
      onItemUnhover?(prev)
    }
  }
}

private final class EdgeDockOrbRowView: NSView {

  private(set) var entry: DockedWindowEntry
  var onClicked: ((DockedWindowEntry) -> Void)?
  var onUndock: ((DockedWindowEntry) -> Void)?
  var onHover: ((DockedWindowEntry, Bool) -> Void)?

  private let dotLayer = CALayer()
  private let iconView = NSImageView()
  private let appLabel = NSTextField(labelWithString: "")
  private let subLabel = NSTextField(labelWithString: "")
  private let lockedBadge = NSTextField(labelWithString: "已呼出")
  private let undockButton = NSButton()
  private var isHovered = false

  init(entry: DockedWindowEntry, frame: NSRect) {
    self.entry = entry
    super.init(frame: frame)
    wantsLayer = true
    layer?.cornerRadius = 9
    setupSubviews()
    applyEntryAndLayout()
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
    if undockButton.frame.contains(pt), !undockButton.isHidden {
      return
    }
    onClicked?(entry)
  }

  func update(entry newEntry: DockedWindowEntry) {
    self.entry = newEntry
    applyEntryAndLayout()
  }

  func setHovered(_ hovered: Bool) {
    guard hovered != isHovered else { return }
    isHovered = hovered
    layer?.backgroundColor = hovered
      ? ToolboxGlassTheme.plainWellFill.cgColor
      : NSColor.clear.cgColor
    undockButton.isHidden = !hovered
  }

  private func setupSubviews() {
    layer?.addSublayer(dotLayer)

    iconView.imageScaling = .scaleProportionallyUpOrDown
    iconView.image = EdgeDockOrbIconCache.icon(for: entry.pid)
    addSubview(iconView)

    appLabel.font = .systemFont(ofSize: 12, weight: .medium)
    appLabel.textColor = ToolboxGlassTheme.labelPrimary
    appLabel.lineBreakMode = .byTruncatingTail
    addSubview(appLabel)

    subLabel.font = .systemFont(ofSize: 10, weight: .regular)
    subLabel.textColor = ToolboxGlassTheme.labelSecondary
    subLabel.lineBreakMode = .byTruncatingTail
    addSubview(subLabel)

    lockedBadge.font = .systemFont(ofSize: 9.5, weight: .medium)
    lockedBadge.textColor = ToolboxGlassTheme.accentBlue
    lockedBadge.alignment = .right
    addSubview(lockedBadge)

    undockButton.title = "×"
    undockButton.bezelStyle = .inline
    undockButton.isBordered = false
    undockButton.wantsLayer = true
    undockButton.layer?.cornerRadius = 11
    undockButton.layer?.backgroundColor = ToolboxGlassTheme.plainWellFill.cgColor
    undockButton.font = .systemFont(ofSize: 13, weight: .semibold)
    undockButton.contentTintColor = ToolboxGlassTheme.labelPrimary
    undockButton.target = self
    undockButton.action = #selector(handleUndockClick)
    undockButton.toolTip = "解除吸附"
    undockButton.isHidden = true
    addSubview(undockButton)
  }

  private func applyEntryAndLayout() {
    let h = bounds.height
    let w = bounds.width

    dotLayer.frame = CGRect(x: 8, y: (h - 7) / 2, width: 7, height: 7)
    dotLayer.cornerRadius = 3.5
    dotLayer.backgroundColor = entry.isLocked
      ? NSColor.white.withAlphaComponent(0.35).cgColor
      : EdgeDockColors.nsColor(at: entry.colorIndex).cgColor

    iconView.frame = NSRect(x: 20, y: (h - 22) / 2, width: 22, height: 22)

    let hasSubtitle = !entry.windowTitle.isEmpty
    let trailingReserve: CGFloat = entry.isLocked ? 114 : 78
    let textWidth = max(60, w - trailingReserve)

    appLabel.stringValue = entry.appName
    appLabel.frame = NSRect(x: 48, y: hasSubtitle ? (h / 2 - 1) : (h - 16) / 2, width: textWidth, height: 16)

    subLabel.stringValue = entry.windowTitle
    subLabel.isHidden = !hasSubtitle
    subLabel.frame = NSRect(x: 48, y: 4, width: textWidth, height: 14)

    lockedBadge.isHidden = !entry.isLocked
    lockedBadge.frame = NSRect(x: w - 68, y: (h - 14) / 2, width: 38, height: 14)

    undockButton.frame = NSRect(x: w - 26, y: (h - 22) / 2, width: 22, height: 22)
  }

  @objc private func handleUndockClick() {
    onUndock?(entry)
  }
}
