// Copyright 2026 Toolbox. All rights reserved.
//
// MissionControlBadgePolicyTests.swift
// 保护方案 D 停顿渐显胶囊的纯逻辑契约：
// 1. 左侧关闭热区隔离（展开后点击右侧提示文字不得误关窗）
// 2. 应用名截断、快捷键开关联动、吸附窗口提示文案
// 3. 缩略图左上角锚定与兜底鼠标跟随、屏幕边界钳制

import CoreGraphics
import Foundation

@main
struct MissionControlBadgePolicyTests {
  static func main() {
    // 1. 关闭热区仅限左侧圆形 ×，右侧展开文案区域不得误判命中
    let expandedSize = CGSize(width: 196, height: 26)
    let closeCenter = CGPoint(x: 13, y: 13)
    let textAreaPoint = CGPoint(x: 72, y: 13)
    let rightEdgePoint = CGPoint(x: 175, y: 13)
    precondition(
      MissionControlBadgePolicy.isCloseButtonHit(localPoint: closeCenter, badgeSize: expandedSize),
      "左侧关闭圆钮中心必须命中"
    )
    precondition(
      !MissionControlBadgePolicy.isCloseButtonHit(localPoint: textAreaPoint, badgeSize: expandedSize),
      "展开胶囊的文字提示区不得命中关窗"
    )
    precondition(
      !MissionControlBadgePolicy.isCloseButtonHit(localPoint: rightEdgePoint, badgeSize: expandedSize),
      "展开胶囊右侧快捷键提示区不得命中关窗"
    )

    // 2. 文案与开关联动
    let normalBoth = MissionControlBadgePolicy.Target(
      pid: 100, windowID: 200, appName: "Safari", isDocked: false, enableCmdW: true, enableCmdQ: true
    )
    let segBoth = MissionControlBadgePolicy.hintSegments(for: normalBoth)
    precondition(segBoth.primary == "Safari" && segBoth.secondary == "⌘W 关窗 · ⌘Q")

    let normalOnlyW = MissionControlBadgePolicy.Target(
      pid: 100, windowID: 200, appName: "微信", isDocked: false, enableCmdW: true, enableCmdQ: false
    )
    precondition(MissionControlBadgePolicy.hintSegments(for: normalOnlyW).secondary == "⌘W 关窗")

    let normalNeither = MissionControlBadgePolicy.Target(
      pid: 100, windowID: 200, appName: "访达", isDocked: false, enableCmdW: false, enableCmdQ: false
    )
    precondition(MissionControlBadgePolicy.hintSegments(for: normalNeither).secondary == nil)

    let docked = MissionControlBadgePolicy.Target(
      pid: 100, windowID: 200, appName: "访达", isDocked: true, enableCmdW: true, enableCmdQ: true
    )
    let segDocked = MissionControlBadgePolicy.hintSegments(for: docked)
    precondition(segDocked.primary == "已吸附" && segDocked.secondary == "点击取回")

    // 3. 长应用名截断与空标题兜底
    precondition(MissionControlBadgePolicy.truncatedAppName("   ") == "窗口")
    precondition(MissionControlBadgePolicy.truncatedAppName("ABCDEFGHIJKLMN") == "ABCDEFGHIJKL…")

    // 4. 锚定与屏幕右边界钳制（展开宽度不溢出屏幕）
    let cgFrame = CGRect(x: 1300, y: 100, width: 120, height: 90)
    let appFrame = CGRect(x: 1300, y: 710, width: 120, height: 90)
    let originInside = MissionControlBadgePolicy.placementOrigin(
      cgFrame: cgFrame,
      cgMouse: CGPoint(x: 1350, y: 140),
      appKitFrame: appFrame,
      appKitMouse: CGPoint(x: 1350, y: 760),
      badgeSize: expandedSize
    )
    precondition(originInside == CGPoint(x: 1306, y: 768), "命中框时应锚定缩略图左上角内缩 6pt")

    let clamped = MissionControlBadgePolicy.clampToVisibleFrames(
      CGRect(origin: originInside, size: expandedSize),
      visibleFrames: [CGRect(x: 0, y: 0, width: 1440, height: 900)],
      fallback: nil
    )
    precondition(clamped.maxX <= 1440, "展开后右边缘不得超出屏幕可见区")

    let originFallback = MissionControlBadgePolicy.placementOrigin(
      cgFrame: CGRect(x: 200, y: 200, width: 32, height: 32),
      cgMouse: CGPoint(x: 900, y: 500),
      appKitFrame: CGRect(x: 200, y: 668, width: 32, height: 32),
      appKitMouse: CGPoint(x: 900, y: 400),
      badgeSize: MissionControlBadgePolicy.compactSize
    )
    precondition(originFallback == CGPoint(x: 912, y: 412), "旧框不含鼠标时必须钉在鼠标旁")

    print("MC_BADGE_POLICY_OK")
  }
}
