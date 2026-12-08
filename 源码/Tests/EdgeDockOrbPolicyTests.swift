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

    print("EDGE_DOCK_ORB_POLICY_OK")
  }
}
