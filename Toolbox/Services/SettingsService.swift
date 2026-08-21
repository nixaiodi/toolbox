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

  // MARK: - Initialization

  init() {
    self.enableCmdQ = UserDefaults.standard.object(forKey: AppSettings.enableCmdQ) as? Bool ?? true
    self.enableCmdW = UserDefaults.standard.object(forKey: AppSettings.enableCmdW) as? Bool ?? true
    self.autoLaunch = UserDefaults.standard.object(forKey: AppSettings.autoLaunch) as? Bool ?? false
    self.isPaused = UserDefaults.standard.object(forKey: AppSettings.isPaused) as? Bool ?? false
    self.enableWindowArrangement = UserDefaults.standard.object(forKey: AppSettings.enableWindowArrangement) as? Bool ?? true
    self.arrangementHoldDuration = UserDefaults.standard.object(forKey: AppSettings.arrangementHoldDuration) as? Double ?? 0.7
    self.enableEdgeDock = UserDefaults.standard.object(forKey: AppSettings.enableEdgeDock) as? Bool ?? true
    self.enableScrollWheelFlip = UserDefaults.standard.object(forKey: AppSettings.enableScrollWheelFlip) as? Bool ?? false
    self.manageNativeTiling = UserDefaults.standard.object(forKey: AppSettings.manageNativeTiling) as? Bool ?? true
  }
}
