// Copyright 2026 Toolbox. All rights reserved.
//
// EdgeDockOrbPolicy.swift
// EdgeDock 悬浮球与气泡菜单的纯逻辑与几何契约（门禁保护）。

import CoreGraphics
import Foundation

/// 窗口吸附展示模式
enum EdgeDockDisplayMode: String, CaseIterable {
  case lineStrip = "lineStrip"
  case floatingOrb = "floatingOrb"

  static func from(_ raw: String?) -> EdgeDockDisplayMode {
    guard let raw, let mode = EdgeDockDisplayMode(rawValue: raw) else {
      return .lineStrip
    }
    return mode
  }
}

/// 悬浮球贴边停靠侧
enum EdgeDockOrbSnapEdge: String, Codable, Equatable {
  case none
  case left
  case right
}

/// 悬浮球几何与交互策略（纯函数，不依赖 AppKit 窗口实例）
enum EdgeDockOrbPolicy {

  /// 悬浮球窗口总宽高（含内部徽章与悬停呼吸留白）
  static let orbWindowSize: CGFloat = 52
  /// 球体视觉直径
  static let orbBodySize: CGFloat = 38
  /// 半贴边静息态向屏幕外侧缩进的像素（露出一半以上易点击与拖拽）
  static let edgePeekInset: CGFloat = 16
  /// 距屏幕左右边缘 <= 该值时触发轻贴边吸附
  static let edgeSnapThreshold: CGFloat = 24
  /// 拖拽与点击的移动距离分界阈值（pt）
  static let dragDistanceThreshold: CGFloat = 4
  /// 悬浮球默认停靠距边缘的纵向比例（0=底部，1=顶部，0.5=居中）
  static let defaultVerticalRatio: CGFloat = 0.56

  // MARK: - 气泡布局常量

  static let bubbleWidth: CGFloat = 252
  static let bubbleRowHeight: CGFloat = 46
  static let bubbleHeaderHeight: CGFloat = 30
  static let bubbleVerticalPadding: CGFloat = 8
  static let bubbleGapFromOrb: CGFloat = 10
  static let maxVisibleRows: Int = 6

  /// 是否应展示悬浮球：仅在悬浮球模式且至少有 1 个吸附窗口时展示
  static func shouldShowOrb(mode: EdgeDockDisplayMode, sessionCount: Int) -> Bool {
    mode == .floatingOrb && sessionCount > 0
  }

  /// 判断鼠标按压位移是否属于拖拽（而非点击）
  static func isDragGesture(distance: CGFloat) -> Bool {
    distance >= dragDistanceThreshold
  }

  /// 判断某块屏的左右外沿是否允许半贴边缩进（多屏拼接内侧接缝禁止探入相邻屏幕）
  static func allowedEdgePeeks(
    for screenFrame: CGRect,
    allScreenFrames: [CGRect]
  ) -> (allowLeft: Bool, allowRight: Bool) {
    guard allScreenFrames.count > 1 else {
      return (true, true)
    }
    let globalMinX = allScreenFrames.map(\.minX).min() ?? screenFrame.minX
    let globalMaxX = allScreenFrames.map(\.maxX).max() ?? screenFrame.maxX
    let tolerance: CGFloat = 5
    return (
      allowLeft: abs(screenFrame.minX - globalMinX) <= tolerance,
      allowRight: abs(screenFrame.maxX - globalMaxX) <= tolerance
    )
  }

  /// 计算悬浮球在指定屏幕可见区内的钳制原点及贴边归属
  static func clampedOrbOrigin(
    _ origin: CGPoint,
    in visibleFrame: CGRect,
    snapToEdge: Bool,
    allowLeftSnap: Bool = true,
    allowRightSnap: Bool = true
  ) -> (origin: CGPoint, snappedEdge: EdgeDockOrbSnapEdge) {
    let size = orbWindowSize
    let minX = visibleFrame.minX
    let maxX = max(minX, visibleFrame.maxX - size)
    let minY = visibleFrame.minY
    let maxY = max(minY, visibleFrame.maxY - size)

    var x = min(max(origin.x, minX), maxX)
    let y = min(max(origin.y, minY), maxY)
    var snapped: EdgeDockOrbSnapEdge = .none

    if snapToEdge {
      if allowLeftSnap, x - minX <= edgeSnapThreshold {
        x = minX
        snapped = .left
      } else if allowRightSnap, maxX - x <= edgeSnapThreshold {
        x = maxX
        snapped = .right
      }
    }

    return (CGPoint(x: x, y: y), snapped)
  }

  /// 计算悬浮球静息态 / 悬停展开态的实际窗口原点（半贴边时静息态向外缩进 edgePeekInset；
  /// 若该侧被系统 Dock 占用或属于多屏内侧接缝，则停在可见区内避免跨屏撕裂与乒乓震荡）
  static func presentationOrigin(
    baseOrigin: CGPoint,
    snappedEdge: EdgeDockOrbSnapEdge,
    screenFrame: CGRect,
    visibleFrame: CGRect,
    isActive: Bool,
    allowLeftPeek: Bool = true,
    allowRightPeek: Bool = true
  ) -> CGPoint {
    let clamped = clampedOrbOrigin(baseOrigin, in: visibleFrame, snapToEdge: false).origin
    guard !isActive else {
      return clamped
    }
    let systemDockInsetTolerance: CGFloat = 4
    switch snappedEdge {
    case .left:
      let hasNoSideDock = abs(visibleFrame.minX - screenFrame.minX) <= systemDockInsetTolerance
      guard allowLeftPeek, hasNoSideDock else {
        return CGPoint(x: visibleFrame.minX, y: clamped.y)
      }
      return CGPoint(x: screenFrame.minX - edgePeekInset, y: clamped.y)
    case .right:
      let hasNoSideDock = abs(screenFrame.maxX - visibleFrame.maxX) <= systemDockInsetTolerance
      guard allowRightPeek, hasNoSideDock else {
        return CGPoint(x: max(visibleFrame.minX, visibleFrame.maxX - orbWindowSize), y: clamped.y)
      }
      return CGPoint(x: screenFrame.maxX - orbWindowSize + edgePeekInset, y: clamped.y)
    case .none:
      return clamped
    }
  }

  /// 默认初始悬浮球位置（根据首次吸附边缘放在对应侧安全位置）
  static func defaultOrbOrigin(edge: String, visibleFrame: CGRect) -> (origin: CGPoint, snappedEdge: EdgeDockOrbSnapEdge) {
    let y = visibleFrame.minY + max(0, visibleFrame.height - orbWindowSize) * defaultVerticalRatio
    if edge == "left" {
      return (CGPoint(x: visibleFrame.minX, y: y), .left)
    }
    return (CGPoint(x: max(visibleFrame.minX, visibleFrame.maxX - orbWindowSize), y: y), .right)
  }

  /// 根据窗口吸附时的边缘与松手纵坐标计算悬浮球落位（钳制在 visibleFrame 内）
  static func orbOriginForDockAnchor(
    edge: String,
    anchorY: CGFloat,
    visibleFrame: CGRect,
    allowLeftSnap: Bool = true,
    allowRightSnap: Bool = true
  ) -> (origin: CGPoint, snappedEdge: EdgeDockOrbSnapEdge) {
    let x = (edge == "left") ? visibleFrame.minX : max(visibleFrame.minX, visibleFrame.maxX - orbWindowSize)
    let rawOrigin = CGPoint(x: x, y: anchorY - orbWindowSize / 2)
    return clampedOrbOrigin(
      rawOrigin,
      in: visibleFrame,
      snapToEdge: true,
      allowLeftSnap: allowLeftSnap,
      allowRightSnap: allowRightSnap
    )
  }

  /// 坐标归一化（用于跨屏或重启后按比例还原）
  static func normalizedPosition(origin: CGPoint, in visibleFrame: CGRect) -> (rx: CGFloat, ry: CGFloat) {
    let spanW = max(1, visibleFrame.width - orbWindowSize)
    let spanH = max(1, visibleFrame.height - orbWindowSize)
    let rx = min(max((origin.x - visibleFrame.minX) / spanW, 0), 1)
    let ry = min(max((origin.y - visibleFrame.minY) / spanH, 0), 1)
    return (rx, ry)
  }

  /// 将归一化坐标映射回目标屏幕可见区
  static func origin(fromNormalized rx: CGFloat, ry: CGFloat, in visibleFrame: CGRect) -> CGPoint {
    let clampedRx = min(max(rx, 0), 1)
    let clampedRy = min(max(ry, 0), 1)
    let spanW = max(0, visibleFrame.width - orbWindowSize)
    let spanH = max(0, visibleFrame.height - orbWindowSize)
    return CGPoint(
      x: visibleFrame.minX + clampedRx * spanW,
      y: visibleFrame.minY + clampedRy * spanH
    )
  }

  /// 气泡内容总高度（含表头、上下边距与滚动上限）
  static func bubbleHeight(itemCount: Int) -> CGFloat {
    let rows = max(1, min(itemCount, maxVisibleRows))
    return bubbleHeaderHeight + CGFloat(rows) * bubbleRowHeight + bubbleVerticalPadding
  }

  /// 计算气泡窗口 Frame：优先放在悬浮球靠屏幕内侧一侧，且完全钳制在 visibleFrame 内；
  /// 若传入 `preferredTopY`（气泡已打开期间增删行），优先锚定顶部 Y，避免连续点击 `×` 时行位置上下漂移。
  static func bubbleFrame(
    orbFrame: CGRect,
    snappedEdge: EdgeDockOrbSnapEdge,
    itemCount: Int,
    visibleFrame: CGRect,
    preferredTopY: CGFloat? = nil
  ) -> CGRect {
    let width = bubbleWidth
    let height = min(bubbleHeight(itemCount: itemCount), max(120, visibleFrame.height - 16))

    let preferRight: Bool
    switch snappedEdge {
    case .left:
      preferRight = true
    case .right:
      preferRight = false
    case .none:
      preferRight = orbFrame.midX < visibleFrame.midX
    }

    var x = preferRight
      ? (orbFrame.maxX + bubbleGapFromOrb)
      : (orbFrame.minX - bubbleGapFromOrb - width)

    // 如果首选一侧放不下，则翻转到另一侧；仍超出则钳制到可见区内
    if preferRight, x + width > visibleFrame.maxX - 8 {
      let flipped = orbFrame.minX - bubbleGapFromOrb - width
      if flipped >= visibleFrame.minX + 8 { x = flipped }
    } else if !preferRight, x < visibleFrame.minX + 8 {
      let flipped = orbFrame.maxX + bubbleGapFromOrb
      if flipped + width <= visibleFrame.maxX - 8 { x = flipped }
    }
    x = min(max(x, visibleFrame.minX + 8), max(visibleFrame.minX + 8, visibleFrame.maxX - width - 8))

    // 纵向默认与悬浮球中心对齐；若传入 preferredTopY 则保持上沿锚点
    var y = (preferredTopY != nil)
      ? (preferredTopY! - height)
      : (orbFrame.midY - height / 2)
    let minY = visibleFrame.minY + 8
    let maxY = max(minY, visibleFrame.maxY - height - 8)
    y = min(max(y, minY), maxY)

    return CGRect(x: x, y: y, width: width, height: height)
  }
}
