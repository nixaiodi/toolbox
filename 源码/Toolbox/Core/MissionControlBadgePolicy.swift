// Copyright 2026 Toolbox. All rights reserved.
//
// MissionControlBadgePolicy.swift
// 调度中心悬停提示胶囊（方案 D：停顿渐显）的纯逻辑计算与热区隔离策略。
//
// 设计原则：
// - 快速扫过（0 ~ 0.35s）仅显示 26×26 紧凑磨砂「×」按钮；
// - 同一窗口停顿 ≥ 0.35s 展开应用名 + 快捷键/吸附提示；
// - 点击关闭热区严格限定在左侧圆形「×」按钮内，点到右侧提示文字绝不误关窗口。

import CoreGraphics
import Foundation

enum MissionControlBadgePolicy {

  struct Target: Equatable {
    let pid: pid_t
    let windowID: CGWindowID
    let appName: String
    let isDocked: Bool
    let enableCmdW: Bool
    let enableCmdQ: Bool

    var identityKey: String {
      "\(pid):\(windowID):\(appName):\(isDocked ? 1 : 0)"
    }
  }

  static let compactSize = CGSize(width: 26, height: 26)
  static let cornerRadius: CGFloat = 13
  static let dwellExpandDelay: TimeInterval = 0.35
  static let maxExpandedWidth: CGFloat = 250
  static let closeButtonDiameter: CGFloat = 20

  static func truncatedAppName(_ name: String, maxChars: Int = 12) -> String {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return "窗口" }
    guard trimmed.count > maxChars else { return trimmed }
    return String(trimmed.prefix(maxChars)) + "…"
  }

  static func hintSegments(for target: Target) -> (primary: String, secondary: String?) {
    if target.isDocked {
      return ("已吸附", "点击取回")
    }
    let primary = truncatedAppName(target.appName)
    let secondary: String?
    switch (target.enableCmdW, target.enableCmdQ) {
    case (true, true):
      secondary = "⌘W 关窗 · ⌘Q"
    case (true, false):
      secondary = "⌘W 关窗"
    case (false, true):
      secondary = "⌘Q 退出"
    case (false, false):
      secondary = nil
    }
    return (primary, secondary)
  }

  /// 左侧圆形「×」关闭按钮热区（本地坐标系）。
  static func closeButtonRect(in badgeSize: CGSize) -> CGRect {
    let y = (badgeSize.height - closeButtonDiameter) / 2
    return CGRect(x: 3, y: y, width: closeButtonDiameter, height: closeButtonDiameter)
  }

  /// 仅当点击落在左侧「×」圆形区域（含 4pt 容差）时判定为关窗点击；
  /// 右侧展开的应用名/快捷键提示区必须返回 false，避免误关窗口。
  static func isCloseButtonHit(localPoint: CGPoint, badgeSize: CGSize) -> Bool {
    closeButtonRect(in: badgeSize).insetBy(dx: -4, dy: -4).contains(localPoint)
  }

  static func expandedWidth(textWidth: CGFloat) -> CGFloat {
    let raw = 28 + ceil(textWidth) + 10
    return min(maxExpandedWidth, max(compactSize.width, raw))
  }

  /// 计算胶囊原点（AppKit 坐标）：缩略图框有效且包住鼠标时钉在缩略图左上角，
  /// 否则钉在鼠标右上方 12pt，确保「认出必可见」。
  static func placementOrigin(
    cgFrame: CGRect,
    cgMouse: CGPoint,
    appKitFrame: CGRect,
    appKitMouse: CGPoint,
    badgeSize: CGSize
  ) -> CGPoint {
    if cgFrame.width > 8, cgFrame.height > 8,
       cgFrame.insetBy(dx: -12, dy: -12).contains(cgMouse) {
      return CGPoint(x: appKitFrame.minX + 6, y: appKitFrame.maxY - badgeSize.height - 6)
    }
    return CGPoint(x: appKitMouse.x + 12, y: appKitMouse.y + 12)
  }

  static func clampToVisibleFrames(
    _ rect: CGRect,
    visibleFrames: [CGRect],
    fallback: CGRect?
  ) -> CGRect {
    guard let vis = visibleFrames.first(where: { $0.intersects(rect) }) ?? fallback else {
      return rect
    }
    var out = rect
    if out.minX < vis.minX { out.origin.x = vis.minX }
    if out.maxX > vis.maxX { out.origin.x = vis.maxX - out.width }
    if out.minY < vis.minY { out.origin.y = vis.minY }
    if out.maxY > vis.maxY { out.origin.y = vis.maxY - out.height }
    return out
  }
}
