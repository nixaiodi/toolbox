// Copyright 2026 Toolbox. All rights reserved.
//
// ClotheslinePanelController.swift
// 晾衣绳顶部浮窗控制器：按快捷键呼出/收起，展开期挂载临时键鼠监视，收起即销毁释放缓存

import AppKit
import Carbon.HIToolbox
import Combine
import SwiftUI

final class ClotheslinePanelController {

  private let store: ClipboardStore
  private let vm = ClotheslineViewModel()
  private var panel: ClotheslinePanel?

  private var isShown = false
  private var retractWork: DispatchWorkItem?
  private var autoHideWork: DispatchWorkItem?
  private var pendingDeleteIDs: Set<UUID> = []
  private var clickOutsideMonitor: Any?
  private var keyDownMonitor: Any?
  private var screenChangeObserver: NSObjectProtocol?
  private var cancellables = Set<AnyCancellable>()

  init(store: ClipboardStore) {
    self.store = store
    vm.$query
      .dropFirst()
      .receive(on: DispatchQueue.main)
      .sink { [weak self] _ in
        self?.vm.scrollOffset = 0
      }
      .store(in: &cancellables)
    store.$items
      .dropFirst()
      .receive(on: DispatchQueue.main)
      .sink { [weak self] _ in
        self?.clampScrollOffset()
      }
      .store(in: &cancellables)
  }

  deinit {
    if Thread.isMainThread {
      teardown(flushPendingDeletes: false)
    } else {
      retractWork?.cancel()
      autoHideWork?.cancel()
    }
  }

  var isVisible: Bool { isShown }

  func toggle() {
    if isShown {
      hide()
    } else {
      show()
    }
  }

  func show() {
    retractWork?.cancel()
    retractWork = nil
    autoHideWork?.cancel()
    autoHideWork = nil

    let screen = screenUnderPointer()
    let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    let totalHeight = ClotheslineLayoutPolicy.panelHeight + 48
    let targetFrame = NSRect(
      x: visible.minX,
      y: visible.maxY - totalHeight,
      width: visible.width,
      height: totalHeight
    )

    let p = ensurePanel()
    p.ignoresMouseEvents = false
    p.setFrame(targetFrame, display: false)
    p.contentView?.layoutSubtreeIfNeeded()
    if let screen {
      WindowBackingScale.apply(p, for: screen)
    }

    vm.visibleCount = ClotheslineLayoutPolicy.visibleCapacity(forScreenWidth: visible.width)
    vm.loadedLimit = ClotheslineLayoutPolicy.defaultPageSize
    vm.scrollOffset = 0
    vm.selectedIDs.removeAll()
    vm.fallingIDs.removeAll()
    vm.copiedID = nil
    vm.isSearching = false
    vm.query = ""

    isShown = true
    p.allowsKeyFocus = true
    p.makeKeyAndOrderFront(nil)
    Logger.info("晾衣绳面板展开（条目数=\(store.items.count)）", module: "Clipboard")

    // 下一帧开启展开动画与轻风微晃
    DispatchQueue.main.async { [weak self] in
      guard let self, self.isShown else { return }
      self.vm.revealed = true
      self.vm.triggerGust()
    }

    installTemporaryMonitors()
  }

  func hide() {
    guard isShown else { return }
    isShown = false
    autoHideWork?.cancel()
    autoHideWork = nil
    removeTemporaryMonitors()

    vm.revealed = false
    vm.isSearching = false
    vm.query = ""
    vm.selectedIDs.removeAll()
    panel?.allowsKeyFocus = false
    panel?.ignoresMouseEvents = true

    retractWork?.cancel()
    let work = DispatchWorkItem { [weak self] in
      guard let self, !self.isShown else { return }
      // 退出收起后彻底释放视图树、图层与图像缓存，并将分页复位回默认 50 条
      self.panel?.orderOut(nil)
      self.panel?.contentView = nil
      self.panel = nil
      self.vm.loadedLimit = ClotheslineLayoutPolicy.defaultPageSize
      self.vm.scrollOffset = 0
      self.store.releaseImageCache()
    }
    retractWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.24, execute: work)
  }

  func teardown(flushPendingDeletes: Bool = false) {
    retractWork?.cancel()
    retractWork = nil
    autoHideWork?.cancel()
    autoHideWork = nil
    if flushPendingDeletes && !pendingDeleteIDs.isEmpty {
      let pending = Array(pendingDeleteIDs)
      pendingDeleteIDs.removeAll()
      vm.fallingIDs.removeAll()
      store.remove(pending, recordUndo: false)
    }
    isShown = false
    removeTemporaryMonitors()
    panel?.orderOut(nil)
    panel?.contentView = nil
    panel = nil
    store.releaseImageCache()
  }

  // MARK: - Panel Setup

  private func ensurePanel() -> ClotheslinePanel {
    if let existing = panel {
      return existing
    }
    let rootView = ClotheslineView(
      store: store,
      vm: vm,
      onCardClick: { [weak self] item in self?.handleCardClick(item) },
      onCardOpen: { [weak self] item in self?.handleCardOpen(item) },
      onDelete: { [weak self] ids in self?.animateDelete(ids) },
      onTogglePin: { [weak self] id in
        self?.store.togglePin(id)
        self?.clampScrollOffset()
      },
      onHold: { [weak self] item in self?.handleHold(item) },
      onCopyPath: { [weak self] ids in self?.copyPaths(ids) },
      onClearLoose: { [weak self] in
        self?.store.clearAll(keepPinned: true)
        self?.clampScrollOffset()
      },
      onLoadMore: { [weak self] in self?.loadMoreHistory() },
      onScrollToNewest: { [weak self] in
        withAnimation(.spring(response: 0.38, dampingFraction: 0.85)) {
          self?.vm.scrollOffset = 0
        }
      },
      onRequestSearchFocus: { [weak self] in self?.focusSearchField() },
      onDismiss: { [weak self] in self?.hide() }
    )
    let hosting = NSHostingView(rootView: rootView)
    hosting.sizingOptions = []

    let p = ClotheslinePanel(contentView: hosting)
    p.onScroll = { [weak self] event in
      self?.handleScroll(event)
    }
    panel = p
    return p
  }

  // MARK: - Card Actions

  private func handleCardClick(_ item: ClipboardItem) {
    let targets: [UUID]
    if vm.selectedIDs.contains(item.id) && vm.selectedIDs.count > 1 {
      targets = store.items.map(\.id).filter { vm.selectedIDs.contains($0) }
    } else {
      targets = [item.id]
    }
    guard store.writeToPasteboard(targets) else { return }
    vm.copiedID = item.id
    scheduleAutoHide()
  }

  private func scheduleAutoHide() {
    autoHideWork?.cancel()
    let work = DispatchWorkItem { [weak self] in
      self?.hide()
    }
    autoHideWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.20, execute: work)
  }

  private func handleCardOpen(_ item: ClipboardItem) {
    if item.kind == .link, let url = item.linkURL {
      NSWorkspace.shared.open(url)
      hide()
      return
    }
    NSWorkspace.shared.open(store.fileURL(for: item))
    hide()
  }

  private func handleHold(_ item: ClipboardItem) {
    ClipboardHeldManager.shared.show(item: item, store: store)
    hide()
  }

  private func copyPaths(_ ids: [UUID]) {
    let idSet = Set(ids)
    let items = store.items.filter { idSet.contains($0.id) }
    guard !items.isEmpty else { return }
    let escaped = items.map { shellEscape(store.fileURL(for: $0).path) }.joined(separator: " ")
    let pb = NSPasteboard.general
    let entry = NSPasteboardItem()
    entry.setString(escaped, forType: .string)
    entry.setData(Data(), forType: NSPasteboard.PasteboardType(ClipboardFilterPolicy.selfCopyTypeIdentifier))
    pb.clearContents()
    pb.writeObjects([entry])
    if let first = items.first {
      vm.copiedID = first.id
    }
    scheduleAutoHide()
  }

  private func animateDelete(_ ids: [UUID]) {
    let idSet = Set(ids)
    guard !idSet.isEmpty else { return }
    let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    guard !reduceMotion else {
      store.remove(Array(idSet))
      clampScrollOffset()
      return
    }
    for id in idSet {
      vm.fallingIDs.insert(id)
      pendingDeleteIDs.insert(id)
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.34) { [weak self, weak store] in
      let remaining: [UUID]
      if let self {
        let settled = Array(self.pendingDeleteIDs.intersection(idSet))
        self.pendingDeleteIDs.subtract(idSet)
        for id in idSet { self.vm.fallingIDs.remove(id) }
        remaining = settled
      } else {
        remaining = Array(idSet)
      }
      if !remaining.isEmpty {
        store?.remove(remaining)
      }
      self?.clampScrollOffset()
    }
  }

  private func loadMoreHistory() {
    vm.loadedLimit += ClotheslineLayoutPolicy.loadMoreStep
    vm.triggerGust()
  }

  private func currentMaxScrollOffset() -> CGFloat {
    let searching = !vm.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    let sourceItems: [ClipboardItem] = searching
      ? store.items.filter { store.matchesQuery($0, query: vm.query) }
      : store.items
    let slots = sourceItems.map { ClotheslineSlotItem(id: $0.id, isPinned: $0.isPinned, createdAt: $0.createdAt) }
    let page = ClotheslineLayoutPolicy.pageSlice(items: slots, loadedLimit: vm.loadedLimit, isSearching: searching)
    let pinnedCount = searching ? 0 : page.visibleItems.prefix { $0.isPinned }.count
    return ClotheslineLayoutPolicy.maxScrollOffset(
      totalCount: page.visibleItems.count,
      pinnedCount: pinnedCount,
      visibleCount: vm.visibleCount,
      hasMoreOlderItems: page.hiddenOlderCount > 0
    )
  }

  private func clampScrollOffset() {
    let maxScroll = currentMaxScrollOffset()
    if vm.scrollOffset > maxScroll || vm.scrollOffset < 0 {
      vm.scrollOffset = max(0, min(maxScroll, vm.scrollOffset))
    }
  }

  private func handleScroll(_ event: NSEvent) {
    let step = ClotheslineLayoutPolicy.horizontalScrollDelta(
      deltaX: event.scrollingDeltaX,
      deltaY: event.scrollingDeltaY,
      hasPreciseDeltas: event.hasPreciseScrollingDeltas
    )
    guard step != 0 else { return }
    let maxScroll = currentMaxScrollOffset()
    vm.scrollOffset = max(0, min(maxScroll, vm.scrollOffset + step))
  }

  private func focusSearchField() {
    guard let panel else { return }
    panel.allowsKeyFocus = true
    panel.makeKey()
    // 找到内置 NSTextField 并聚焦
    DispatchQueue.main.async {
      if let textField = Self.findTextField(in: panel.contentView) {
        panel.makeFirstResponder(textField)
      }
    }
  }

  private static func findTextField(in view: NSView?) -> NSTextField? {
    guard let view else { return nil }
    if let tf = view as? NSTextField, tf.isEditable { return tf }
    for sub in view.subviews {
      if let found = findTextField(in: sub) { return found }
    }
    return nil
  }

  // MARK: - 仅展开期间挂载的临时键鼠监视（收起即移除，空闲零开销）

  private func installTemporaryMonitors() {
    removeTemporaryMonitors()

    clickOutsideMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
      guard let self, self.isShown else { return }
      // 点在其他应用窗口时自动收起晾衣绳
      self.hide()
    }

    keyDownMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
      guard let self, self.isShown else { return event }
      let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])

      if event.keyCode == UInt16(kVK_Escape) {
        // 中文输入法组词态优先交还给输入法取消候选
        if let tv = self.panel?.firstResponder as? NSTextView, tv.hasMarkedText() {
          return event
        }
        if self.vm.isSearching {
          self.vm.isSearching = false
          self.vm.query = ""
        } else {
          self.hide()
        }
        return nil
      }

      if flags == .command, event.charactersIgnoringModifiers?.lowercased() == "f" {
        self.vm.isSearching.toggle()
        if !self.vm.isSearching {
          self.vm.query = ""
        } else {
          self.focusSearchField()
        }
        return nil
      }

      if flags == .command, event.charactersIgnoringModifiers?.lowercased() == "c", !self.vm.isSearching {
        let targets: [ClipboardItem] = if !self.vm.selectedIDs.isEmpty {
          self.store.items.filter { self.vm.selectedIDs.contains($0.id) }
        } else if let latest = self.store.items.last {
          [latest]
        } else {
          []
        }
        if let first = targets.first, self.store.writeToPasteboard(targets.map(\.id)) {
          self.vm.copiedID = first.id
          self.scheduleAutoHide()
          return nil
        }
      }

      if flags == .command, event.charactersIgnoringModifiers?.lowercased() == "z", !self.vm.isSearching {
        if self.store.undoLastDelete() {
          self.vm.triggerGust()
          self.clampScrollOffset()
        }
        return nil
      }

      return event
    }

    // 切换前台应用（如 ⌘Tab / Spotlight）时自动收起晾衣绳
    WorkspaceLifecycleHub.shared.acquireAppActivation(owner: "clipboard.panel") { [weak self] app in
      guard let self, self.isShown else { return }
      if app.bundleIdentifier != Bundle.main.bundleIdentifier {
        self.hide()
      }
    }

    // 展开期屏幕热插拔或分辨率更改时同步重算尺寸与 DPI
    screenChangeObserver = NotificationCenter.default.addObserver(
      forName: NSApplication.didChangeScreenParametersNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      guard let self, self.isShown, let panel = self.panel else { return }
      let screen = self.screenUnderPointer()
      let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
      let totalHeight = ClotheslineLayoutPolicy.panelHeight + 48
      let frame = NSRect(x: visible.minX, y: visible.maxY - totalHeight, width: visible.width, height: totalHeight)
      panel.setFrame(frame, display: false)
      panel.contentView?.layoutSubtreeIfNeeded()
      if let screen { WindowBackingScale.apply(panel, for: screen) }
      self.vm.visibleCount = ClotheslineLayoutPolicy.visibleCapacity(forScreenWidth: visible.width)
      self.clampScrollOffset()
    }
  }

  private func removeTemporaryMonitors() {
    if let monitor = clickOutsideMonitor {
      NSEvent.removeMonitor(monitor)
      clickOutsideMonitor = nil
    }
    if let monitor = keyDownMonitor {
      NSEvent.removeMonitor(monitor)
      keyDownMonitor = nil
    }
    if let obs = screenChangeObserver {
      NotificationCenter.default.removeObserver(obs)
      screenChangeObserver = nil
    }
    WorkspaceLifecycleHub.shared.releaseAppActivation(owner: "clipboard.panel")
  }

  private func screenUnderPointer() -> NSScreen? {
    let mouse = NSEvent.mouseLocation
    return NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) }
      ?? NSScreen.main
      ?? NSScreen.screens.first
  }

  private func shellEscape(_ path: String) -> String {
    let special = Set(" \t\n\\'\"`$&|;<>()[]{}*?!#~")
    return path.reduce(into: "") { out, c in
      if special.contains(c) { out.append("\\") }
      out.append(c)
    }
  }
}

// MARK: - 无焦点顶部面板窗口

private final class ClotheslinePanel: NSPanel {
  var onScroll: ((NSEvent) -> Void)?
  var allowsKeyFocus = false

  init(contentView: NSView) {
    super.init(
      contentRect: .zero,
      styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered,
      defer: false
    )
    isOpaque = false
    backgroundColor = .clear
    hasShadow = false
    // 层级 23 > 19，严守 MC 覆盖窗边界；低于菜单栏 25
    level = NSWindow.Level(rawValue: 23)
    collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
    hidesOnDeactivate = false
    isMovable = false
    ignoresMouseEvents = false
    self.contentView = contentView
  }

  override var canBecomeKey: Bool { allowsKeyFocus }
  override var canBecomeMain: Bool { false }

  override func sendEvent(_ event: NSEvent) {
    if event.type == .scrollWheel, let onScroll {
      onScroll(event)
      return
    }
    super.sendEvent(event)
  }
}
