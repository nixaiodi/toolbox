// Copyright 2026 Toolbox. All rights reserved.
//
// SettingsService.swift
// 工具箱 用户设置持久化服务
//
// 管理用户设置项：enableCmdQ、enableCmdW、autoLaunch、isPaused、enableEdgeDock。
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

  /// 滚轮平滑（默认 true）：外接鼠标滚轮的离散刻度改为连续补帧，
  /// 只在滚动进行时调度，停止滚动即休眠（R1 低功耗）。
  @Published var enableScrollSmooth: Bool {
    didSet {
      UserDefaults.standard.set(enableScrollSmooth, forKey: AppSettings.enableScrollSmooth)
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

  // MARK: - Initialization

  init() {
    self.enableCmdQ = UserDefaults.standard.object(forKey: AppSettings.enableCmdQ) as? Bool ?? true
    self.enableCmdW = UserDefaults.standard.object(forKey: AppSettings.enableCmdW) as? Bool ?? true
    self.autoLaunch = UserDefaults.standard.object(forKey: AppSettings.autoLaunch) as? Bool ?? false
    self.isPaused = UserDefaults.standard.object(forKey: AppSettings.isPaused) as? Bool ?? false
    self.enableEdgeDock = UserDefaults.standard.object(forKey: AppSettings.enableEdgeDock) as? Bool ?? true
    self.enableScrollWheelFlip = UserDefaults.standard.object(forKey: AppSettings.enableScrollWheelFlip) as? Bool ?? false
    self.enableScrollSmooth = UserDefaults.standard.object(forKey: AppSettings.enableScrollSmooth) as? Bool ?? true
    self.toolboxStorageRoot = UserDefaults.standard.string(forKey: AppSettings.toolboxStorageRoot) ?? ""
    self.enableScreenshot = UserDefaults.standard.object(forKey: AppSettings.enableScreenshot) as? Bool ?? true
    // A-2：启动时对已有数据目录补一次 700（旧版创建的可能是 755）
    ToolboxStorage.ensureProtectedDirectory(ToolboxStorage.root)
    ToolboxStorage.ensureProtectedDirectory(ToolboxStorage.screenshotSaveDirectory)
    // F-4：ScreenshotHistory 目录已随截图历史归档功能整删，不再创建
  }
}
