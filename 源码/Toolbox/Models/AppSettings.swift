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
  /// 窗口吸附展示形式："lineStrip"（侧边细线）或 "floatingOrb"（悬浮球）
  static let edgeDockDisplayMode = "edgeDockDisplayMode"
  /// 悬浮球位置持久化键
  static let edgeDockOrbPosition = "edgeDockOrbPosition"
  /// 鼠标滚轮方向反转与两段惯性平滑开关（SCROLL-PURE-1）
  static let enableScrollWheelFlip = "enableScrollWheelFlip"
  /// 滚轮平滑与惯性补帧诊断逃生门（默认 true，可通过 defaults write 关闭对比纯离散反转）
  static let enableScrollSmooth = "enableScrollSmooth"
  /// 编码器回弹杂散过滤诊断逃生门（默认 true，无 UI，可通过 defaults write 关闭对比）
  static let enableScrollBounceFilter = "enableScrollBounceFilter"
  /// 外接屏息屏「兼容模式」：只遮黑、不发 DDC 硬件指令。
  /// 默认 false；显示器不认 DDC 或 DDC 指令引起闪屏时由用户手动打开。
  static let externalDisplaySoftwareOnly = "externalDisplaySoftwareOnly"

  /// 工具箱统一数据根目录（空字符串 = 默认 ~/Library/Application Support/Toolbox）。
  /// 派生：Screenshots（截图保存目录）。
  static let toolboxStorageRoot = "toolboxStorageRoot"

  // MARK: - 截图（F3）

  /// 截图功能开关（默认 true；关闭即注销全部截图热键并结束会话）
  static let enableScreenshot = "enableScreenshot"

  // MARK: - 调度中心关窗特效（实验）

  /// 调度中心关窗/退出 Metal 特效开关（默认 true）
  static let enableMCCloseEffect = "enableMCCloseEffect"
  /// 调度中心关窗特效样式 ID（"random" 表示随机轮播，或内置特效文件名）
  static let mcCloseEffectID = "mcCloseEffectID"
  /// 调度中心关窗特效播放倍速（默认 1.4）
  static let mcCloseEffectSpeed = "mcCloseEffectSpeed"

  // MARK: - 引导与反馈（阶段 B）

  /// EdgeDock 首次吸附教学卡是否已展示（B-2）
  static let hasShownDockTutorial = "hasShownDockTutorial"
  /// Popover 欢迎卡片是否已展示（B-3）
  static let hasSeenWelcome = "hasSeenWelcome"
}
