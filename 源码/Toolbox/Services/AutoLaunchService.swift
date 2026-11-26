// Copyright 2026 Toolbox. All rights reserved.
//
// AutoLaunchService.swift
// 工具箱 开机自启服务
//
// 使用 SMAppService（macOS 13+）实现开机自启功能。
// 单例模式，全局唯一实例。

import ServiceManagement

/// 开机自启服务（单例）
class AutoLaunchService {

  // MARK: - Singleton

  static let shared = AutoLaunchService()

  private init() {}

  // MARK: - Public Properties

  /// 当前是否已启用开机自启
  var isEnabled: Bool {
    return SMAppService.mainApp.status == .enabled
  }

  // MARK: - Public Methods

  /// 设置开机自启状态，返回是否成功
  /// - Parameter enabled: true 启用，false 禁用
  @discardableResult
  func setEnabled(_ enabled: Bool) -> Bool {
    do {
      if enabled {
        try SMAppService.mainApp.register()
        Logger.info("Auto-launch enabled", module: "AutoLaunch")
      } else {
        try SMAppService.mainApp.unregister()
        Logger.info("Auto-launch disabled", module: "AutoLaunch")
      }
      return true
    } catch {
      Logger.error("Failed to \(enabled ? "enable" : "disable") auto-launch: \(error.localizedDescription)", module: "AutoLaunch")
      return false
    }
  }
}
