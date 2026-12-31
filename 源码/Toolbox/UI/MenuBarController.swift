// Copyright 2026 Toolbox. All rights reserved.
//
// MenuBarController.swift
// 工具箱 菜单栏图标 + NSPopover 控制器
//
// 负责：
// 1. 创建和管理菜单栏状态栏图标（SF Symbol command.square）
// 2. 左键点击弹出 NSPopover 面板
// 3. 右键菜单：暂停功能、开机自启、关于、退出
// 4. 充当 ViewModel 角色，持有 Services 引用，驱动 SwiftUI View 刷新

import SwiftUI
import AppKit
import Combine

/// 透明液态玻璃菜单栏面板（替代 NSPopover 实底壳，释放 macOS 27 真折射光学玻璃）
private final class MenuBarGlassPanel: NSPanel {
  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { false }
}

/// 菜单栏控制器（ViewModel 角色）
class MenuBarController: NSObject, ObservableObject, NSMenuDelegate {

  /// 外部流程（如进入录屏选择/框选阶段）请求收起菜单栏功能页
  static let requestCloseNotification = Notification.Name("com.toolbox.menubar.requestClose")

  // MARK: - Private Properties

  private var statusItem: NSStatusItem!
  private var statusBarMetricsController: StatusBarMetricsController?
  private var glassPanel: MenuBarGlassPanel?
  private var hostingController: NSHostingController<PopoverView>?
  private var rootGlassView: NSView?
  private var isPanelShown = false
  private var isResizingPanel = false
  private var resizeScheduled = false
  private var lastGlobalDismissAt: TimeInterval = 0
  private var currentTab: PopoverTab = .monitor
  private var globalDismissMonitor: Any?
  private var localDismissMonitor: Any?
  private var anchoredTopRight: CGPoint?
  private var accessibilityService: AccessibilityService
  private var settingsService: SettingsService
  private var cancellables = Set<AnyCancellable>()

  // MARK: - Initialization

  /// 创建菜单栏控制器
  /// - Parameters:
  ///   - accessibilityService: 辅助功能权限服务
  ///   - settingsService: 用户设置服务
  init(accessibilityService: AccessibilityService, settingsService: SettingsService) {
    self.accessibilityService = accessibilityService
    self.settingsService = settingsService
    self.currentTab = PopoverTab.normalizedOrder(settingsService.popoverTabOrder).first ?? .monitor
    super.init()

    setupStatusItem()
    setupPopover()
    setupStatusBarMetrics()
  }

  private func setupStatusBarMetrics() {
    let controller = StatusBarMetricsController(
      metricsService: SystemMetricsService.shared,
      settingsService: settingsService
    )
    controller.onImageUpdated = { [weak self] image, length in
      guard let self, let button = self.statusItem.button else { return }
      button.image = image
      self.statusItem.length = length
    }
    self.statusBarMetricsController = controller
    controller.refreshDisplay()
  }

  /// 打开 Popover 并直接切换到「监控」Tab
  func openMonitorTab() {
    selectTab(.monitor)
    if !isPanelShown {
      showPopover()
    } else {
      SystemMetricsService.shared.setPopoverShown(true)
      SystemMetricsService.shared.setMonitorTabSelected(true)
    }
  }

  // MARK: - Public Methods

  /// 切换 Popover 显示状态
  func togglePopover() {
    if isPanelShown {
      closePanel()
    } else if CFAbsoluteTimeGetCurrent() - lastGlobalDismissAt < 0.25 {
      // 兜底：若同一次点击的 mouseDown 已被 globalDismissMonitor 收起，则吞掉紧随其后的 mouseUp 复弹
      return
    } else {
      showPopover()
    }
  }

  /// 显示关于面板
  func showAboutPanel() {
    NSApp.activate(ignoringOtherApps: true)
    let version = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "未知版本"
    NSApp.orderFrontStandardAboutPanel(
      options: [
            .applicationName: "工具箱",
        .applicationVersion: version,
      ]
    )
  }

  /// 退出应用
  func quitApp() {
    NSApp.terminate(nil)
  }

  // MARK: - Private Methods - Status Item

  /// 设置菜单栏状态栏图标
  private func setupStatusItem() {
    statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)

    if let button = statusItem.button {
      // 只设模板图标 + 尺寸，颜色/失活/激活全部交给系统
      // 尺寸烘焙进 SymbolConfiguration：只改 image.size 会在重绘时弹回基线
      button.image = makeMenuBarIcon()
      button.action = #selector(statusItemClicked)
      button.target = self
      button.sendAction(on: [.leftMouseUp, .rightMouseUp])
    }

    // 监听 isPaused 变化，更新图标外观
    settingsService.$isPaused
      .receive(on: DispatchQueue.main)
      .sink { [weak self] _ in
        self?.updateMenuBarAppearance()
      }
      .store(in: &cancellables)

    // 监听清理模式锁定状态，更新图标外观（F2）；锁定生效时自动收起面板（李工 2026-08-22 反馈），
    // 屏幕提示交由清理模式 HUD 呈现，面板继续展开会显得杂乱
    settingsService.$isCleaningModeActive
      .receive(on: DispatchQueue.main)
      .sink { [weak self] active in
        guard let self = self else { return }
        if active, self.isPanelShown {
          self.closePanel()
        }
        self.updateMenuBarAppearance()
      }
      .store(in: &cancellables)

    // 外接屏息屏状态现改为在菜单栏右侧用「｜」追加方案 A 显示器断开图标，不再把图标染黑。
    ExternalDisplaySleepController.shared.$sleepingMode
      .receive(on: DispatchQueue.main)
      .sink { [weak self] _ in
        self?.updateMenuBarAppearance()
      }
      .store(in: &cancellables)

    // 外部业务（如录屏进入选择显示器 / 窗口 / 区域框选）请求收起功能页；
    // 主线程触发时同步关闭，彻底消除任何 1 帧叠影
    NotificationCenter.default.publisher(for: Self.requestCloseNotification)
      .sink { [weak self] _ in
        if Thread.isMainThread {
          self?.closePanel()
        } else {
          DispatchQueue.main.async { [weak self] in
            self?.closePanel()
          }
        }
      }
      .store(in: &cancellables)

    updateMenuBarAppearance()
  }

  /// 状态栏图标点击事件
  @objc private func statusItemClicked() {
    guard let event = NSApp.currentEvent else { return }

    if event.type == .rightMouseUp {
      // 右键：直接 popUp 弹菜单，避免首次不弹或残留 menu 劫持下次左键
      showContextMenu()
    } else {
      // 左键：切换 Popover
      togglePopover()
    }
  }

  // MARK: - Private Methods - Popover

  private func makePopoverView(selectedTab: PopoverTab) -> PopoverView {
    PopoverView(
      accessibilityService: accessibilityService,
      settingsService: settingsService,
      selectedTab: selectedTab,
      onSelectTab: { [weak self] newTab in
        self?.selectTab(newTab)
      },
      onLayoutChanged: { [weak self] in
        self?.schedulePanelLayoutSync()
      }
    )
  }

  /// 同步切换 Tab 并于同一无动画事务内完成高度测量与窗口调整（彻底消除跨帧跳闪）
  private func selectTab(_ newTab: PopoverTab) {
    guard currentTab != newTab else { return }
    currentTab = newTab
    guard let hc = hostingController else { return }
    resizeScheduled = false
    isResizingPanel = true

    NSAnimationContext.beginGrouping()
    NSAnimationContext.current.duration = 0
    NSAnimationContext.current.allowsImplicitAnimation = false
    CATransaction.begin()
    CATransaction.setDisableActions(true)

    hc.rootView = makePopoverView(selectedTab: newTab)
    hc.view.layoutSubtreeIfNeeded()

    if isPanelShown, let panel = glassPanel, let anchor = anchoredTopRight {
      let screen = panel.screen ?? NSScreen.main ?? NSScreen.screens.first
      let fitH = measuredPanelHeight(for: screen)
      if abs(panel.frame.height - fitH) > 0.5 {
        panel.setFrame(
          NSRect(x: anchor.x, y: anchor.y - fitH, width: 360, height: fitH),
          display: false,
          animate: false
        )
        hc.view.layoutSubtreeIfNeeded()
      }
    }

    CATransaction.commit()
    NSAnimationContext.endGrouping()
    isResizingPanel = false
  }

  /// 设置透明液态玻璃下拉面板（AppKit 根层真玻璃 + 禁用 SwiftUI 自动改窗，杜绝 macOS 27 DesignLibrary 栈溢出）
  private func setupPopover() {
    let hc = NSHostingController(rootView: makePopoverView(selectedTab: currentTab))
    hc.sizingOptions = []
    hc.view.wantsLayer = true
    hc.view.layer?.backgroundColor = NSColor.clear.cgColor
    hc.view.translatesAutoresizingMaskIntoConstraints = false
    self.hostingController = hc

    let root = NSView(frame: NSRect(x: 0, y: 0, width: 360, height: 480))
    root.wantsLayer = true
    root.layer?.backgroundColor = NSColor.clear.cgColor
    let installed = MainActor.assumeIsolated {
      ToolboxGlass.installGlass(
        in: root,
        cornerRadius: 20,
        style: .clear,
        tint: ToolboxGlassTheme.panelTint
      )
    }
    let host = installed.contentHost
    host.addSubview(hc.view)
    // 四边铺满 host；panel 与 PopoverView 自然高度精确同高，彻底消除通天拉长、居中跳闪与顶部裁切
    NSLayoutConstraint.activate([
      hc.view.leadingAnchor.constraint(equalTo: host.leadingAnchor),
      hc.view.trailingAnchor.constraint(equalTo: host.trailingAnchor),
      hc.view.topAnchor.constraint(equalTo: host.topAnchor),
      hc.view.bottomAnchor.constraint(equalTo: host.bottomAnchor),
    ])
    self.rootGlassView = root

    let panel = MenuBarGlassPanel(
      contentRect: NSRect(x: 0, y: 0, width: 360, height: 480),
      styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered,
      defer: false
    )
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = true
    panel.level = .statusBar
    panel.isMovable = false
    panel.isReleasedWhenClosed = false
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
    panel.contentView = root
    self.glassPanel = panel
  }

  /// 显示液态玻璃面板（仅在打开期临时挂外部点击与 Esc 监听，关闭即移除）
  private func showPopover() {
    guard let button = statusItem.button, let panel = glassPanel else { return }
    let btnFrameOnScreen = button.window?.convertToScreen(button.convert(button.bounds, to: nil)) ?? .zero
    let screen = NSScreen.screens.first(where: { $0.frame.intersects(btnFrameOnScreen) })
      ?? button.window?.screen
      ?? NSScreen.main
      ?? NSScreen.screens.first

    let panelSize = NSSize(width: 360, height: measuredPanelHeight(for: screen))
    let screenFrame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    let idealX = btnFrameOnScreen.midX - panelSize.width * 0.5
    let clampedX = max(screenFrame.minX + 8, min(idealX, screenFrame.maxX - panelSize.width - 8))
    let topY = (btnFrameOnScreen.height > 0 ? btnFrameOnScreen.minY - 6 : screenFrame.maxY - 6)
    let clampedTopY = min(screenFrame.maxY - 4, topY)
    anchoredTopRight = CGPoint(x: clampedX, y: clampedTopY)

    panel.setFrame(NSRect(x: clampedX, y: clampedTopY - panelSize.height, width: panelSize.width, height: panelSize.height), display: false)
    WindowBackingScale.apply(panel, for: screen)
    panel.alphaValue = 0
    panel.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
    NSAnimationContext.runAnimationGroup { ctx in
      ctx.duration = 0.14
      panel.animator().alphaValue = 1
    }

    isPanelShown = true
    installDismissMonitors()
    accessibilityService.refreshPermissionsNow()
    SystemMetricsService.shared.setPopoverShown(true)
    Logger.info("Popover shown (height=\(Int(panelSize.height)))", module: "MenuBar")
  }

  private func closePanel() {
    guard isPanelShown || (glassPanel?.isVisible == true) else { return }
    removeDismissMonitors()
    HotkeyRecordingHelper.cancelAllRecording()
    resizeScheduled = false
    isPanelShown = false
    MainActor.assumeIsolated {
      HelpTooltipPanel.shared.hideAll()
    }
    SystemMetricsService.shared.setPopoverShown(false)
    glassPanel?.orderOut(nil)
    Logger.info("Popover closed", module: "MenuBar")
  }

  /// 计算并硬钳制面板自然高度（绝不传无限高，绝不会拉成通天长条）
  private func measuredPanelHeight(for screen: NSScreen?) -> CGFloat {
    guard let hc = hostingController else { return 520 }
    hc.view.layoutSubtreeIfNeeded()
    let fitSize = hc.sizeThatFits(in: CGSize(width: 360, height: 900))
    let screenFrame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    let maxAllowed = max(240, screenFrame.height - 24)
    guard fitSize.height.isFinite, fitSize.height > 100 else { return min(maxAllowed, 520) }
    return min(maxAllowed, max(240, ceil(fitSize.height)))
  }

  /// 开关折叠/权限变化后合并单次同步窗口高度（锁顶边 + 禁用隐式动画 + 重入保护）
  private func schedulePanelLayoutSync() {
    guard !resizeScheduled else { return }
    resizeScheduled = true
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.resizeScheduled = false
      self.applyPendingPanelResize()
    }
  }

  private func applyPendingPanelResize() {
    guard isPanelShown,
          !isResizingPanel,
          let panel = glassPanel,
          let anchor = anchoredTopRight else { return }
    let screen = panel.screen ?? NSScreen.main ?? NSScreen.screens.first
    let fitH = measuredPanelHeight(for: screen)
    guard abs(panel.frame.height - fitH) > 0.5 else { return }
    isResizingPanel = true
    NSAnimationContext.beginGrouping()
    NSAnimationContext.current.duration = 0
    NSAnimationContext.current.allowsImplicitAnimation = false
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    panel.setFrame(NSRect(x: anchor.x, y: anchor.y - fitH, width: 360, height: fitH), display: false, animate: false)
    hostingController?.view.layoutSubtreeIfNeeded()
    CATransaction.commit()
    NSAnimationContext.endGrouping()
    isResizingPanel = false
  }

  private func isMouseInsideStatusItem() -> Bool {
    guard let button = statusItem.button, let btnWindow = button.window else { return false }
    let screenRect = btnWindow.convertToScreen(button.convert(button.bounds, to: nil))
    return screenRect.insetBy(dx: -2, dy: -2).contains(NSEvent.mouseLocation)
  }

  private func installDismissMonitors() {
    removeDismissMonitors()
    globalDismissMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
      guard let self, self.isPanelShown else { return }
      // 点击状态栏图标本体时由 statusItemClicked 的 mouseUp 统一 toggle 收起，避免 mouseDown 先关、mouseUp 复弹
      if self.isMouseInsideStatusItem() {
        return
      }
      self.lastGlobalDismissAt = CFAbsoluteTimeGetCurrent()
      self.closePanel()
    }
    localDismissMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
      guard let self, self.isPanelShown else { return event }
      if event.type == .keyDown && event.keyCode == 53 && !HotkeyRecordingHelper.isRecording {
        self.closePanel()
        return nil
      }
      if event.type == .leftMouseDown || event.type == .rightMouseDown {
        if event.window === self.glassPanel || event.window === self.statusItem.button?.window || self.isMouseInsideStatusItem() {
          return event
        }
        // 允许提示气泡窗口内部交互，不误关面板
        if event.window?.level == .popUpMenu || event.window?.level == .floating {
          return event
        }
        self.closePanel()
      }
      return event
    }
  }

  private func removeDismissMonitors() {
    if let gm = globalDismissMonitor {
      NSEvent.removeMonitor(gm)
      globalDismissMonitor = nil
    }
    if let lm = localDismissMonitor {
      NSEvent.removeMonitor(lm)
      localDismissMonitor = nil
    }
  }

  // MARK: - Private Methods - Context Menu

  /// 构造指向截图模块的菜单项（target = 模块自身，@objc 入口已在模块内暴露）
  private func screenshotMenuItem(_ title: String, action: Selector, module: ScreenshotModule) -> NSMenuItem {
    let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
    item.target = module
    return item
  }

  /// 显示右键菜单
  private func showContextMenu() {
    let menu = NSMenu()

    let pauseTitle = settingsService.isPaused ? "恢复功能" : "暂停功能"
    let pauseItem = NSMenuItem(
      title: pauseTitle,
      action: #selector(togglePause),
      keyEquivalent: ""
    )
    pauseItem.target = self
    menu.addItem(pauseItem)

    // 外接屏息屏（DISPLAY-1）：无外接屏时不出现在菜单里
    let displayController = ExternalDisplaySleepController.shared
    if displayController.hasExternalDisplay || displayController.isSleeping {
      let displayItem = NSMenuItem(
        title: displayController.menuTitle,
        action: #selector(toggleExternalDisplay),
        keyEquivalent: ""
      )
      displayItem.target = self
      displayItem.isEnabled = displayController.canToggle || displayController.isSleeping
      menu.addItem(displayItem)
    }

    // 清理模式（F2）：锁定期间键盘不可用，此项是鼠标逃生通道
    let cleaningTitle = settingsService.isCleaningModeActive ? "解除清理模式（键盘已锁定）" : "清理模式（锁定键盘）"
    let cleaningItem = NSMenuItem(
      title: cleaningTitle,
      action: #selector(toggleCleaningMode),
      keyEquivalent: ""
    )
    cleaningItem.target = self
    menu.addItem(cleaningItem)

    // 截图 / 剪贴板：功能开启且未暂停时提供鼠标保底入口
    let hasShotEntry = settingsService.enableScreenshot && ScreenshotModule.active != nil
    let hasClipEntry = settingsService.enableClipboard && !settingsService.isPaused
    if hasShotEntry || hasClipEntry {
      menu.addItem(NSMenuItem.separator())
      if hasShotEntry, let screenshot = ScreenshotModule.active {
        menu.addItem(screenshotMenuItem("区域截图", action: #selector(ScreenshotModule.captureRegion), module: screenshot))
      }
      let recordTitle = MainActor.assumeIsolated {
        ScreenRecordingCoordinator.isActivelyRecording
          ? "停止录屏（\(ScreenRecordingCoordinator.currentElapsedFormatted)）"
          : "录屏…"
      }
      let recordItem = NSMenuItem(
        title: recordTitle,
        action: #selector(toggleScreenRecordingAction),
        keyEquivalent: ""
      )
      recordItem.target = self
      menu.addItem(recordItem)
      if hasClipEntry {
        let clipItem = NSMenuItem(
          title: "打开剪贴板",
          action: #selector(toggleClipboardPanelAction),
          keyEquivalent: ""
        )
        clipItem.target = self
        menu.addItem(clipItem)
      }
    }

    let monitorItem = NSMenuItem(
      title: "系统监控",
      action: #selector(openMonitorAction),
      keyEquivalent: ""
    )
    monitorItem.target = self
    menu.addItem(monitorItem)

    let uninstallItem = NSMenuItem(
      title: "卸载软件…",
      action: #selector(openUninstallerAction),
      keyEquivalent: ""
    )
    uninstallItem.target = self
    menu.addItem(uninstallItem)

    let diskItem = NSMenuItem(
      title: "磁盘分析…",
      action: #selector(openDiskAnalyzerAction),
      keyEquivalent: ""
    )
    diskItem.target = self
    menu.addItem(diskItem)

    let junkItem = NSMenuItem(
      title: "垃圾清理…",
      action: #selector(openJunkCleanerAction),
      keyEquivalent: ""
    )
    junkItem.target = self
    menu.addItem(junkItem)

    let appearanceMenuItem = NSMenuItem(title: "外观", action: nil, keyEquivalent: "")
    let appearanceSubmenu = NSMenu()
    let currentAppearance = ToolboxAppearanceMode.from(rawValue: settingsService.uiAppearanceMode)
    for mode in ToolboxAppearanceMode.allCases {
      let item = NSMenuItem(
        title: mode.title,
        action: #selector(selectAppearanceModeAction(_:)),
        keyEquivalent: ""
      )
      item.target = self
      item.representedObject = mode.rawValue
      item.state = (mode == currentAppearance) ? .on : .off
      appearanceSubmenu.addItem(item)
    }
    appearanceMenuItem.submenu = appearanceSubmenu
    menu.addItem(appearanceMenuItem)

    let autoLaunchTitle = AutoLaunchService.shared.isEnabled ? "取消开机自动启动" : "开机自动启动"
    let autoLaunchItem = NSMenuItem(
      title: autoLaunchTitle,
      action: #selector(toggleAutoLaunch),
      keyEquivalent: ""
    )
    autoLaunchItem.target = self
    menu.addItem(autoLaunchItem)

    // 如果有吸附的窗口，显示恢复选项
    let dockedCount = AppDelegate.dockedWindowCount
    if dockedCount > 0 {
      let restoreItem = NSMenuItem(
        title: "恢复所有吸附窗口（\(dockedCount)个）",
        action: #selector(restoreAllWindows),
        keyEquivalent: ""
      )
      restoreItem.target = self
      menu.addItem(restoreItem)
    }

    menu.addItem(NSMenuItem.separator())

    // B-5：诊断入口
    let openLogItem = NSMenuItem(
      title: "打开日志文件夹",
      action: #selector(openLogFolder),
      keyEquivalent: ""
    )
    openLogItem.target = self
    menu.addItem(openLogItem)

    let copyDiagItem = NSMenuItem(
      title: "复制诊断信息",
      action: #selector(copyDiagnostics),
      keyEquivalent: ""
    )
    copyDiagItem.target = self
    menu.addItem(copyDiagItem)

    menu.addItem(NSMenuItem.separator())

    let aboutItem = NSMenuItem(
      title: "关于",
      action: #selector(showAboutAction),
      keyEquivalent: ""
    )
    aboutItem.target = self
    menu.addItem(aboutItem)

    let quitItem = NSMenuItem(
      title: "退出",
      action: #selector(quitAction),
      keyEquivalent: ""
    )
    quitItem.target = self
    menu.addItem(quitItem)

    menu.delegate = self
    if let button = statusItem.button {
      menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 4), in: button)
    } else {
      statusItem.menu = menu
    }
  }

  // MARK: - NSMenuDelegate

  /// 菜单关闭后清除 statusItem.menu，恢复左键点击行为
  func menuDidClose(_ menu: NSMenu) {
    statusItem.menu = nil
  }

  // MARK: - B-5 诊断

  @objc private func openLogFolder() {
    let dir = FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library/Logs/Toolbox", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    NSWorkspace.shared.open(dir)
    Logger.info("Opened log folder via menu", module: "MenuBar")
  }

  @objc private func copyDiagnostics() {
    let version = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "未知"
    let build = (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "未知"
    let os = ProcessInfo.processInfo.operatingSystemVersionString
    let docked = AppDelegate.dockedWindowCount
    var lines: [String] = []
    lines.append("工具箱诊断信息")
    lines.append("版本：\(version)（\(build)）")
    lines.append("系统：\(os)")
    lines.append("权限：辅助功能=\(accessibilityService.isAccessibilityTrusted) 屏幕录制=\(accessibilityService.isScreenRecordingGranted)")
    lines.append("暂停=\(settingsService.isPaused) 翻转滚轮=\(settingsService.enableScrollWheelFlip) 吸附会话=\(docked)")
    // 最近日志尾部：不含完整窗口标题以外的用户内容仍可能在日志里，只取计数与级别摘要
    let logURL = FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library/Logs/Toolbox/debug.log")
    if let data = try? Data(contentsOf: logURL), let text = String(data: data, encoding: .utf8) {
      let tail = text.split(separator: "\n").suffix(20).joined(separator: "\n")
      lines.append("—— 最近日志（20 行）——")
      lines.append(tail)
    } else {
      lines.append("（无日志文件）")
    }
    let pb = NSPasteboard.general
    pb.clearContents()
    pb.setString(lines.joined(separator: "\n"), forType: .string)
    Logger.info("Diagnostics copied to pasteboard", module: "MenuBar")
    ToastHUD.show("诊断信息已复制到剪贴板")
  }

  @objc private func togglePause() {
    settingsService.isPaused.toggle()
    updateMenuBarAppearance()
    Logger.info(settingsService.isPaused ? "Feature paused" : "Feature resumed", module: "MenuBar")
  }

  /// 切换外接屏息屏/点亮（DISPLAY-1）
  @objc private func toggleExternalDisplay() {
    ExternalDisplaySleepController.shared.toggle()
    Logger.info("External display toggled via menu", module: "MenuBar")
  }

  @objc private func restoreAllWindows() {
    AppDelegate.restoreAllDockedWindows()
    Logger.info("All docked windows restored via menu", module: "MenuBar")
  }

  /// 切换清理模式锁定状态（F2）
  @objc private func toggleCleaningMode() {
    settingsService.isCleaningModeActive.toggle()
    Logger.info(settingsService.isCleaningModeActive ? "Cleaning mode engaged via menu" : "Cleaning mode dismissed via menu", module: "MenuBar")
  }

  /// 菜单栏右键「录屏…」/「停止录屏」入口（按需创建，平时零驻留）
  @objc private func toggleScreenRecordingAction() {
    MainActor.assumeIsolated {
      ScreenRecordingCoordinator.toggleFromMenuBar(settings: settingsService)
    }
  }

  /// 构造菜单栏图标：SF Symbol 画进固定 18×18 模板图。
  /// 直接把 SymbolConfiguration 的 NSImage 挂到 button.image 会按符号内在尺寸
  /// 把 squareLength button 从 22 撑到 27–29pt，外接屏 22pt 菜单栏会裁切——
  /// 表现为「点副屏才被吞」（主屏 38pt 装得下）。归一化后 button 恒为 22×22。
  private func makeMenuBarIcon() -> NSImage? {
    let symbol = NSImage(systemSymbolName: "command.square", accessibilityDescription: "工具箱")?
      .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 16, weight: .regular))
    guard let symbol else { return nil }
    let target = NSSize(width: 18, height: 18)
    let image = NSImage(size: target, flipped: false) { rect in
      symbol.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1.0)
      return true
    }
    image.isTemplate = true
    return image
  }

  /// 更新菜单栏图标外观（只改着色）：
  /// - 清理模式：强调色（既有行为）
  /// - 暂停：次级色（既有行为）
  /// - 平时（含手动关闭外接屏）：nil，交回系统默认（深色菜单栏下为白色；断开状态已由右侧「｜ 断开图标」清晰表达）
  private func updateMenuBarAppearance() {
    guard let button = statusItem.button else { return }
    if settingsService.isCleaningModeActive {
      button.contentTintColor = .controlAccentColor
    } else {
      button.contentTintColor = settingsService.isPaused ? .secondaryLabelColor : nil
    }
  }

  @objc private func toggleClipboardPanelAction() {
    AppDelegate.toggleClipboardPanel()
    Logger.info("Clipboard panel toggled via menu", module: "MenuBar")
  }

  @objc private func openMonitorAction() {
    openMonitorTab()
  }

  @objc private func openUninstallerAction() {
    AppUninstallerWindowController.shared.show()
  }

  @objc private func openDiskAnalyzerAction() {
    DiskAnalyzerWindowController.shared.show()
  }

  @objc private func openJunkCleanerAction() {
    JunkCleanerWindowController.shared.show()
  }

  @objc private func selectAppearanceModeAction(_ sender: NSMenuItem) {
    guard let raw = sender.representedObject as? String else { return }
    settingsService.uiAppearanceMode = ToolboxAppearanceMode.from(rawValue: raw).rawValue
  }

  @objc private func toggleAutoLaunch() {
    let newValue = !AutoLaunchService.shared.isEnabled
    settingsService.autoLaunch = newValue
  }

  @objc private func showAboutAction() {
    showAboutPanel()
  }

  @objc private func quitAction() {
    quitApp()
  }
  
  deinit {
    removeDismissMonitors()
  }
}
