// Copyright 2026 Toolbox. All rights reserved.
//
// WindowVisibilityPolicy.swift
// 「窗口是否实际上看不见」的判定与"拉回可见区"的目标位置计算（纯函数，可回归测试）。
//
// 背景（2026-09-10 用户实测）：窗口在外接屏被 EdgeDock 停放（右边缘 maxX-1，
// 只剩 1pt 宽的缝、且 alpha=0.01）；拔掉外接屏 → 迁移到内建屏；用户在内建屏
// 解除吸附；再接回外接屏时，macOS 会把窗口"还原"到它记住的停放位置——也就是
// 外接屏右边缘之外。此时 EdgeDock 已无该 session（既没有线条可点），窗口又
// 停在屏幕外，用户很难发现它。
//
// 这里只做纯几何判定，实际救援由 EdgeDockCoordinator 执行（见 rescueParkedWindows）。

import CoreGraphics
import Foundation

enum WindowVisibilityPolicy {

  /// 可见边长阈值（pt）：窗口与任一屏幕的交集在两个方向都达到该值，才算"用户看得见"。
  /// 取 40：EdgeDock 的停放位只剩 1pt 宽的缝，完全屏外是 0；而用户手动摆出的
  /// 窗口即使贴边通常也远大于 40pt，不会误判。
  static let minimumVisibleSide: CGFloat = 40

  /// 窗口是否事实上不可见（完全在屏幕外，或只剩一条细缝）。
  static func isEffectivelyOffscreen(windowFrame: CGRect, screenFrames: [CGRect]) -> Bool {
    guard windowFrame.width > 0, windowFrame.height > 0 else { return true }
    for screen in screenFrames {
      let inter = windowFrame.intersection(screen)
      if !inter.isNull, inter.width >= minimumVisibleSide, inter.height >= minimumVisibleSide {
        return false
      }
    }
    return true
  }

  /// 把窗口拉回"最近屏幕"的可见区，返回新的原点（尺寸不变）。
  /// - 选择与窗口中心最近的屏幕（用点到矩形的距离，窗口跨越两块屏时取更近的那块）；
  /// - 原点钳制进该屏的 visibleFrame；窗口比屏幕还大时钳到左上角，保证标题栏可达。
  static func rescueOrigin(windowFrame: CGRect, visibleFrames: [CGRect]) -> CGPoint? {
    guard !visibleFrames.isEmpty else { return nil }
    let center = CGPoint(x: windowFrame.midX, y: windowFrame.midY)
    guard let vf = visibleFrames.min(by: { distance(from: $0, to: center) < distance(from: $1, to: center) }) else {
      return nil
    }
    let w = min(windowFrame.width, vf.width)
    let h = min(windowFrame.height, vf.height)
    let x = max(vf.minX, min(windowFrame.origin.x, vf.maxX - w))
    let y = max(vf.minY, min(windowFrame.origin.y, vf.maxY - h))
    return CGPoint(x: x, y: y)
  }

  /// 点到矩形的最短距离（点在矩形内为 0）
  private static func distance(from rect: CGRect, to point: CGPoint) -> CGFloat {
    let clamped = CGPoint(
      x: min(max(point.x, rect.minX), rect.maxX),
      y: min(max(point.y, rect.minY), rect.maxY)
    )
    return hypot(point.x - clamped.x, point.y - clamped.y)
  }
}
