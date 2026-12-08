// Copyright 2026 Toolbox. All rights reserved.
//
// ClotheslinePanelController.swift
// 晾衣绳顶部浮窗控制器：按快捷键呼出/收起，展开期挂载临时键鼠监视，收起即销毁释放缓存

import AppKit
import Carbon.HIToolbox
import SwiftUI

final class ClotheslinePanelController {

  private let store: ClipboardStore
  private let vm = ClotheslineViewModel()
  private var panel: ClotheslinePanel?

  private var isShown = false
  private var retractWork: DispatchWorkItem?
  private var clickOutsideMonitor: Any?
  private var keyDownMonitor: Any?

  init(store: ClipboardStore) {
    self.store = store
  }

  deinit {
    teardown()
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
    p.setFrame(targetFrame, display: true)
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
    p.allowsKeyForSearch = false
    p.orderFrontRegardless()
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
    removeTemporaryMonitors()

    vm.revealed = false
    vm.isSearching = false
    vm.query = ""
    vm.selectedIDs.removeAll()
    panel?.allowsKeyForSearch = false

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

  func teardown() {
    retractWork?.cancel()
    retractWork = nil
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
      onCardDoubleClick: { [weak self] item in self?.handleCardDoubleClick(item) },
      onDelete: { [weak self] ids in self?.animateDelete(ids) },
      onTogglePin: { [weak self] id in self?.store.togglePin(id) },
      onHold: { [weak self] item in self?.handleHold(item) },
      onCopyPath: { [weak self] ids in self?.copyPaths(ids) },
      onClearLoose: { [weak self] in self?.store.clearAll(keepPinned: true) },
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

    // 点击卡片写入剪贴板后短展示复制反馈，随后自动收起晾衣绳
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.20) { [weak self] in
      self?.hide()
    }
  }

  private func handleCardDoubleClick(_ item: ClipboardItem) {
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
    let items = store.items.filter { ids.contains($0.id) }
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
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.20) { [weak self] in
      self?.hide()
    }
  }

  private func animateDelete(_ ids: [UUID]) {
    let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    guard !reduceMotion else {
      store.remove(ids)
      return
    }
    for id in ids {
      vm.fallingIDs.insert(id)
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.34) { [weak self] in
      guard let self else { return }
      self.store.remove(ids)
      for id in ids {
        self.vm.fallingIDs.remove(id)
      }
    }
  }

  private func loadMoreHistory() {
    vm.loadedLimit += ClotheslineLayoutPolicy.loadMoreStep
    vm.triggerGust()
  }

  private func handleScroll(_ event: NSEvent) {
    let step = ClotheslineLayoutPolicy.horizontalScrollDelta(
      deltaX: event.scrollingDeltaX,
      deltaY: event.scrollingDeltaY,
      hasPreciseDeltas: event.hasPreciseScrollingDeltas
    )
    guard step != 0 else { return }

    let searching = !vm.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    let sourceItems: [ClipboardItem] = searching
      ? store.items.filter { store.matchesQuery($0, query: vm.query) }
      : store.items

    let slots = sourceItems.map { ClotheslineSlotItem(id: $0.id, isPinned: $0.isPinned, createdAt: $0.createdAt) }
    let page = ClotheslineLayoutPolicy.pageSlice(items: slots, loadedLimit: vm.loadedLimit, isSearching: searching)
    let pinnedCount = searching ? 0 : page.visibleItems.prefix { $0.isPinned }.count

    let maxScroll = ClotheslineLayoutPolicy.maxScrollOffset(
      totalCount: page.visibleItems.count,
      pinnedCount: pinnedCount,
      visibleCount: vm.visibleCount,
      hasMoreOlderItems: page.hiddenOlderCount > 0
    )
    vm.scrollOffset = max(0, min(maxScroll, vm.scrollOffset + step))
  }

  private func focusSearchField() {
    guard let panel else { return }
    panel.allowsKeyForSearch = true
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
      let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

      if event.keyCode == UInt16(kVK_Escape) {
        if self.vm.isSearching {
          self.vm.isSearching = false
          self.vm.query = ""
          self.panel?.allowsKeyForSearch = false
        } else {
          self.hide()
        }
        return nil
      }

      if flags == .command, event.charactersIgnoringModifiers?.lowercased() == "f" {
        self.vm.isSearching.toggle()
        if !self.vm.isSearching {
          self.vm.query = ""
          self.panel?.allowsKeyForSearch = false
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
          DispatchQueue.main.asyncAfter(deadline: .now() + 0.20) { [weak self] in
            self?.hide()
          }
          return nil
        }
      }

      if flags == .command, event.charactersIgnoringModifiers?.lowercased() == "z", !self.vm.isSearching {
        if self.store.undoLastDelete() {
          self.vm.triggerGust()
        }
        return nil
      }

      return event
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
  var allowsKeyForSearch = false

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

  override var canBecomeKey: Bool { allowsKeyForSearch }
  override var canBecomeMain: Bool { false }

  override func sendEvent(_ event: NSEvent) {
    if event.type == .scrollWheel, let onScroll {
      onScroll(event)
      return
    }
    super.sendEvent(event)
  }
}
