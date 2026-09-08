// Copyright 2026 Toolbox. All rights reserved.
//
// SettingsService.swift
// 工具箱 用户设置持久化服务
//
// 管理用户设置项：enableCmdQ、enableCmdW、autoLaunch、isPaused、enableWindowArrangement。
// 使用 UserDefaults 进行持久化，@Published 属性支持 SwiftUI 绑定。
// autoLaunch 的变更会同步到 AutoLaunchService。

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

  /// 是否开机自启（默认 false）
  @Published var autoLaunch: Bool {
    didSet {
      UserDefaults.standard.set(autoLaunch, forKey: AppSettings.autoLaunch)
      AutoLaunchService.shared.setEnabled(autoLaunch)
    }
  }

  /// 是否暂停功能（默认 false）
  @Published var isPaused: Bool {
    didSet {
      UserDefaults.standard.set(isPaused, forKey: AppSettings.isPaused)
    }
  }

  /// 是否启用窗口排列（默认 true）
  @Published var enableWindowArrangement: Bool {
    didSet {
      UserDefaults.standard.set(enableWindowArrangement, forKey: AppSettings.enableWindowArrangement)
    }
  }

  /// 窗口排列停留时长（秒，默认 0.7）
  @Published var arrangementHoldDuration: Double {
    didSet {
      UserDefaults.standard.set(arrangementHoldDuration, forKey: AppSettings.arrangementHoldDuration)
    }
  }

  /// 是否启用窗口吸附（默认 true）
  @Published var enableEdgeDock: Bool {
    didSet {
      UserDefaults.standard.set(enableEdgeDock, forKey: AppSettings.enableEdgeDock)
    }
  }

  /// 是否翻转鼠标滚轮方向（默认 false）
  @Published var enableScrollWheelFlip: Bool {
    didSet {
      UserDefaults.standard.set(enableScrollWheelFlip, forKey: AppSettings.enableScrollWheelFlip)
    }
  }

  /// 是否接管系统原生窗口整理（macOS 15+ 原生分屏，默认 true 保持现有行为）。
  /// 关闭后：启动不再改写系统设置；退出时把此前改写的两项还原为系统默认开启。
  @Published var manageNativeTiling: Bool {
    didSet {
      UserDefaults.standard.set(manageNativeTiling, forKey: AppSettings.manageNativeTiling)
    }
  }

  // MARK: - 清理模式（F2）

  /// 清理模式：键盘锁定运行时状态。
  /// 刻意不持久化——锁定态必须随进程消失，防止意外退出后重启键盘仍被锁；
  /// 解锁唯一途径是长按 ⌘L 三秒（CleaningModeController），菜单栏右键可鼠标强制解锁。
  @Published var isCleaningModeActive: Bool = false

  // MARK: - 剪切板（F1）

  /// 剪切板历史功能开关（默认 true，李工明确要求此功能）
  @Published var enableClipboardHistory: Bool {
    didSet {
      UserDefaults.standard.set(enableClipboardHistory, forKey: AppSettings.enableClipboardHistory)
    }
  }

  /// 呼出剪切板面板的快捷键 keyCode（Carbon 虚拟键码，默认 9 = V）
  @Published var clipboardHotkeyCode: Int {
    didSet {
      UserDefaults.standard.set(clipboardHotkeyCode, forKey: AppSettings.clipboardHotkeyCode)
    }
  }

  /// 呼出剪切板面板的快捷键修饰键（Carbon modifier 掩码，默认 optionKey = 2048）
  @Published var clipboardHotkeyModifiers: Int {
    didSet {
      UserDefaults.standard.set(clipboardHotkeyModifiers, forKey: AppSettings.clipboardHotkeyModifiers)
    }
  }

  /// 历史保留天数（0 = 不自动清理；可选 1/7/30，默认 30）
  @Published var clipboardRetentionDays: Int {
    didSet {
      UserDefaults.standard.set(clipboardRetentionDays, forKey: AppSettings.clipboardRetentionDays)
    }
  }

  /// 历史条数上限（默认 200）
  @Published var clipboardMaxItems: Int {
    didSet {
      UserDefaults.standard.set(clipboardMaxItems, forKey: AppSettings.clipboardMaxItems)
    }
  }

  /// 工具箱统一数据根目录（空字符串 = 默认路径；剪切板/截图数据目录均由此派生，F4-3）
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

  // MARK: - Initialization

  init() {
    // 旧存储设置键一次性升级（F4-3：clipboardStoragePath → toolboxStorageRoot），
    // 必须先于任何键读取执行，保证后续读到的是换算后的数据根目录
    ToolboxStorage.migrateLegacyClipboardKeyIfNeeded()
    self.enableCmdQ = UserDefaults.standard.object(forKey: AppSettings.enableCmdQ) as? Bool ?? true
    self.enableCmdW = UserDefaults.standard.object(forKey: AppSettings.enableCmdW) as? Bool ?? true
    self.autoLaunch = UserDefaults.standard.object(forKey: AppSettings.autoLaunch) as? Bool ?? false
    self.isPaused = UserDefaults.standard.object(forKey: AppSettings.isPaused) as? Bool ?? false
    self.enableWindowArrangement = UserDefaults.standard.object(forKey: AppSettings.enableWindowArrangement) as? Bool ?? true
    self.arrangementHoldDuration = UserDefaults.standard.object(forKey: AppSettings.arrangementHoldDuration) as? Double ?? 0.7
    self.enableEdgeDock = UserDefaults.standard.object(forKey: AppSettings.enableEdgeDock) as? Bool ?? true
    self.enableScrollWheelFlip = UserDefaults.standard.object(forKey: AppSettings.enableScrollWheelFlip) as? Bool ?? false
    self.manageNativeTiling = UserDefaults.standard.object(forKey: AppSettings.manageNativeTiling) as? Bool ?? true
    self.enableClipboardHistory = UserDefaults.standard.object(forKey: AppSettings.enableClipboardHistory) as? Bool ?? true
    self.clipboardHotkeyCode = UserDefaults.standard.object(forKey: AppSettings.clipboardHotkeyCode) as? Int ?? 9
    self.clipboardHotkeyModifiers = UserDefaults.standard.object(forKey: AppSettings.clipboardHotkeyModifiers) as? Int ?? 2048
    self.clipboardRetentionDays = UserDefaults.standard.object(forKey: AppSettings.clipboardRetentionDays) as? Int ?? 30
    self.clipboardMaxItems = UserDefaults.standard.object(forKey: AppSettings.clipboardMaxItems) as? Int ?? 200
    self.toolboxStorageRoot = UserDefaults.standard.string(forKey: AppSettings.toolboxStorageRoot) ?? ""
    self.enableScreenshot = UserDefaults.standard.object(forKey: AppSettings.enableScreenshot) as? Bool ?? true
    // A-2：启动时对已有数据目录补一次 700（旧版创建的可能是 755）
    ToolboxStorage.ensureProtectedDirectory(ToolboxStorage.root)
    ToolboxStorage.ensureProtectedDirectory(ToolboxStorage.clipboardDirectory)
    ToolboxStorage.ensureProtectedDirectory(ToolboxStorage.screenshotSaveDirectory)
    ToolboxStorage.ensureProtectedDirectory(ToolboxStorage.screenshotHistoryDirectory)
  }
}
