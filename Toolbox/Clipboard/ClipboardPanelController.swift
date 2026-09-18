// Copyright 2026 Toolbox. All rights reserved.
//
// ClipboardPanelController.swift
// 剪切板历史面板控制器（F1）
//
// 面板特性（参考 Maccy FloatingPanel / Deck 体验）：
// - nonactivating NSPanel：呼出时不抢当前应用焦点，保证自动粘贴目标正确
// - 失焦自动关闭；Esc 关闭；↑↓ 选择、回车粘贴
// - 键盘监听仅在面板可见期间存在（本地事件监视器，隐藏即移除，空闲零开销）

import AppKit
import SwiftUI

/// 不抢焦点的面板窗口
final class NonactivatingPanel: NSPanel {
  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { false }
}

/// 面板内容宿主视图：头部条「剪切板 + N 条」拖动移动窗口（F-6 用户需求）。
/// 拖动条以外的点击（筛选按钮/列表条目/滚动）原样交给 SwiftUI，互不干扰。
final class PanelHostingView: NSHostingView<ClipboardPanelView> {
  /// 头部拖动条高度（headerBar：14pt 顶距 + ~16pt 内容；不含下方分类筛选按钮区）
  private static let dragHeaderHeight: CGFloat = 30

  override func mouseDown(with event: NSEvent) {
    let p = convert(event.locationInWindow, from: nil)
    // NSHostingView 翻转坐标（y 向下）：头部条在顶部
    if p.y <= Self.dragHeaderHeight, let window = window {
      window.performDrag(with: event)   // 原生拖动循环：跟手移动，松手即结束
      return
    }
    super.mouseDown(with: event)
  }
}

/// 剪切板面板控制器
final class ClipboardPanelController {

  // MARK: - Properties

  private let panel: NonactivatingPanel
  private let viewModel: ClipboardPanelViewModel
  private let settingsService: SettingsService
  private var keyMonitor: Any?
  private var resignObserver: NSObjectProtocol?

  /// 可见性变化回调（协调器转发给监听器调节捕获间隔）
  var onVisibilityChange: ((Bool) -> Void)?

  private static let panelSize = NSSize(width: 380, height: 480)

  var isVisible: Bool { panel.isVisible }

  // MARK: - Initialization

  init(store: ClipboardStore, settingsService: SettingsService) {
    self.settingsService = settingsService
    let vm = ClipboardPanelViewModel(store: store, settingsService: settingsService)
    self.viewModel = vm

    let styleMask: NSWindow.StyleMask = [.borderless, .nonactivatingPanel]
    let panel = NonactivatingPanel(
      contentRect: NSRect(origin: .zero, size: Self.panelSize),
      styleMask: styleMask,
      backing: .buffered,
      defer: false
    )
    panel.isReleasedWhenClosed = false
    panel.level = .floating
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = true
    panel.isMovableByWindowBackground = false
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    panel.hidesOnDeactivate = false
    self.panel = panel

    let rootView = ClipboardPanelView(viewModel: vm) { [weak self] item in
      self?.pasteAndClose(item: item)
    }
    panel.contentView = PanelHostingView(rootView: rootView)

    setupObservers()
  }

  // MARK: - 显隐

  /// 在鼠标附近呼出/关闭面板
  func toggle() {
    if panel.isVisible {
      hide()
    } else {
      show()
    }
  }

  func show() {
    guard !panel.isVisible else { return }

    viewModel.reload()
    positionNearMouse()
    panel.alphaValue = 0
    panel.makeKeyAndOrderFront(nil)
    panel.alphaValue = 1

    installKeyMonitor()
    onVisibilityChange?(true)
    Logger.debug("剪切板面板已呼出", module: "Clipboard")
  }

  func hide() {
    guard panel.isVisible else { return }
    panel.orderOut(nil)
    removeKeyMonitor()
    onVisibilityChange?(false)
    Logger.debug("剪切板面板已关闭", module: "Clipboard")
  }

  /// 监听器新条目 → 视图模型置顶（面板打开时的实时更新）
  func prepend(item: ClipboardItem) {
    viewModel.prepend(item: item)
  }

  /// 清空历史后刷新列表
  func reloadAfterClear() {
    viewModel.reload()
  }

  /// 选中条目：写回剪贴板 + 自动模拟 ⌘V + 置顶 + 关闭面板
  func pasteAndClose(item: ClipboardItem) {
    viewModel.bumpToTop(item: item)   // 点击的第 N 条跑到排列第一（下次呼出生效）
    hide()
    ClipboardPasteService.paste(item: item)
  }

  // MARK: - Private

  /// 定位到鼠标附近并夹紧到屏幕可视范围
  private func positionNearMouse() {
    let mouse = NSEvent.mouseLocation
    let size = Self.panelSize

    guard let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) })
      ?? NSScreen.main else { return }
    let visible = screen.visibleFrame

    var originX = mouse.x - size.width / 2
    var originY = mouse.y - 40 - size.height / 3
    originX = min(max(originX, visible.minX + 8), visible.maxX - size.width - 8)
    originY = min(max(originY, visible.minY + 8), visible.maxY - size.height - 8)

    panel.setFrame(NSRect(origin: NSPoint(x: originX, y: originY), size: size), display: false)
  }

  private func setupObservers() {
    // 失焦自动关闭（点击其他应用时收起）
    resignObserver = NotificationCenter.default.addObserver(
      forName: NSWindow.didResignKeyNotification,
      object: panel,
      queue: .main
    ) { [weak self] _ in
      self?.hide()
    }
  }

  // MARK: - 键盘导航（仅面板可见期间挂载）

  private func installKeyMonitor() {
    removeKeyMonitor()
    keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
      guard let self, self.panel.isVisible else { return event }

      switch event.keyCode {
      case 53: // Esc
        self.hide()
        return nil
      case 125: // ↓
        self.viewModel.moveSelection(forward: true)
        return nil
      case 126: // ↑
        self.viewModel.moveSelection(forward: false)
        return nil
      case 36: // ↩
        if let item = self.viewModel.activeItem {
          self.pasteAndClose(item: item)
          return nil
        }
      default:
        break
      }
      return event
    }
  }

  private func removeKeyMonitor() {
    if let monitor = keyMonitor {
      NSEvent.removeMonitor(monitor)
      keyMonitor = nil
    }
  }

  deinit {
    removeKeyMonitor()
    if let observer = resignObserver {
      NotificationCenter.default.removeObserver(observer)
    }
  }
}
