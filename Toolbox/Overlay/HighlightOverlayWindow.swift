// Copyright 2026 Toolbox. All rights reserved.
//
// HighlightOverlayWindow.swift
// 工具箱 MC 悬停覆盖窗
//
// 透明无边框 NSWindow，承载 HighlightView（压暗 + 红点）。
// 关键：animationBehavior = .none + 层动作禁用，保证 setFrame 零动画。

import AppKit

/// MC 悬停覆盖窗
class HighlightOverlayWindow: NSWindow {

  var highlightView: HighlightView? {
    return contentView as? HighlightView
  }

  override init(
    contentRect: NSRect,
    styleMask style: NSWindow.StyleMask,
    backing backingStoreType: NSWindow.BackingStoreType,
    defer flag: Bool
  ) {
    super.init(contentRect: contentRect, styleMask: style, backing: backingStoreType, defer: flag)
    configureWindow()
    installHighlightView()
  }

  convenience init() {
    self.init(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
  }

  override var canBecomeKey: Bool { return true }

  private func configureWindow() {
    isOpaque = false
    backgroundColor = .clear
    hasShadow = false
    level = NSWindow.Level(rawValue: 35)
    ignoresMouseEvents = false
    collectionBehavior = [.fullScreenAuxiliary, .stationary]
    sharingType = .readOnly
    isMovableByWindowBackground = false
    titleVisibility = .hidden
    titlebarAppearsTransparent = true
    styleMask = .borderless
    // 彻底关闭窗口动画
    animationBehavior = .none
  }

  private func installHighlightView() {
    let hv = HighlightView(frame: .zero)
    hv.autoresizingMask = [.width, .height]
    contentView = hv
  }

  /// 覆盖 setFrame，用 CATransaction 禁用隐式动画
  override func setFrame(_ frameRect: NSRect, display flag: Bool) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    super.setFrame(frameRect, display: flag)
    CATransaction.commit()
  }
}
