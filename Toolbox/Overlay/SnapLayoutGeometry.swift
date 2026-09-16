// Copyright 2026 Toolbox. All rights reserved.
//
// SnapLayoutGeometry.swift
// 排列三条线条的**唯一**几何来源：绘制与命中检测共用同一套公式。
//
// 起因（2026-09-10 问题1-C）：此前 `SnapLayoutsOverlayView` 的 `draw` 与
// `optionAtPoint` 各写一份几何，且命中矩形用的是**默认（未动画）**位置。
// 条放大到 128pt 后（默认 80pt），两端各约 6pt 落进**邻线**的命中矩形、
// 再靠外约 8pt 落进任何矩形之外 → 悬停放大条两端会"跳线"或"抖动"
// （判成邻线 / 判成 nil 导致缩放动画来回抽动）。
//
// 现在统一由本文件计算：给定容器宽度 + 各条的动画状态 → 每条的实际矩形；
// 命中检测直接用这组矩形（含余量），重叠时取中心最近者、并优先保持当前悬停项。

import CoreGraphics

enum SnapLayoutGeometry {

  /// 尺寸常量（点），与视觉设计一致。
  struct Metrics: Equatable {
    var segmentWidth: CGFloat = 80      // 默认条宽（缩小态）
    var segmentGap: CGFloat = 28        // 条间距
    var segmentHeight: CGFloat = 6      // 条高
    var extendTarget: CGFloat = 1.6     // 悬停条宽度倍率（80 → 128）
    var shrinkTarget: CGFloat = 0.75    // 非活动条宽度倍率（80 → 60）
    var hitMarginX: CGFloat = 10        // 命中区水平余量
    var hitMarginY: CGFloat = 22        // 命中区垂直余量（条只有 6pt 高，放宽落点）
    var followerLag: CGFloat = 0.15     // 非活动条的收缩滞后（占动画时长的比例）

    static let standard = Metrics()
  }

  /// 单条动画状态（线性时间进度，缓动在几何里统一施加）。
  struct BarState: Equatable {
    var appearScale: CGFloat = 1     // 出现动画缩放（0.6 → 1）
    var extendProgress: CGFloat = 0  // 悬停延伸的线性进度（0 → 1）

    static let idle = BarState()
  }

  /// 计算三条线条在给定容器宽度下的实际矩形（视图坐标，原点左下）。
  /// - Parameters:
  ///   - containerWidth: 视图宽度
  ///   - containerHeight: 视图高度（用于垂直居中）
  ///   - states: 每条的状态，顺序即索引（0=左 1=中 2=右）
  ///   - hovered: 当前悬停索引，nil 表示无
  static func frames(
    containerWidth: CGFloat,
    containerHeight: CGFloat,
    states: [BarState],
    hovered: Int?,
    metrics: Metrics = .standard
  ) -> [CGRect] {
    let count = states.count
    guard count > 0 else { return [] }

    let totalContentWidth = CGFloat(count) * metrics.segmentWidth + CGFloat(count - 1) * metrics.segmentGap
    let startX = (containerWidth - totalContentWidth) / 2
    let y = (containerHeight - metrics.segmentHeight) / 2

    // 活动条的缓动进度（ease-out），非活动条用滞后一点的进度跟随
    let activeEased = hovered.flatMap { index -> CGFloat? in
      guard index >= 0, index < count else { return nil }
      return easeOutCubic(clamp01(states[index].extendProgress))
    } ?? 0
    let followerEased = followerProgress(activeEased, lag: metrics.followerLag)

    let extendPixels = metrics.segmentWidth * (metrics.extendTarget - 1) * activeEased

    return states.enumerated().map { index, state in
      let isActive = (hovered == index)
      let appear = state.appearScale

      let widthScale: CGFloat
      if hovered != nil {
        widthScale = isActive
          ? 1 + (metrics.extendTarget - 1) * activeEased
          : 1 - (1 - metrics.shrinkTarget) * followerEased
      } else {
        // 无悬停：从收缩态回到默认（用本条自己的进度收尾）
        let eased = easeOutCubic(clamp01(state.extendProgress))
        widthScale = metrics.shrinkTarget + (1 - metrics.shrinkTarget) * (1 - eased)
      }

      let barW = max(round(metrics.segmentWidth * widthScale * appear), 2)
      let barH = max(round(metrics.segmentHeight * appear), 1)

      let defaultCenterX = startX + CGFloat(index) * (metrics.segmentWidth + metrics.segmentGap) + metrics.segmentWidth / 2

      // 等距偏移：活动条延伸 E 像素时，其他条各偏移 E/2 保持间距相等
      let shift: CGFloat
      if let hovered {
        if index == hovered {
          shift = 0
        } else {
          let offset = extendPixels * appear / 2
          shift = index < hovered ? -offset : offset
        }
      } else {
        shift = 0
      }

      let centerX = round(defaultCenterX + shift)
      let rectX = round(centerX - barW / 2)
      let rectY = round(y + (metrics.segmentHeight - barH) / 2)
      return CGRect(x: rectX, y: rectY, width: barW, height: barH)
    }
  }

  /// 命中检测：返回命中的索引。
  /// 规则：先看各条的矩形（按 `hitMarginX/Y` 放宽）——命中多条时取**中心最近**的；
  /// 再在没有任何矩形命中时，若当前有悬停项且点在它的延长范围内，保持悬停
  /// （避免鼠标在动画边界上反复进出导致抖动）。
  static func hitIndex(
    point: CGPoint,
    frames: [CGRect],
    currentHover: Int?,
    metrics: Metrics = .standard
  ) -> Int? {
    guard !frames.isEmpty else { return nil }

    var best: (index: Int, distance: CGFloat)?
    for (index, frame) in frames.enumerated() {
      let hit = frame.insetBy(dx: -metrics.hitMarginX, dy: -metrics.hitMarginY)
      guard hit.contains(point) else { continue }
      let center = CGPoint(x: frame.midX, y: frame.midY)
      let distance = hypot(point.x - center.x, point.y - center.y)
      if let current = best {
        // 距离更近者优先；平手时保持当前悬停项，避免边界抖动
        if distance < current.distance - 0.001 {
          best = (index, distance)
        } else if abs(distance - current.distance) <= 0.001, index == currentHover {
          best = (index, distance)
        }
      } else {
        best = (index, distance)
      }
    }
    return best?.index
  }

  // MARK: - 方向性填充（F-11，纯函数）

  /// 悬停填充的锚点：填充从锚点向另一端生长。
  /// 语义：填充流向 = 该条代表的贴靠方向（左条贴左缘→向左填；右条贴右缘→向右填；中条=全屏→对称）。
  enum FillAnchor {
    case leading    // 从左端向右填（右条）
    case trailing   // 从右端向左填（左条）
    case center     // 从中心向两边（中条）
  }

  /// 条索引 → 填充锚点（0=左 1=中 2=右）。
  static func fillAnchor(forBarIndex index: Int) -> FillAnchor {
    switch index {
    case 0: return .trailing
    case 1: return .center
    default: return .leading
    }
  }

  /// 在条矩形内按进度计算填充子矩形（进度钳制到 0...1，进度 0 = 零宽）。
  /// 只做矩形运算，不关心颜色/辉光；调用方负责 clip 圆角。
  static func fillRect(in bar: CGRect, anchor: FillAnchor, progress: CGFloat) -> CGRect {
    let p = clamp01(progress)
    let w = bar.width * p
    switch anchor {
    case .leading:
      return CGRect(x: bar.minX, y: bar.minY, width: w, height: bar.height)
    case .trailing:
      return CGRect(x: bar.maxX - w, y: bar.minY, width: w, height: bar.height)
    case .center:
      return CGRect(x: bar.midX - w / 2, y: bar.minY, width: w, height: bar.height)
    }
  }

  // MARK: - 缓动

  static func easeOutCubic(_ t: CGFloat) -> CGFloat {
    1 - pow(1 - clamp01(t), 3)
  }

  /// 滞后跟随：活动条进度为 t 时，非活动条使用略微滞后的进度，
  /// 让"放大 + 两侧退让"看起来有主次（无额外状态，纯函数）。
  static func followerProgress(_ activeProgress: CGFloat, lag: CGFloat) -> CGFloat {
    guard lag > 0, lag < 1 else { return activeProgress }
    return clamp01((activeProgress - lag) / (1 - lag))
  }

  private static func clamp01(_ value: CGFloat) -> CGFloat {
    min(max(value, 0), 1)
  }
}
