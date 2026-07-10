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

/// 菜单栏控制器（ViewModel 角色）
class MenuBarController: NSObject, ObservableObject, NSMenuDelegate, NSPopoverDelegate {

  // MARK: - Private Properties

  private var statusItem: NSStatusItem!
  private var popover: NSPopover!
  private var accessibilityService: AccessibilityService
  private var settingsService: SettingsService
  private var audioVolumeService: AudioVolumeService

  // MARK: - Initialization

  /// 创建菜单栏控制器
  /// - Parameters:
  ///   - accessibilityService: 辅助功能权限服务
  ///   - settingsService: 用户设置服务
  ///   - audioVolumeService: 音量控制服务
  init(accessibilityService: AccessibilityService, settingsService: SettingsService, audioVolumeService: AudioVolumeService) {
    self.accessibilityService = accessibilityService
    self.settingsService = settingsService
    self.audioVolumeService = audioVolumeService
    super.init()

    setupStatusItem()
    setupPopover()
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
    let version = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.9.3"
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
      button.image = NSImage(
        systemSymbolName: "command.square",
        accessibilityDescription: "工具箱"
      )
      button.image?.size = NSSize(width: 18, height: 18)
      button.action = #selector(statusItemClicked)
      button.target = self
      button.sendAction(on: [.leftMouseUp, .rightMouseUp])
    }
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
    popover.contentSize = NSSize(width: 340, height: 400)
    popover.behavior = .transient  // 点击外部自动关闭
    popover.contentViewController = NSHostingController(
      rootView: PopoverView(
        accessibilityService: accessibilityService,
        settingsService: settingsService,
        audioVolumeService: audioVolumeService
      )
    )
    popover.delegate = self
  }

  /// 显示 Popover
  private func showPopover() {
    guard let button = statusItem.button else { return }
    popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    NSApp.activate(ignoringOtherApps: true)
  }

  // MARK: - Private Methods - Context Menu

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

    let autoLaunchTitle = AutoLaunchService.shared.isEnabled ? "取消开机自动启动" : "开机自动启动"
    let autoLaunchItem = NSMenuItem(
      title: autoLaunchTitle,
      action: #selector(toggleAutoLaunch),
      keyEquivalent: ""
    )
    autoLaunchItem.target = self
    menu.addItem(autoLaunchItem)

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

  @objc private func togglePause() {
    settingsService.isPaused.toggle()
    Logger.info(settingsService.isPaused ? "Feature paused" : "Feature resumed", module: "MenuBar")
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

  /// Popover 显示时按需激活音频模块（系统音量监听 + 应用音量枚举 + 可能的 Process Tap）。
  /// 由 AppKit 可靠触发，替代 SwiftUI 在 NSHostingController 下不可靠的 onAppear。
  func popoverDidShow(_ notification: Notification) {
    audioVolumeService.activateAppDetection()
  }

  /// Popover 关闭后延迟停止音频模块：拆除所有 Process Tap、停检测与系统音量监听，
  /// 使菜单栏录制指示点在宽限期内消失（仅关闭面板时有活动，未打开面板时为零）。
  func popoverDidClose(_ notification: Notification) {
    audioVolumeService.scheduleDeactivateAppDetection()
  }
}
