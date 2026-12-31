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
  /// 访达增强开关（右键新建文件 / 右键及 ⌘X 剪切 / ⌘V 移动）
  static let enableFinderEnhancement = "enableFinderEnhancement"
  /// 鼠标滚轮方向反转与两段惯性平滑开关（SCROLL-PURE-1）
  static let enableScrollWheelFlip = "enableScrollWheelFlip"
  /// 滚轮平滑与惯性补帧诊断逃生门（默认 true，可通过 defaults write 关闭对比纯离散反转）
  static let enableScrollSmooth = "enableScrollSmooth"
  /// 编码器回弹杂散过滤诊断逃生门（默认 true，无 UI，可通过 defaults write 关闭对比）
  static let enableScrollBounceFilter = "enableScrollBounceFilter"
  /// 外接屏息屏「兼容模式（仅遮黑）」：只遮黑/DDC、不走软件断开。
  /// 默认 false；希望保留双屏布局或遇兼容性问题时由用户手动打开。
  static let externalDisplaySoftwareOnly = "externalDisplaySoftwareOnly"
  /// 主动软件断开的外接屏身份快照（JSON 编码）：用于进程异常退出后的下次启动自愈。
  static let externalDisplayDisconnectedRecords = "externalDisplayDisconnectedRecords"

  /// 工具箱统一数据根目录（空字符串 = 默认 ~/Library/Application Support/Toolbox）。
  /// 派生：Screenshots（截图保存目录）。
  static let toolboxStorageRoot = "toolboxStorageRoot"

  // MARK: - 截图（F3）

  /// 截图功能开关（默认 true；关闭即注销全部截图热键并结束会话）
  static let enableScreenshot = "enableScreenshot"
  /// 截图保存目录自动清理周期（天数：0=不清理 / 1 / 3 / 5 / 7 / 30，默认 0）
  static let screenshotRetentionDays = "screenshotRetentionDays"

  // MARK: - 录屏（按需创建，平时零驻留）

  static let screenRecordContainer = "screenRecordContainer"
  static let screenRecordCodec = "screenRecordCodec"
  static let screenRecordFPS = "screenRecordFPS"
  static let screenRecordQuality = "screenRecordQuality"
  static let screenRecordResolutionCap = "screenRecordResolutionCap"
  static let screenRecordSystemAudio = "screenRecordSystemAudio"
  static let screenRecordMicrophone = "screenRecordMicrophone"
  static let screenRecordShowsCursor = "screenRecordShowsCursor"
  static let screenRecordExcludeSelf = "screenRecordExcludeSelf"
  static let screenRecordCountdown = "screenRecordCountdown"
  static let screenRecordShowPreview = "screenRecordShowPreview"
  static let screenRecordHideOtherApps = "screenRecordHideOtherApps"
  static let screenRecordOutputDir = "screenRecordOutputDir"
  static let screenRecordExcludedApps = "screenRecordExcludedApps"
  static let screenRecordStopKeyCode = "screenRecordStopKeyCode"
  static let screenRecordStopModifiers = "screenRecordStopModifiers"
  static let screenRecordPauseKeyCode = "screenRecordPauseKeyCode"
  static let screenRecordPauseModifiers = "screenRecordPauseModifiers"
  static let screenRecordAnnotateKeyCode = "screenRecordAnnotateKeyCode"
  static let screenRecordAnnotateModifiers = "screenRecordAnnotateModifiers"

  // MARK: - 调度中心关窗特效（实验）

  /// 调度中心关窗/退出 Metal 特效开关（默认 true）
  static let enableMCCloseEffect = "enableMCCloseEffect"
  /// 调度中心关窗特效样式 ID（"random" 表示随机轮播，或内置特效文件名）
  static let mcCloseEffectID = "mcCloseEffectID"
  /// 调度中心关窗特效播放倍速（默认 1.4）
  static let mcCloseEffectSpeed = "mcCloseEffectSpeed"

  // MARK: - 剪贴板（晾衣绳版）

  /// 剪贴板总开关（默认 true；关闭即停表注销热键并释放资源，零驻留）
  static let enableClipboard = "enableClipboard"
  /// 剪贴板收录：文本（默认 true）
  static let enableClipboardText = "enableClipboardText"
  /// 剪贴板收录：网页链接（默认 true）
  static let enableClipboardLinks = "enableClipboardLinks"
  /// 剪贴板收录：图片（默认 true）
  static let enableClipboardImages = "enableClipboardImages"
  /// 剪贴板保留条目上限（50 / 100 / 200，默认 200）
  static let clipboardMaxItems = "clipboardMaxItems"
  /// 剪贴板自动清理周期（天数：0=不清理 / 1 / 3 / 5 / 7 / 30，默认 0）
  static let clipboardRetentionDays = "clipboardRetentionDays"
  /// 剪贴板呼出热键：键码（默认 9 = V）
  static let clipboardHotkeyKeyCode = "clipboardHotkeyKeyCode"
  /// 剪贴板呼出热键：修饰键（默认 ⌥ Option = 0x0800）
  static let clipboardHotkeyModifiers = "clipboardHotkeyModifiers"

  // MARK: - 系统监控（3.0）

  /// 状态栏显示内存占用（默认 true）
  static let showMonitorMemory = "showMonitorMemory"
  /// 状态栏显示 CPU 占用（默认 false）
  static let showMonitorCPU = "showMonitorCPU"
  /// 状态栏显示磁盘占用（默认 false）
  static let showMonitorDisk = "showMonitorDisk"
  /// 状态栏显示实时网速（默认 false）
  static let showMonitorNetSpeed = "showMonitorNetSpeed"
  /// 状态栏显示电脑最高温度（仅 Apple Silicon，默认 false）
  static let showMonitorTemperature = "showMonitorTemperature"

  // MARK: - 外观主题

  /// 外观模式（"system"=跟随系统 / "light"=浅色 / "dark"=深色，默认 "system"）
  static let uiAppearanceMode = "uiAppearanceMode"
  /// Popover 顶部 Tab 页自定义顺序（PopoverTab rawValue 数组）
  static let popoverTabOrder = "popoverTabOrder"

  // MARK: - 引导与反馈（阶段 B）

  /// EdgeDock 首次吸附教学卡是否已展示（B-2）
  static let hasShownDockTutorial = "hasShownDockTutorial"
  /// Popover 欢迎卡片是否已展示（B-3）
  static let hasSeenWelcome = "hasSeenWelcome"
}
