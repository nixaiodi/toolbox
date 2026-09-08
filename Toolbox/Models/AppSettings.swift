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
  /// 窗口排列开关
  static let enableWindowArrangement = "enableWindowArrangement"
  /// 窗口排列停留时长（秒）
  static let arrangementHoldDuration = "arrangementHoldDuration"
  /// 窗口吸附开关
  static let enableEdgeDock = "enableEdgeDock"
  /// 鼠标滚轮方向翻转开关
  static let enableScrollWheelFlip = "enableScrollWheelFlip"
  /// 接管系统原生窗口整理开关（关闭后启动不改写系统设置，退出时还原）
  static let manageNativeTiling = "manageNativeTiling"

  // MARK: - 剪切板（F1）

  /// 剪切板历史功能开关
  static let enableClipboardHistory = "enableClipboardHistory"
  /// 呼出剪切板面板的快捷键 keyCode（Carbon 虚拟键码，默认 9 = V）
  static let clipboardHotkeyCode = "clipboardHotkeyCode"
  /// 呼出剪切板面板的快捷键修饰键（Carbon modifier 掩码，默认 optionKey = 2048）
  static let clipboardHotkeyModifiers = "clipboardHotkeyModifiers"
  /// 历史保留天数（0 = 不自动清理，可选 1/7/30）
  static let clipboardRetentionDays = "clipboardRetentionDays"
  /// 历史条数上限
  static let clipboardMaxItems = "clipboardMaxItems"
  /// 工具箱统一数据根目录（空字符串 = 默认 ~/Library/Application Support/Toolbox）。
  /// 派生：Clipboard（剪切板库）/ Screenshots（截图保存）/ ScreenshotHistory（截图历史）。
  static let toolboxStorageRoot = "toolboxStorageRoot"
  /// 【已废弃·仅迁移用】旧「剪切板存储目录」键（指向剪切板目录本身，F1-F4.3 前语义）。
  /// F4-3 起语义升级为 toolboxStorageRoot；启动时一次性换算后删除，勿在新代码中读写。
  static let clipboardStoragePath = "clipboardStoragePath"

  // MARK: - 截图（F3）

  /// 截图功能开关（默认 true；关闭即注销全部截图热键并结束会话）
  static let enableScreenshot = "enableScreenshot"

  // MARK: - 引导与反馈（阶段 B）

  /// EdgeDock 首次吸附教学卡是否已展示（B-2）
  static let hasShownDockTutorial = "hasShownDockTutorial"
  /// Popover 欢迎卡片是否已展示（B-3）
  static let hasSeenWelcome = "hasSeenWelcome"
}
