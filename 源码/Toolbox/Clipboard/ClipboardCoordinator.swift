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
    if Thread.isMainThread {
      stop()
    }
  }

  func start() {
    guard !started else { return }
    started = true

    store.onItemsRemoved = { removedIDs in
      for id in removedIDs {
        ClipboardHeldManager.shared.close(id: id)
      }
    }
    monitor.onWillPauseForSleep = { [weak self] in
      self?.store.flushSync()
    }

    ClipboardSettingsView.onOpenFolder = {
      let dir = ToolboxStorage.clipboardDirectory
      ToolboxStorage.ensureProtectedDirectory(dir)
      NSWorkspace.shared.open(dir)
    }
    ClipboardSettingsView.onClearHistory = { [weak self] in
      self?.store.clearAll(keepPinned: false)
    }
    ClipboardSettingsView.onApplyHotkey = { [weak self] combo in
      self?.applyHotkey(combo) ?? false
    }

    // 启动低功耗监测与按需定时清理
    monitor.start()
    RetentionCleanupCoordinator.shared.register(
      domain: "clipboard",
      period: settingsService.clipboardRetentionDays,
      runImmediatelyIfActive: true
    ) { [weak self] period in
      self?.store.pruneExpired(period: period)
    }

    // 注册呼出热键（录制热键期间抑制触发，按快捷键即时核对一次剪贴板后再展开）
    hotkeyManager.onTrigger = { [weak self] in
      guard let self, !HotkeyRecordingHelper.isRecording else { return }
      self.togglePanel()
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

    settingsService.$clipboardRetentionDays
      .dropFirst()
      .removeDuplicates()
      .receive(on: DispatchQueue.main)
      .sink { period in
        RetentionCleanupCoordinator.shared.updatePeriod(domain: "clipboard", period: period, forceRun: true)
      }
      .store(in: &cancellables)

    settingsService.$clipboardHotkey
      .dropFirst()
      .removeDuplicates()
      .receive(on: DispatchQueue.main)
      .sink { [weak self] _ in
        self?.registerConfiguredHotkey()
      }
      .store(in: &cancellables)

    Logger.info("剪贴板（晾衣绳）模块已启动", module: "Clipboard")
  }

  func stop() {
    guard started else { return }
    started = false
    cancellables.removeAll()
    RetentionCleanupCoordinator.shared.unregister(domain: "clipboard")
    hotkeyManager.unregister()
    monitor.onWillPauseForSleep = nil
    monitor.stop()
    panelController.teardown(flushPendingDeletes: true)
    store.onItemsRemoved = nil
    ClipboardHeldManager.shared.closeAll()
    store.flushSync()

    ClipboardSettingsView.onOpenFolder = nil
    ClipboardSettingsView.onClearHistory = nil
    ClipboardSettingsView.onApplyHotkey = nil
    Logger.info("剪贴板（晾衣绳）模块已彻底关闭与释放", module: "Clipboard")
  }

  func flushSync() {
    store.flushSync()
  }

  func togglePanel() {
    guard started,
          !settingsService.isPaused,
          !settingsService.isCleaningModeActive else { return }
    RetentionCleanupCoordinator.shared.triggerIfNeeded(domain: "clipboard")
    monitor.checkNow()
    panelController.toggle()
  }

  /// 试注册并原子更新热键（失败保留原热键并返回 false，绝不静默回退导致 UI 失真）
  @discardableResult
  func applyHotkey(_ combo: HotkeyCombo) -> Bool {
    guard hotkeyManager.register(combo: combo) else {
      return false
    }
    settingsService.clipboardHotkey = combo
    return true
  }

  private func registerConfiguredHotkey() {
    let combo = settingsService.clipboardHotkey
    if !hotkeyManager.register(combo: combo) {
      let fallback = HotkeyCombo(keyCode: combo.keyCode, modifiers: HotkeyCombo.control | HotkeyCombo.option)
      if fallback != combo, hotkeyManager.register(combo: fallback) {
        settingsService.clipboardHotkey = fallback
        Logger.warning("剪贴板热键 \(combo.displayFull) 被占用，已自动切换为 \(fallback.displayFull)", module: "Clipboard")
      }
    }
  }
}
