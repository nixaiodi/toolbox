// Copyright 2026 Toolbox. All rights reserved.
//
// ClipboardCoordinator.swift
// 剪贴板（晾衣绳版）模块组合根与生命周期总控
//
// 生命周期铁律：
// - 开启态：按需创建 Store / Monitor / Hotkey / PanelController。
// - 关闭或暂停态：stop() 停掉定时器、注销热键、关闭面板与悬浮窗、释放缓存，
//   AppDelegate 同时将本协调器置 nil，确保后台零驻留、零进程唤醒。

import AppKit
import Combine
import Foundation

final class ClipboardCoordinator {

  private let settingsService: SettingsService
  private let store: ClipboardStore
  private let monitor: ClipboardMonitor
  private let hotkeyManager = ClipboardHotkeyManager()
  private let panelController: ClotheslinePanelController

  private var cancellables = Set<AnyCancellable>()
  private var started = false

  init(settingsService: SettingsService) {
    self.settingsService = settingsService
    self.store = ClipboardStore(maxItems: settingsService.clipboardMaxItems)
    self.monitor = ClipboardMonitor(settingsService: settingsService, store: store)
    self.panelController = ClotheslinePanelController(store: store)
  }

  deinit {
    stop()
  }

  func start() {
    guard !started else { return }
    started = true

    // 绑定设置面板回调
    ClipboardSettingsView.onOpenFolder = {
      let dir = ToolboxStorage.clipboardDirectory
      ToolboxStorage.ensureProtectedDirectory(dir)
      NSWorkspace.shared.open(dir)
    }
    ClipboardSettingsView.onClearHistory = { [weak self] in
      self?.store.clearAll(keepPinned: false)
    }

    // 启动低功耗监测
    monitor.start()

    // 注册呼出热键（按快捷键即时核对一次剪贴板后再展开）
    hotkeyManager.onTrigger = { [weak self] in
      guard let self, !self.settingsService.isPaused, !self.settingsService.isCleaningModeActive else { return }
      self.monitor.checkNow()
      self.panelController.toggle()
    }
    registerConfiguredHotkey()

    // 绑定设置变化：分类开关 / 容量上限 / 热键变更
    Publishers.CombineLatest3(
      settingsService.$enableClipboardText,
      settingsService.$enableClipboardLinks,
      settingsService.$enableClipboardImages
    )
    .dropFirst()
    .receive(on: DispatchQueue.main)
    .sink { [weak self] _ in
      self?.monitor.refreshPolicy()
    }
    .store(in: &cancellables)

    settingsService.$clipboardMaxItems
      .dropFirst()
      .removeDuplicates()
      .receive(on: DispatchQueue.main)
      .sink { [weak self] limit in
        self?.store.maxItems = limit
      }
      .store(in: &cancellables)

    Publishers.CombineLatest(
      settingsService.$clipboardHotkeyKeyCode,
      settingsService.$clipboardHotkeyModifiers
    )
    .dropFirst()
    .receive(on: DispatchQueue.main)
    .sink { [weak self] _, _ in
      self?.registerConfiguredHotkey()
    }
    .store(in: &cancellables)

    Logger.info("剪贴板（晾衣绳）模块已启动", module: "Clipboard")
  }

  func stop() {
    guard started else { return }
    started = false
    cancellables.removeAll()
    hotkeyManager.unregister()
    monitor.stop()
    panelController.teardown()
    ClipboardHeldManager.shared.closeAll()
    store.flushSync()

    ClipboardSettingsView.onOpenFolder = nil
    ClipboardSettingsView.onClearHistory = nil
    Logger.info("剪贴板（晾衣绳）模块已彻底关闭与释放", module: "Clipboard")
  }

  func flushSync() {
    store.flushSync()
  }

  private func registerConfiguredHotkey() {
    let combo = HotkeyCombo(
      keyCode: UInt32(settingsService.clipboardHotkeyKeyCode),
      modifiers: UInt32(settingsService.clipboardHotkeyModifiers)
    )
    if !hotkeyManager.register(combo: combo) {
      // 若默认组合（如 ⌥V）被其他应用占用，回退 ⌃⌥V 尝试保底
      let fallback = HotkeyCombo(keyCode: combo.keyCode, modifiers: HotkeyCombo.control | HotkeyCombo.option)
      if fallback != combo {
        _ = hotkeyManager.register(combo: fallback)
      }
    }
  }
}
