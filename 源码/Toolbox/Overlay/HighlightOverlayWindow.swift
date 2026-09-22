// Copyright 2026 Toolbox. All rights reserved.
//
// HighlightOverlayWindow.swift
// 工具箱 MC 悬停覆盖窗
//
// 透明无边框 NSWindow，承载 HighlightView（仅红点，F-10 起不再压暗）。
// 关键：animationBehavior = .none + 层动作禁用，保证 setFrame 零动画；
// ignoresMouseEvents = true 全穿透（点击归 MC 缩略图，红点走 CGEventTap）。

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
    // F-10（点击悬停窗无反应的根因）：覆盖窗与 MC 缩略图等大且层级更高，
    // 此前它接收鼠标事件 → 点击被本窗吞掉（hitTest 红点外返回 nil），
    // 下面的 MC 缩略图永远收不到。改全穿透后点击原生落在缩略图上；
    // 红点命中由 HighlightOverlayManager.processCloseDotClick 在
    // CGEventTap 层处理（先于窗口分发，不依赖本窗收事件）。
    ignoresMouseEvents = true
    // DOT-1：补 canJoinAllSpaces——与全项目其他 overlay 对齐；缺它时多 Space / MC 总览下
    // 覆盖窗可能不在当前 Space 上（识别成功但红点看不见）
    collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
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
