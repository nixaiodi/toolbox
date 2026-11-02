// Copyright 2026 Toolbox. All rights reserved.
//
// AppSettings.swift
// 工具箱 设置 Key 常量
//
// 集中管理 UserDefaults 中使用的 Key 字符串，避免硬编码和拼写错误。

/// 设置 Key 常量枚举，不可实例化
enum AppSettings {
  /// Cmd+Q 退出应用开关
  static let enableCmdQ = "enableCmdQ"
  /// Cmd+W 关闭窗口开关
  static let enableCmdW = "enableCmdW"
  /// 开机自启开关
  static let autoLaunch = "autoLaunch"
  /// 暂停功能开关
  static let isPaused = "isPaused"
  /// 窗口吸附开关
  static let enableEdgeDock = "enableEdgeDock"
  /// 鼠标滚轮方向翻转开关
  static let enableScrollWheelFlip = "enableScrollWheelFlip"
  /// 滚轮平滑开关：**无 UI 开关**（v9.1 起平滑+加速是翻转的一部分，跟随上方开关）。
  /// 仅作诊断逃生门：defaults write com.toolbox.app enableScrollSmooth -bool false
  /// 可退回 v8 的立即翻转手感；仅作用于翻转路径的外接鼠标滚轮，触控板始终原生。
  static let enableScrollSmooth = "enableScrollSmooth"

  /// 工具箱统一数据根目录（空字符串 = 默认 ~/Library/Application Support/Toolbox）。
  /// 派生：Screenshots（截图保存目录）。
  static let toolboxStorageRoot = "toolboxStorageRoot"

  // MARK: - 截图（F3）

  /// 截图功能开关（默认 true；关闭即注销全部截图热键并结束会话）
  static let enableScreenshot = "enableScreenshot"

  // MARK: - 引导与反馈（阶段 B）

  /// EdgeDock 首次吸附教学卡是否已展示（B-2）
  static let hasShownDockTutorial = "hasShownDockTutorial"
  /// Popover 欢迎卡片是否已展示（B-3）
  static let hasSeenWelcome = "hasSeenWelcome"
}
