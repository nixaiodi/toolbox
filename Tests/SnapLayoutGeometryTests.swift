// Copyright 2026 Toolbox. All rights reserved.
//
// SnapLayoutGeometryTests.swift
// 排列三条线条的几何契约（问题1-C 的回归资产）。
//
// 被守护的行为：
//  1. 无悬停时的静态布局与视觉设计一致（三条 80×6、间距 28、居中）；
//  2. 悬停中间条放大到 128、两侧让位到 60 且间距保持相等；
//  3. **命中检测跟随动画几何**——旧实现用固定的默认命中矩形，条放大后
//     两端会被判成邻线或判成空白（抖动/跳线），本用例用当时会出错的具体坐标钉死；
//  4. 垂直落点宽容度（条只有 6pt 高，命中区上下各放宽 22pt）。

import CoreGraphics
import Foundation

@main
struct SnapLayoutGeometryTests {
  static func main() {
    testStaticLayout()
    testHoverLayout()
    testHitFollowsAnimation()
    testVerticalTolerance()
    testEasing()
    testDirectionalFill()
    print("SNAP_LAYOUT_GEOMETRY_OK")
  }

  // MARK: - 1. 静态布局

  private static func testStaticLayout() {
    let frames = SnapLayoutGeometry.frames(
      containerWidth: 440, containerHeight: 24,
      states: [.idle, .idle, .idle], hovered: nil
    )
    precondition(frames.count == 3, "三条")
    let expected = [
      CGRect(x: 72, y: 9, width: 80, height: 6),
      CGRect(x: 180, y: 9, width: 80, height: 6),
      CGRect(x: 288, y: 9, width: 80, height: 6),
    ]
    for (i, exp) in expected.enumerated() {
      precondition(frames[i] == exp, "第 \(i) 条静态矩形必须与设计一致：\(frames[i]) != \(exp)")
    }
  }

  // MARK: - 2. 悬停放大

  private static func testHoverLayout() {
    let states: [SnapLayoutGeometry.BarState] = [
      .init(appearScale: 1, extendProgress: 0),
      .init(appearScale: 1, extendProgress: 1),   // 中间条动画完成
      .init(appearScale: 1, extendProgress: 0),
    ]
    let frames = SnapLayoutGeometry.frames(
      containerWidth: 440, containerHeight: 24, states: states, hovered: 1
    )
    precondition(frames[1].width == 128, "悬停条必须放大到 128：\(frames[1].width)")
    precondition(frames[1].midX == 220, "悬停条中心保持在 220：\(frames[1].midX)")
    precondition(frames[0].width == 60 && frames[2].width == 60, "两侧让位到 60")
    // 间距相等：条间隙 = 相邻中心差 - (w1+w2)/2
    let gapL = (frames[1].midX - frames[0].midX) - (frames[1].width + frames[0].width) / 2
    let gapR = (frames[2].midX - frames[1].midX) - (frames[2].width + frames[1].width) / 2
    precondition(abs(gapL - gapR) < 0.51, "放大后两侧间距必须相等：\(gapL) vs \(gapR)")
  }

  // MARK: - 3. 命中区跟随动画（问题1-C 的核心回归）

  private static func testHitFollowsAnimation() {
    let states: [SnapLayoutGeometry.BarState] = [
      .init(appearScale: 1, extendProgress: 0),
      .init(appearScale: 1, extendProgress: 1),
      .init(appearScale: 1, extendProgress: 0),
    ]
    let frames = SnapLayoutGeometry.frames(
      containerWidth: 440, containerHeight: 24, states: states, hovered: 1
    )
    // 放大后的中间条：中心 220、半宽 64 → x ∈ [156, 284]
    precondition(frames[1].minX == 156 && frames[1].maxX == 284, "放大条应为 [156,284]：\(frames[1])")

    // 旧实现的固定命中矩形：index0 [62,162]、index1 [170,270]、index2 [278,378]
    // 以下坐标在旧实现里会被判成「邻线」或「空白」，现在必须判成中间条（2 号）
    for x in [CGFloat(157), 160, 165, 169, 275, 279, 283] {
      let hit = SnapLayoutGeometry.hitIndex(
        point: CGPoint(x: x, y: 12), frames: frames, currentHover: 1
      )
      precondition(hit == 1, "x=\(x) 落在放大条内，必须判为 1，实际 \(String(describing: hit))")
    }

    // 真正落在邻条上的点仍要判成邻条
    precondition(
      SnapLayoutGeometry.hitIndex(point: CGPoint(x: 112, y: 12), frames: frames, currentHover: 1) == 0,
      "左条中心必须判 0"
    )
    precondition(
      SnapLayoutGeometry.hitIndex(point: CGPoint(x: 328, y: 12), frames: frames, currentHover: 1) == 2,
      "右条中心必须判 2"
    )

    // 明显远离三条（窗口外很远）→ 无命中
    precondition(
      SnapLayoutGeometry.hitIndex(point: CGPoint(x: 10, y: 12), frames: frames, currentHover: 1) == nil,
      "远离三条必须返回 nil"
    )
  }

  // MARK: - 4. 垂直宽容度

  private static func testVerticalTolerance() {
    let frames = SnapLayoutGeometry.frames(
      containerWidth: 440, containerHeight: 24, states: [.idle, .idle, .idle], hovered: nil
    )
    // 条在 y ∈ [9,15]，命中区上下各放宽 22 → y ∈ [-13, 37]
    precondition(
      SnapLayoutGeometry.hitIndex(point: CGPoint(x: 220, y: -10), frames: frames, currentHover: nil) == 1,
      "条上方 19pt 仍应命中（放宽后的落点）"
    )
    precondition(
      SnapLayoutGeometry.hitIndex(point: CGPoint(x: 220, y: 35), frames: frames, currentHover: nil) == 1,
      "条下方 20pt 仍应命中"
    )
    precondition(
      SnapLayoutGeometry.hitIndex(point: CGPoint(x: 220, y: 60), frames: frames, currentHover: nil) == nil,
      "远离条带必须 nil"
    )
  }

  // MARK: - 5. 缓动

  private static func testEasing() {
    precondition(SnapLayoutGeometry.easeOutCubic(0) == 0, "ease(0)=0")
    precondition(SnapLayoutGeometry.easeOutCubic(1) == 1, "ease(1)=1")
    precondition(SnapLayoutGeometry.easeOutCubic(0.5) > 0.5, "ease-out 必须前快后慢")
    // 滞后跟随：起点为 0、终点为 1、中间小于主动进度
    precondition(SnapLayoutGeometry.followerProgress(0, lag: 0.15) == 0, "滞后进度起点必须是 0")
    precondition(SnapLayoutGeometry.followerProgress(1, lag: 0.15) == 1, "滞后进度终点必须是 1")
    precondition(
      SnapLayoutGeometry.followerProgress(0.5, lag: 0.15) < 0.5,
      "滞后进度在中间必须小于主动进度"
    )
  }

  // MARK: - 6. 方向性填充（F-11）

  /// 被守护的行为：左条从右端向左填、中条从中心向两边、右条从左端向右填；
  /// 进度钳制 0...1；进度 0 = 零宽；进度 1 = 恰好覆盖整条。
  private static func testDirectionalFill() {
    // 锚点映射：0=左→trailing（右端起笔），1=中→center，2=右→leading（左端起笔）
    precondition(SnapLayoutGeometry.fillAnchor(forBarIndex: 0) == .trailing, "左条必须右→左填")
    precondition(SnapLayoutGeometry.fillAnchor(forBarIndex: 1) == .center, "中条必须中心向两边")
    precondition(SnapLayoutGeometry.fillAnchor(forBarIndex: 2) == .leading, "右条必须左→右填")

    let bar = CGRect(x: 100, y: 9, width: 128, height: 6)  // 悬停放大后的典型条

    // 右→左（左条）：填充矩形右缘恒贴条右缘，宽度随进度增长
    let trailHalf = SnapLayoutGeometry.fillRect(in: bar, anchor: .trailing, progress: 0.5)
    precondition(trailHalf == CGRect(x: 164, y: 9, width: 64, height: 6), "trailing 半程：右缘贴 maxX=\(bar.maxX)")
    let trailFull = SnapLayoutGeometry.fillRect(in: bar, anchor: .trailing, progress: 1)
    precondition(trailFull == bar, "trailing 满进度必须恰好覆盖整条")

    // 左→右（右条）：填充矩形左缘恒贴条左缘
    let leadHalf = SnapLayoutGeometry.fillRect(in: bar, anchor: .leading, progress: 0.5)
    precondition(leadHalf == CGRect(x: 100, y: 9, width: 64, height: 6), "leading 半程：左缘贴 minX=\(bar.minX)")
    let leadFull = SnapLayoutGeometry.fillRect(in: bar, anchor: .leading, progress: 1)
    precondition(leadFull == bar, "leading 满进度必须恰好覆盖整条")

    // 中心向两边（中条）：中点恒在条中点，两侧对称
    let centerHalf = SnapLayoutGeometry.fillRect(in: bar, anchor: .center, progress: 0.5)
    precondition(centerHalf == CGRect(x: 132, y: 9, width: 64, height: 6), "center 半程：中点对齐=\(bar.midX)")
    precondition(centerHalf.midX == bar.midX, "center 填充中点必须恒等于条中点")
    let centerFull = SnapLayoutGeometry.fillRect(in: bar, anchor: .center, progress: 1)
    precondition(centerFull == bar, "center 满进度必须恰好覆盖整条")

    // 钳制与零进度
    let zero = SnapLayoutGeometry.fillRect(in: bar, anchor: .leading, progress: 0)
    precondition(zero.width == 0, "进度 0 必须零宽（无蓝块闪现）")
    let over = SnapLayoutGeometry.fillRect(in: bar, anchor: .center, progress: 7)
    precondition(over == bar, "进度 >1 必须钳制为整条")
    let negative = SnapLayoutGeometry.fillRect(in: bar, anchor: .trailing, progress: -3)
    precondition(negative.width == 0, "负进度必须钳制为零宽")
  }
}
