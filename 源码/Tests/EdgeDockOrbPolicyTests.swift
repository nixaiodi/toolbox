// Copyright 2026 Toolbox. All rights reserved.
//
// EdgeDockOrbPolicyTests.swift
// 保护 EdgeDock 悬浮球模式的显示条件、半贴边停靠、归一化坐标还原与气泡几何契约。

import CoreGraphics
import Foundation

@main
struct EdgeDockOrbPolicyTests {
  static func main() {
    // 1. 显示条件：只有 floatingOrb 模式且有窗口时才显示悬浮球
    precondition(!EdgeDockOrbPolicy.shouldShowOrb(mode: .lineStrip, sessionCount: 3))
    precondition(!EdgeDockOrbPolicy.shouldShowOrb(mode: .floatingOrb, sessionCount: 0))
    precondition(EdgeDockOrbPolicy.shouldShowOrb(mode: .floatingOrb, sessionCount: 1))
    precondition(EdgeDockOrbPolicy.shouldShowOrb(mode: .floatingOrb, sessionCount: 5))

    // 2. 点击 vs 拖拽判定
    precondition(!EdgeDockOrbPolicy.isDragGesture(distance: 0))
    precondition(!EdgeDockOrbPolicy.isDragGesture(distance: 3.9))
    precondition(EdgeDockOrbPolicy.isDragGesture(distance: 4.0))
    precondition(EdgeDockOrbPolicy.isDragGesture(distance: 18))

    // 3. 位置钳制与左右半贴边
    let screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
    let visible = CGRect(x: 0, y: 40, width: 1920, height: 1015)

    let leftSnap = EdgeDockOrbPolicy.clampedOrbOrigin(
      CGPoint(x: -30, y: 500),
      in: visible,
      snapToEdge: true
    )
    precondition(leftSnap.snappedEdge == .left)
    precondition(leftSnap.origin.x == visible.minX)

    let rightSnap = EdgeDockOrbPolicy.clampedOrbOrigin(
      CGPoint(x: 1900, y: 500),
      in: visible,
      snapToEdge: true
    )
    precondition(rightSnap.snappedEdge == .right)
    precondition(rightSnap.origin.x == visible.maxX - EdgeDockOrbPolicy.orbWindowSize)

    let centerFree = EdgeDockOrbPolicy.clampedOrbOrigin(
      CGPoint(x: 800, y: 500),
      in: visible,
      snapToEdge: true
    )
    precondition(centerFree.snappedEdge == .none)
    precondition(centerFree.origin == CGPoint(x: 800, y: 500))

    // 4. 半贴边静息缩进 & 悬停展开
    let leftRest = EdgeDockOrbPolicy.presentationOrigin(
      baseOrigin: leftSnap.origin,
      snappedEdge: .left,
      screenFrame: screen,
      visibleFrame: visible,
      isActive: false
    )
    precondition(leftRest.x == screen.minX - EdgeDockOrbPolicy.edgePeekInset)

    let leftActive = EdgeDockOrbPolicy.presentationOrigin(
      baseOrigin: leftSnap.origin,
      snappedEdge: .left,
      screenFrame: screen,
      visibleFrame: visible,
      isActive: true
    )
    precondition(leftActive.x == visible.minX)

    // 5. 归一化坐标往返（跨屏迁移）
    let sample = CGPoint(x: 1420, y: 610)
    let norm = EdgeDockOrbPolicy.normalizedPosition(origin: sample, in: visible)
    let secondVisible = CGRect(x: 1920, y: 0, width: 1440, height: 875)
    let mapped = EdgeDockOrbPolicy.origin(fromNormalized: norm.rx, ry: norm.ry, in: secondVisible)
    precondition(mapped.x >= secondVisible.minX && mapped.x <= secondVisible.maxX - EdgeDockOrbPolicy.orbWindowSize)
    precondition(mapped.y >= secondVisible.minY && mapped.y <= secondVisible.maxY - EdgeDockOrbPolicy.orbWindowSize)

    // 6. 气泡几何不越界（左边缘向右展开、右边缘向左展开、上下极端位置自动钳制）
    let leftOrb = CGRect(x: 0, y: 40, width: EdgeDockOrbPolicy.orbWindowSize, height: EdgeDockOrbPolicy.orbWindowSize)
    let bLeft = EdgeDockOrbPolicy.bubbleFrame(orbFrame: leftOrb, snappedEdge: .left, itemCount: 3, visibleFrame: visible)
    precondition(bLeft.minX > leftOrb.maxX, "左贴边悬浮球的气泡应向右展开")
    precondition(bLeft.minY >= visible.minY + 8 && bLeft.maxY <= visible.maxY - 8, "气泡纵坐标不能出屏")

    let rightOrb = CGRect(
      x: visible.maxX - EdgeDockOrbPolicy.orbWindowSize,
      y: visible.maxY - EdgeDockOrbPolicy.orbWindowSize,
      width: EdgeDockOrbPolicy.orbWindowSize,
      height: EdgeDockOrbPolicy.orbWindowSize
    )
    let bRight = EdgeDockOrbPolicy.bubbleFrame(orbFrame: rightOrb, snappedEdge: .right, itemCount: 8, visibleFrame: visible)
    precondition(bRight.maxX < rightOrb.minX, "右贴边悬浮球的气泡应向左展开")
    precondition(bRight.maxY <= visible.maxY - 8 && bRight.minY >= visible.minY + 8, "顶部贴边气泡不能超出屏幕上缘")

    // 7. 多屏拼接内侧接缝禁止半贴边缩进
    let leftScreen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
    let rightScreen = CGRect(x: 1920, y: 0, width: 1440, height: 900)
    let leftAllow = EdgeDockOrbPolicy.allowedEdgePeeks(for: leftScreen, allScreenFrames: [leftScreen, rightScreen])
    let rightAllow = EdgeDockOrbPolicy.allowedEdgePeeks(for: rightScreen, allScreenFrames: [leftScreen, rightScreen])
    precondition(leftAllow.allowLeft && !leftAllow.allowRight, "双屏左屏右侧是内侧接缝，不能半贴边")
    precondition(!rightAllow.allowLeft && rightAllow.allowRight, "双屏右屏左侧是内侧接缝，不能半贴边")

    let innerSeam = EdgeDockOrbPolicy.presentationOrigin(
      baseOrigin: CGPoint(x: 1920 - EdgeDockOrbPolicy.orbWindowSize, y: 400),
      snappedEdge: .right,
      screenFrame: leftScreen,
      visibleFrame: leftScreen,
      isActive: false,
      allowLeftPeek: leftAllow.allowLeft,
      allowRightPeek: leftAllow.allowRight
    )
    precondition(innerSeam.x == leftScreen.maxX - EdgeDockOrbPolicy.orbWindowSize, "内侧接缝静息态不得探入右屏")

    // 8. 左侧有系统 Dock 时，静息态不得跳进系统 Dock 造成乒乓震荡
    let leftDockVisible = CGRect(x: 68, y: 0, width: 1852, height: 1055)
    let leftWithDockRest = EdgeDockOrbPolicy.presentationOrigin(
      baseOrigin: CGPoint(x: 68, y: 400),
      snappedEdge: .left,
      screenFrame: screen,
      visibleFrame: leftDockVisible,
      isActive: false
    )
    precondition(leftWithDockRest.x == leftDockVisible.minX, "左侧存在系统 Dock 时静息态应停在 visibleFrame.minX")

    // 9. 气泡已展开时保持顶部锚点，连续删除不位移
    let firstOpen = EdgeDockOrbPolicy.bubbleFrame(orbFrame: leftOrb, snappedEdge: .left, itemCount: 4, visibleFrame: visible)
    let afterDelete = EdgeDockOrbPolicy.bubbleFrame(
      orbFrame: leftOrb,
      snappedEdge: .left,
      itemCount: 3,
      visibleFrame: visible,
      preferredTopY: firstOpen.maxY
    )
    precondition(abs(afterDelete.maxY - firstOpen.maxY) < 0.01, "连续删行时气泡顶部坐标应保持锚定")

    // 10. 吸附锚点落位（外接屏右边缘 + 靠近底边时自动钳制进 visibleFrame）
    let extVisible = CGRect(x: 1920, y: 24, width: 1440, height: 850)
    let anchorRight = EdgeDockOrbPolicy.orbOriginForDockAnchor(
      edge: "right",
      anchorY: 620,
      visibleFrame: extVisible,
      allowLeftSnap: false,
      allowRightSnap: true
    )
    precondition(anchorRight.snappedEdge == .right)
    precondition(anchorRight.origin.x == extVisible.maxX - EdgeDockOrbPolicy.orbWindowSize)
    precondition(abs(anchorRight.origin.y - (620 - EdgeDockOrbPolicy.orbWindowSize / 2)) < 0.01)

    let anchorClampedBottom = EdgeDockOrbPolicy.orbOriginForDockAnchor(
      edge: "right",
      anchorY: -100,
      visibleFrame: extVisible,
      allowLeftSnap: false,
      allowRightSnap: true
    )
    precondition(anchorClampedBottom.origin.y == extVisible.minY)

    print("EDGE_DOCK_ORB_POLICY_OK")
  }
}
