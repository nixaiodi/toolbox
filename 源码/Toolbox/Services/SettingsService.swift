// Copyright 2026 Toolbox. All rights reserved.
//
// SettingsService.swift
// 工具箱 用户设置持久化服务
//
// 管理用户设置项：enableCmdQ、enableCmdW、autoLaunch、isPaused、enableEdgeDock。
// 使用 UserDefaults 进行持久化，@Published 属性支持 SwiftUI 绑定。
// autoLaunch 的变更会同步到 AutoLaunchService。

import AppKit
import Foundation
import Combine

/// 用户设置服务
class SettingsService: ObservableObject {

  // MARK: - Published Properties

  /// 是否启用 Cmd+Q 退出应用（默认 true）
  @Published var enableCmdQ: Bool {
    didSet {
      UserDefaults.standard.set(enableCmdQ, forKey: AppSettings.enableCmdQ)
    }
  }

  /// 是否启用 Cmd+W 关闭窗口（默认 true）
  @Published var enableCmdW: Bool {
    didSet {
      UserDefaults.standard.set(enableCmdW, forKey: AppSettings.enableCmdW)
    }
  }

  private var isSyncingAutoLaunch = false

  /// 是否开机自启（以系统 SMAppService 状态为真源）
  @Published var autoLaunch: Bool {
    didSet {
      guard !isSyncingAutoLaunch else { return }
      UserDefaults.standard.set(autoLaunch, forKey: AppSettings.autoLaunch)
      let ok = AutoLaunchService.shared.setEnabled(autoLaunch)
      if !ok {
        let actual = AutoLaunchService.shared.isEnabled
        DispatchQueue.main.async { [weak self] in
          guard let self else { return }
          self.isSyncingAutoLaunch = true
          self.autoLaunch = actual
          UserDefaults.standard.set(actual, forKey: AppSettings.autoLaunch)
          self.isSyncingAutoLaunch = false
        }
        ToastHUD.show("开机自启设置失败，请在系统设置「登录项」中检查")
      }
    }
  }

  /// 是否暂停功能（默认 false）
  @Published var isPaused: Bool {
    didSet {
      UserDefaults.standard.set(isPaused, forKey: AppSettings.isPaused)
    }
  }

  /// 是否启用窗口吸附（默认 true）
  @Published var enableEdgeDock: Bool {
    didSet {
      UserDefaults.standard.set(enableEdgeDock, forKey: AppSettings.enableEdgeDock)
    }
  }

  /// 窗口吸附展示形式（"lineStrip" 侧边细线 / "floatingOrb" 悬浮球）
  @Published var edgeDockDisplayMode: String {
    didSet {
      UserDefaults.standard.set(edgeDockDisplayMode, forKey: AppSettings.edgeDockDisplayMode)
    }
  }

  /// 是否启用鼠标滚轮方向反转与平滑（默认 true，可通过面板底部开关实时切换）
  @Published var enableScrollWheelFlip: Bool {
    didSet {
      UserDefaults.standard.set(enableScrollWheelFlip, forKey: AppSettings.enableScrollWheelFlip)
    }
  }

  /// 是否启用访达增强（右键新建文件 / 右键及 ⌘X 剪切 / ⌘V 移动，默认 true）
  @Published var enableFinderEnhancement: Bool {
    didSet {
      UserDefaults.standard.set(enableFinderEnhancement, forKey: AppSettings.enableFinderEnhancement)
    }
  }

  // MARK: - 清理模式（F2）

  /// 清理模式：键盘锁定运行时状态。
  /// 刻意不持久化——锁定态必须随进程消失，防止意外退出后重启键盘仍被锁；
  /// 解锁唯一途径是长按 ⌘L 三秒（CleaningModeController），菜单栏右键可鼠标强制解锁。
  @Published var isCleaningModeActive: Bool = false

  /// 工具箱统一数据根目录（空字符串 = 默认路径；截图数据目录由此派生，F4-3）
  @Published var toolboxStorageRoot: String {
    didSet {
      UserDefaults.standard.set(toolboxStorageRoot, forKey: AppSettings.toolboxStorageRoot)
    }
  }

  // MARK: - 截图（F3）

  /// 截图功能开关（默认 true，随轻截图模块并入；关闭即注销截图热键）
  @Published var enableScreenshot: Bool {
    didSet {
      UserDefaults.standard.set(enableScreenshot, forKey: AppSettings.enableScreenshot)
    }
  }

  /// 截图保存目录自动清理周期（默认不清理）
  @Published var screenshotRetentionDays: RetentionCleanupPeriod {
    didSet {
      UserDefaults.standard.set(screenshotRetentionDays.rawValue, forKey: AppSettings.screenshotRetentionDays)
    }
  }

  // MARK: - 录屏（按需启动，平时零驻留）

  @Published var screenRecordContainer: String {
    didSet { UserDefaults.standard.set(screenRecordContainer, forKey: AppSettings.screenRecordContainer) }
  }
  @Published var screenRecordCodec: String {
    didSet { UserDefaults.standard.set(screenRecordCodec, forKey: AppSettings.screenRecordCodec) }
  }
  @Published var screenRecordFPS: Int {
    didSet { UserDefaults.standard.set(screenRecordFPS, forKey: AppSettings.screenRecordFPS) }
  }
  @Published var screenRecordQuality: String {
    didSet { UserDefaults.standard.set(screenRecordQuality, forKey: AppSettings.screenRecordQuality) }
  }
  @Published var screenRecordResolutionCap: String {
    didSet { UserDefaults.standard.set(screenRecordResolutionCap, forKey: AppSettings.screenRecordResolutionCap) }
  }
  @Published var screenRecordSystemAudio: Bool {
    didSet { UserDefaults.standard.set(screenRecordSystemAudio, forKey: AppSettings.screenRecordSystemAudio) }
  }
  @Published var screenRecordMicrophone: Bool {
    didSet { UserDefaults.standard.set(screenRecordMicrophone, forKey: AppSettings.screenRecordMicrophone) }
  }
  @Published var screenRecordShowsCursor: Bool {
    didSet { UserDefaults.standard.set(screenRecordShowsCursor, forKey: AppSettings.screenRecordShowsCursor) }
  }
  @Published var screenRecordExcludeSelf: Bool {
    didSet { UserDefaults.standard.set(screenRecordExcludeSelf, forKey: AppSettings.screenRecordExcludeSelf) }
  }
  @Published var screenRecordCountdown: Int {
    didSet { UserDefaults.standard.set(screenRecordCountdown, forKey: AppSettings.screenRecordCountdown) }
  }
  @Published var screenRecordShowPreview: Bool {
    didSet { UserDefaults.standard.set(screenRecordShowPreview, forKey: AppSettings.screenRecordShowPreview) }
  }
  @Published var screenRecordHideOtherApps: Bool {
    didSet { UserDefaults.standard.set(screenRecordHideOtherApps, forKey: AppSettings.screenRecordHideOtherApps) }
  }
  @Published var screenRecordOutputDir: String {
    didSet { UserDefaults.standard.set(screenRecordOutputDir, forKey: AppSettings.screenRecordOutputDir) }
  }
  @Published var screenRecordExcludedApps: [String] {
    didSet { UserDefaults.standard.set(screenRecordExcludedApps, forKey: AppSettings.screenRecordExcludedApps) }
  }
  /// 录屏停止热键（仅录制期监听，默认 ⌘1）
  @Published var screenRecordStopHotkey: HotkeyCombo {
    didSet {
      UserDefaults.standard.set(Int(screenRecordStopHotkey.keyCode), forKey: AppSettings.screenRecordStopKeyCode)
      UserDefaults.standard.set(Int(screenRecordStopHotkey.modifiers), forKey: AppSettings.screenRecordStopModifiers)
    }
  }
  /// 录屏暂停/继续热键（仅录制期监听，默认 ⌘2）
  @Published var screenRecordPauseHotkey: HotkeyCombo {
    didSet {
      UserDefaults.standard.set(Int(screenRecordPauseHotkey.keyCode), forKey: AppSettings.screenRecordPauseKeyCode)
      UserDefaults.standard.set(Int(screenRecordPauseHotkey.modifiers), forKey: AppSettings.screenRecordPauseModifiers)
    }
  }
  /// 录屏屏幕批注热键（仅录制期监听，默认 ⌃⌥D）
  @Published var screenRecordAnnotateHotkey: HotkeyCombo {
    didSet {
      UserDefaults.standard.set(Int(screenRecordAnnotateHotkey.keyCode), forKey: AppSettings.screenRecordAnnotateKeyCode)
      UserDefaults.standard.set(Int(screenRecordAnnotateHotkey.modifiers), forKey: AppSettings.screenRecordAnnotateModifiers)
    }
  }

  // MARK: - 外观主题（跟随系统 / 浅色 / 深色）

  /// 外观模式："system"（跟随系统）/ "light"（浅色）/ "dark"（深色）
  @Published var uiAppearanceMode: String {
    didSet {
      let normalized = ToolboxAppearanceMode.from(rawValue: uiAppearanceMode).rawValue
      if uiAppearanceMode != normalized {
        uiAppearanceMode = normalized
        return
      }
      UserDefaults.standard.set(normalized, forKey: AppSettings.uiAppearanceMode)
      ToolboxAppearance.apply(mode: ToolboxAppearanceMode.from(rawValue: normalized))
    }
  }

  /// Popover 顶部 Tab 自定义顺序（PopoverTab rawValue 数组）
  @Published var popoverTabOrder: [Int] {
    didSet {
      UserDefaults.standard.set(popoverTabOrder, forKey: AppSettings.popoverTabOrder)
    }
  }

  // MARK: - 剪贴板（晾衣绳版）

  /// 剪贴板总开关（默认 true；关闭即完全销毁监听、热键与面板，零驻留）
  @Published var enableClipboard: Bool {
    didSet {
      UserDefaults.standard.set(enableClipboard, forKey: AppSettings.enableClipboard)
    }
  }

  /// 是否收录文本（默认 true）
  @Published var enableClipboardText: Bool {
    didSet {
      UserDefaults.standard.set(enableClipboardText, forKey: AppSettings.enableClipboardText)
    }
  }

  /// 是否收录网页链接（默认 true）
  @Published var enableClipboardLinks: Bool {
    didSet {
      UserDefaults.standard.set(enableClipboardLinks, forKey: AppSettings.enableClipboardLinks)
    }
  }

  /// 是否收录图片（默认 true）
  @Published var enableClipboardImages: Bool {
    didSet {
      UserDefaults.standard.set(enableClipboardImages, forKey: AppSettings.enableClipboardImages)
    }
  }

  /// 保留上限（50 / 100 / 200，默认 200）
  @Published var clipboardMaxItems: Int {
    didSet {
      UserDefaults.standard.set(clipboardMaxItems, forKey: AppSettings.clipboardMaxItems)
    }
  }

  /// 剪贴板自动清理周期（默认不清理；到期后连同已 Pin 卡片一起清理）
  @Published var clipboardRetentionDays: RetentionCleanupPeriod {
    didSet {
      UserDefaults.standard.set(clipboardRetentionDays.rawValue, forKey: AppSettings.clipboardRetentionDays)
    }
  }

  /// 呼出热键（原子组合，避免键码与修饰键分步写入引发半更新瞬态）
  @Published var clipboardHotkey: HotkeyCombo {
    didSet {
      UserDefaults.standard.set(Int(clipboardHotkey.keyCode), forKey: AppSettings.clipboardHotkeyKeyCode)
      UserDefaults.standard.set(Int(clipboardHotkey.modifiers), forKey: AppSettings.clipboardHotkeyModifiers)
    }
  }

  // MARK: - 系统监控（3.0）

  /// 状态栏显示内存占用（默认 true）
  @Published var showMonitorMemory: Bool {
    didSet {
      UserDefaults.standard.set(showMonitorMemory, forKey: AppSettings.showMonitorMemory)
    }
  }

  /// 状态栏显示 CPU 占用（默认 false）
  @Published var showMonitorCPU: Bool {
    didSet {
      UserDefaults.standard.set(showMonitorCPU, forKey: AppSettings.showMonitorCPU)
    }
  }

  /// 状态栏显示磁盘占用（默认 false）
  @Published var showMonitorDisk: Bool {
    didSet {
      UserDefaults.standard.set(showMonitorDisk, forKey: AppSettings.showMonitorDisk)
    }
  }

  /// 状态栏显示实时网速（默认 false）
  @Published var showMonitorNetSpeed: Bool {
    didSet {
      UserDefaults.standard.set(showMonitorNetSpeed, forKey: AppSettings.showMonitorNetSpeed)
    }
  }

  /// 状态栏显示电脑最高温度（仅 Apple Silicon，默认 false）
  @Published var showMonitorTemperature: Bool {
    didSet {
      UserDefaults.standard.set(showMonitorTemperature, forKey: AppSettings.showMonitorTemperature)
    }
  }

  // MARK: - 调度中心关窗特效（实验）

  /// 是否在调度中心关闭/退出窗口时播放 Metal 特效（默认 true）
  @Published var enableMCCloseEffect: Bool {
    didSet {
      UserDefaults.standard.set(enableMCCloseEffect, forKey: AppSettings.enableMCCloseEffect)
    }
  }

  /// 调度中心关窗特效样式（默认 "random"）
  @Published var mcCloseEffectID: String {
    didSet {
      UserDefaults.standard.set(mcCloseEffectID, forKey: AppSettings.mcCloseEffectID)
    }
  }

  /// 调度中心关窗特效速度倍率（默认 1.4）
  @Published var mcCloseEffectSpeed: Double {
    didSet {
      UserDefaults.standard.set(mcCloseEffectSpeed, forKey: AppSettings.mcCloseEffectSpeed)
    }
  }

  // MARK: - Initialization

  init() {
    self.enableCmdQ = UserDefaults.standard.object(forKey: AppSettings.enableCmdQ) as? Bool ?? true
    self.enableCmdW = UserDefaults.standard.object(forKey: AppSettings.enableCmdW) as? Bool ?? true
    let actualAutoLaunch = AutoLaunchService.shared.isEnabled
    self.autoLaunch = actualAutoLaunch
    UserDefaults.standard.set(actualAutoLaunch, forKey: AppSettings.autoLaunch)
    self.isPaused = UserDefaults.standard.object(forKey: AppSettings.isPaused) as? Bool ?? false
    self.enableEdgeDock = UserDefaults.standard.object(forKey: AppSettings.enableEdgeDock) as? Bool ?? true
    let savedDockMode = UserDefaults.standard.string(forKey: AppSettings.edgeDockDisplayMode)
    self.edgeDockDisplayMode = EdgeDockDisplayMode.from(savedDockMode).rawValue
    self.enableScrollWheelFlip = UserDefaults.standard.object(forKey: AppSettings.enableScrollWheelFlip) as? Bool ?? true
    self.enableFinderEnhancement = UserDefaults.standard.object(forKey: AppSettings.enableFinderEnhancement) as? Bool ?? true
    if UserDefaults.standard.object(forKey: AppSettings.enableFinderEnhancement) == nil {
      UserDefaults.standard.set(true, forKey: AppSettings.enableFinderEnhancement)
    }
    self.toolboxStorageRoot = UserDefaults.standard.string(forKey: AppSettings.toolboxStorageRoot) ?? ""
    self.enableScreenshot = UserDefaults.standard.object(forKey: AppSettings.enableScreenshot) as? Bool ?? true
    let savedShotRetention = UserDefaults.standard.object(forKey: AppSettings.screenshotRetentionDays) as? Int
    self.screenshotRetentionDays = RetentionCleanupPeriod.from(rawDays: savedShotRetention)
    self.screenRecordContainer = UserDefaults.standard.string(forKey: AppSettings.screenRecordContainer) ?? RecordingContainer.mp4.rawValue
    self.screenRecordCodec = UserDefaults.standard.string(forKey: AppSettings.screenRecordCodec) ?? RecordingCodec.hevc.rawValue
    let savedFPS = UserDefaults.standard.object(forKey: AppSettings.screenRecordFPS) as? Int
    self.screenRecordFPS = savedFPS == 30 ? 30 : 60
    self.screenRecordQuality = UserDefaults.standard.string(forKey: AppSettings.screenRecordQuality) ?? RecordingQuality.medium.rawValue
    self.screenRecordResolutionCap = UserDefaults.standard.string(forKey: AppSettings.screenRecordResolutionCap) ?? ScreenRecordingPolicy.ResolutionCap.p1080.rawValue
    self.screenRecordSystemAudio = UserDefaults.standard.object(forKey: AppSettings.screenRecordSystemAudio) as? Bool ?? true
    self.screenRecordMicrophone = UserDefaults.standard.object(forKey: AppSettings.screenRecordMicrophone) as? Bool ?? true
    self.screenRecordShowsCursor = UserDefaults.standard.object(forKey: AppSettings.screenRecordShowsCursor) as? Bool ?? true
    self.screenRecordExcludeSelf = UserDefaults.standard.object(forKey: AppSettings.screenRecordExcludeSelf) as? Bool ?? true
    self.screenRecordCountdown = UserDefaults.standard.object(forKey: AppSettings.screenRecordCountdown) as? Int ?? 0
    self.screenRecordShowPreview = UserDefaults.standard.object(forKey: AppSettings.screenRecordShowPreview) as? Bool ?? true
    self.screenRecordHideOtherApps = UserDefaults.standard.object(forKey: AppSettings.screenRecordHideOtherApps) as? Bool ?? true
    self.screenRecordOutputDir = UserDefaults.standard.string(forKey: AppSettings.screenRecordOutputDir) ?? ""
    self.screenRecordExcludedApps = UserDefaults.standard.stringArray(forKey: AppSettings.screenRecordExcludedApps) ?? []
    let stopKC = UserDefaults.standard.object(forKey: AppSettings.screenRecordStopKeyCode) as? Int ?? 18 // '1'
    let stopMods = UserDefaults.standard.object(forKey: AppSettings.screenRecordStopModifiers) as? Int ?? Int(HotkeyCombo.command)
    self.screenRecordStopHotkey = HotkeyCombo(keyCode: UInt32(stopKC), modifiers: UInt32(stopMods))
    let pauseKC = UserDefaults.standard.object(forKey: AppSettings.screenRecordPauseKeyCode) as? Int ?? 19 // '2'
    let pauseMods = UserDefaults.standard.object(forKey: AppSettings.screenRecordPauseModifiers) as? Int ?? Int(HotkeyCombo.command)
    self.screenRecordPauseHotkey = HotkeyCombo(keyCode: UInt32(pauseKC), modifiers: UInt32(pauseMods))
    let annotateKC = UserDefaults.standard.object(forKey: AppSettings.screenRecordAnnotateKeyCode) as? Int ?? 2 // 'D' (kVK_ANSI_D = 0x02)
    let annotateMods = UserDefaults.standard.object(forKey: AppSettings.screenRecordAnnotateModifiers) as? Int ?? Int(HotkeyCombo.control | HotkeyCombo.option)
    self.screenRecordAnnotateHotkey = HotkeyCombo(keyCode: UInt32(annotateKC), modifiers: UInt32(annotateMods))
    self.enableClipboard = UserDefaults.standard.object(forKey: AppSettings.enableClipboard) as? Bool ?? true
    self.enableClipboardText = UserDefaults.standard.object(forKey: AppSettings.enableClipboardText) as? Bool ?? true
    self.enableClipboardLinks = UserDefaults.standard.object(forKey: AppSettings.enableClipboardLinks) as? Bool ?? true
    self.enableClipboardImages = UserDefaults.standard.object(forKey: AppSettings.enableClipboardImages) as? Bool ?? true
    let savedMax = UserDefaults.standard.object(forKey: AppSettings.clipboardMaxItems) as? Int
    self.clipboardMaxItems = [50, 100, 200].contains(savedMax ?? 0) ? (savedMax ?? 200) : 200
    let savedClipRetention = UserDefaults.standard.object(forKey: AppSettings.clipboardRetentionDays) as? Int
    self.clipboardRetentionDays = RetentionCleanupPeriod.from(rawDays: savedClipRetention)
    let savedHotKey = UserDefaults.standard.object(forKey: AppSettings.clipboardHotkeyKeyCode) as? Int ?? 9
    let savedMods = UserDefaults.standard.object(forKey: AppSettings.clipboardHotkeyModifiers) as? Int ?? Int(HotkeyCombo.option)
    self.clipboardHotkey = HotkeyCombo(keyCode: UInt32(savedHotKey), modifiers: UInt32(savedMods))
    self.enableMCCloseEffect = UserDefaults.standard.object(forKey: AppSettings.enableMCCloseEffect) as? Bool ?? true
    self.showMonitorMemory = UserDefaults.standard.object(forKey: AppSettings.showMonitorMemory) as? Bool ?? true
    self.showMonitorCPU = UserDefaults.standard.object(forKey: AppSettings.showMonitorCPU) as? Bool ?? false
    self.showMonitorDisk = UserDefaults.standard.object(forKey: AppSettings.showMonitorDisk) as? Bool ?? false
    self.showMonitorNetSpeed = UserDefaults.standard.object(forKey: AppSettings.showMonitorNetSpeed) as? Bool ?? false
    self.showMonitorTemperature = UserDefaults.standard.object(forKey: AppSettings.showMonitorTemperature) as? Bool ?? false
    self.mcCloseEffectID = UserDefaults.standard.string(forKey: AppSettings.mcCloseEffectID) ?? MCExitEffectPolicy.randomEffectID
    let savedSpeed = UserDefaults.standard.object(forKey: AppSettings.mcCloseEffectSpeed) as? Double
    self.mcCloseEffectSpeed = savedSpeed ?? MCExitEffectPolicy.defaultSpeed
    self.uiAppearanceMode = ToolboxAppearanceMode.from(
      rawValue: UserDefaults.standard.string(forKey: AppSettings.uiAppearanceMode)
    ).rawValue
    let savedTabOrder = (UserDefaults.standard.array(forKey: AppSettings.popoverTabOrder) as? [Int]) ?? []
    self.popoverTabOrder = PopoverTab.normalizedOrder(savedTabOrder).map(\.rawValue)
    ToolboxAppearance.apply(mode: ToolboxAppearanceMode.from(rawValue: self.uiAppearanceMode))
    // A-2：启动时对已有数据目录补一次 700（旧版创建的可能是 755）
    ToolboxStorage.ensureProtectedDirectory(ToolboxStorage.root)
    ToolboxStorage.ensureProtectedDirectory(ToolboxStorage.screenshotSaveDirectory)
    // 清理已下线功能（音量、窗口排列、清理模式误持久化、v1 吸附、上次截图区域）的僵尸键
    for obsoleteKey in [
      "enableAudioVolume",
      "enableWindowArrangement",
      "isCleanModeActive",
      "com.toolbox.edgeDock.sessions",
      "fs.lastRegion.v1",
    ] {
      UserDefaults.standard.removeObject(forKey: obsoleteKey)
    }
  }
}

/// 工具箱外观模式枚举（默认跟随系统，手动模式支持随时切回跟随系统）
enum ToolboxAppearanceMode: String, CaseIterable, Identifiable {
  case system
  case light
  case dark

  var id: String { rawValue }

  static func from(rawValue: String?) -> ToolboxAppearanceMode {
    guard let rawValue, let mode = ToolboxAppearanceMode(rawValue: rawValue) else {
      return .system
    }
    return mode
  }

  var title: String {
    switch self {
    case .system: return "跟随系统"
    case .light: return "浅色"
    case .dark: return "深色"
    }
  }

  var shortTitle: String {
    switch self {
    case .system: return "自动"
    case .light: return "浅色"
    case .dark: return "深色"
    }
  }

  var iconName: String {
    switch self {
    case .system: return "circle.lefthalf.filled"
    case .light: return "sun.max.fill"
    case .dark: return "moon.fill"
    }
  }

  var next: ToolboxAppearanceMode {
    switch self {
    case .system: return .light
    case .light: return .dark
    case .dark: return .system
    }
  }
}

/// 外观模式应用器（直接驱动 NSApp.appearance，全应用窗口与液态玻璃底座即时同步）
enum ToolboxAppearance {
  static func apply(mode: ToolboxAppearanceMode) {
    let applyBlock = {
      switch mode {
      case .system:
        NSApp.appearance = nil
      case .light:
        NSApp.appearance = NSAppearance(named: .aqua)
      case .dark:
        NSApp.appearance = NSAppearance(named: .darkAqua)
      }
    }
    if Thread.isMainThread {
      applyBlock()
    } else {
      DispatchQueue.main.async(execute: applyBlock)
    }
  }
}
