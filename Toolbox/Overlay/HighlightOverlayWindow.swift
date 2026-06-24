// Copyright 2026 Toolbox. All rights reserved.
//
// HighlightOverlayWindow.swift
// 工具箱 高亮覆盖层窗口
//
// 透明无边框 NSWindow 子类，用于在 Mission Control 中显示高亮边框和交通灯标记。
// 关键配置：
// - isOpaque = false, backgroundColor = .clear（完全透明背景）
// - hasShadow = false（无阴影）
// - level = .statusBar + 1（确保在 MC 窗口之上可见）
// - ignoresMouseEvents = false（允许徽章区域点击，非徽章区域通过 hitTest 透传）
// - collectionBehavior = [.fullScreenAuxiliary, .stationary]（不含 canJoinAllSpaces，避免出现在 Cmd+Tab 切换器中）

import AppKit

/// 高亮覆盖层窗口
class HighlightOverlayWindow: NSWindow {

  // MARK: - Highlight View Access

  /// 获取 HighlightView（contentView）
  var highlightView: HighlightView? {
    return contentView as? HighlightView
  }

  // MARK: - Initialization

  override init(
    contentRect: NSRect,
    styleMask style: NSWindow.StyleMask,
    backing backingStoreType: NSWindow.BackingStoreType,
    defer flag: Bool
  ) {
    super.init(
      contentRect: contentRect,
      styleMask: style,
      backing: backingStoreType,
      defer: flag
    )

    configureWindow()
    installHighlightView()
  }

  /// 便捷初始化（使用默认参数）
  convenience init() {
    self.init(
      contentRect: .zero,
      styleMask: .borderless,
      backing: .buffered,
      defer: false
    )
  }

  // MARK: - Key Window

  /// 无边框窗口需要返回 true 才能接收鼠标事件
  override var canBecomeKey: Bool { return true }

  // MARK: - Private Methods

  /// 配置窗口属性
  private func configureWindow() {
    isOpaque = false
    backgroundColor = .clear
    hasShadow = false
    // 使用 35 确保在普通窗口之上，同时能被 ScreenCaptureKit 捕获。
    // .cursorWindow 级别（接近 INT_MAX）会被录屏 API（如 QuickRecorder）排除，
    // 导致录屏时高亮条消失。statusBar ≈ 25，+10 = 35，仍高于大多数系统覆盖层。
    level = NSWindow.Level(rawValue: 35)
    ignoresMouseEvents = false  // 允许徽章点击，hitTest 控制非徽章区域透传
    collectionBehavior = [.fullScreenAuxiliary, .stationary]
    // 允许 ScreenCaptureKit 捕获此窗口（默认 .none 会导致录屏时不可见）
    sharingType = .readOnly

    // 不显示在任务切换器中
    isMovableByWindowBackground = false
    titleVisibility = .visible
    titlebarAppearsTransparent = true

    // 隐藏标题栏
    styleMask = .borderless
  }

  /// 安装高亮绘制视图
  private func installHighlightView() {
    let highlightView = HighlightView(frame: .zero)
    highlightView.autoresizingMask = [.width, .height]
    contentView = highlightView
    // 允许子视图绘制超出窗口边界（徽章挂在窗口外侧）
    if let cv = contentView {
      cv.wantsLayer = true
      cv.layer?.masksToBounds = false
    }
  }
}
