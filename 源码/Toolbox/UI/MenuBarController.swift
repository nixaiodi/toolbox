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

/// 菜单栏控制器（ViewModel 角色）
class MenuBarController: NSObject, ObservableObject, NSMenuDelegate, NSPopoverDelegate {

  // MARK: - Private Properties

  private var statusItem: NSStatusItem!
  private var statusBarMetricsController: StatusBarMetricsController?
  private var popover: NSPopover!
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
    NotificationCenter.default.post(
      name: PopoverTab.selectTabNotification,
      object: nil,
      userInfo: ["tab": PopoverTab.monitor.rawValue]
    )
    if !popover.isShown {
      showPopover()
    } else {
      SystemMetricsService.shared.setPopoverShown(true)
      SystemMetricsService.shared.setMonitorTabSelected(true)
    }
  }

  // MARK: - Public Methods

  /// 切换 Popover 显示状态
  func togglePopover() {
    if popover.isShown {
      popover.performClose(nil)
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
        if active, self.popover.isShown {
          self.popover.performClose(nil)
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

    updateMenuBarAppearance()
  }

  /// 状态栏图标点击事件
  @objc private func statusItemClicked() {
    guard let event = NSApp.currentEvent else { return }

    if event.type == .rightMouseUp {
      // 右键：显示右键菜单
      showContextMenu()
    } else {
      // 左键：切换 Popover
      togglePopover()
    }
  }

  // MARK: - Private Methods - Popover

  /// 设置 Popover
  private func setupPopover() {
    popover = NSPopover()
    // 高度由 SwiftUI 内容自适应（sizingOptions=.preferredContentSize，macOS 13+）：
    // 面板内容增删卡片时自动调整高度，不再被固定值裁切底部。
    let hostingController = NSHostingController(
      rootView: PopoverView(
        accessibilityService: accessibilityService,
        settingsService: settingsService
      )
    )
    hostingController.sizingOptions = .preferredContentSize
    popover.contentViewController = hostingController
    popover.contentSize = NSSize(width: 360, height: hostingController.view.fittingSize.height)
    popover.behavior = .transient  // 点击外部自动关闭
    popover.delegate = self
  }

  /// 显示 Popover
  private func showPopover() {
    guard let button = statusItem.button else { return }
    popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    NSApp.activate(ignoringOtherApps: true)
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
    statusItem.menu = menu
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
  
  // MARK: - NSPopoverDelegate

  func popoverDidShow(_ notification: Notification) {
    SystemMetricsService.shared.setPopoverShown(true)
    Logger.info("Popover shown", module: "MenuBar")
  }

  func popoverWillClose(_ notification: Notification) {
    HelpTooltipPanel.shared.hideAll()
    SystemMetricsService.shared.setPopoverShown(false)
  }

  func popoverDidClose(_ notification: Notification) {
    HelpTooltipPanel.shared.hideAll()
    SystemMetricsService.shared.setPopoverShown(false)
    Logger.info("Popover closed", module: "MenuBar")
  }
}
