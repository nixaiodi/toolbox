// Copyright 2026 Toolbox. All rights reserved.
//
// ClotheslineLayoutPolicy.swift
// 晾衣绳容量淘汰、Pin 绳结分区与抛物线几何纯逻辑（参考 tendedero）

import CoreGraphics
import Foundation

/// 用于布局/淘汰计算的轻量条目快照
struct ClotheslineSlotItem: Equatable {
  let id: UUID
  let isPinned: Bool
  let createdAt: Date
}

enum ClotheslineLayoutPolicy {

  static let ropeTop: CGFloat = 10
  static let pinAbove: CGFloat = 9.5
  static let cardWidth: CGFloat = 148
  static let cardSpacing: CGFloat = cardWidth + 22
  static let photoMaxHeight: CGFloat = 104
  static let panelHeight: CGFloat = photoMaxHeight + 108

  /// 绳索抛物线自然下垂量
  static func sag(width: CGFloat) -> CGFloat {
    min(30, max(0, width) * 0.018)
  }

  /// 指定 X 坐标处的绳索 Y 值（视图坐标，原点在面板顶部）
  static func ropeY(x: CGFloat, width: CGFloat) -> CGFloat {
    guard width > 0 else { return ropeTop }
    let f = x / width
    return ropeTop + 4 * sag(width: width) * f * (1 - f)
  }

  /// 屏幕可完整容纳的卡片数
  static func visibleCapacity(forScreenWidth width: CGFloat) -> Int {
    max(4, Int(floor(max(0, width - 160) / cardSpacing)))
  }

  /// 计算卡片中心 X 坐标（支持 Pin 固定在左侧，未 Pin 流在右侧滚动）
  static func cardCenterX(
    index: Int,
    count: Int,
    width: CGFloat,
    visibleCount: Int,
    scrollOffset: CGFloat,
    pinnedCount: Int
  ) -> CGFloat {
    if count > visibleCount {
      let newest = width / 2 + CGFloat(visibleCount - 1) * cardSpacing / 2
      if pinnedCount > 0, pinnedCount < visibleCount - 1, index < pinnedCount {
        return newest - CGFloat(visibleCount - 1 - index) * cardSpacing
      }
      return newest - CGFloat(count - 1 - index) * cardSpacing + scrollOffset
    }
    let gaps = CGFloat(max(count - 1, 0))
    let step = gaps > 0 ? min(cardSpacing, max(0, width - 180) / gaps) : cardSpacing
    return width / 2 - gaps * step / 2 + CGFloat(index) * step
  }

  /// 按规则重排（Pin 项置左，普通项按时间升序在右——最新在最右端）并执行容量淘汰。
  /// Pin 项绝不被容量自动挤掉；超出 maxItems 时淘汰最旧的非 Pin 项。
  /// - Returns: (保留后的顺序列表, 被淘汰项 ID 列表)
  static func normalizeAndPrune(
    items: [ClotheslineSlotItem],
    maxItems: Int
  ) -> (kept: [ClotheslineSlotItem], evictedIDs: [UUID]) {
    let limit = max(1, maxItems)
    let pinned = items.filter(\.isPinned)
    var loose = items.filter { !$0.isPinned }

    var evicted: [UUID] = []
    while pinned.count + loose.count > limit, !loose.isEmpty {
      let dropped = loose.removeFirst()
      evicted.append(dropped.id)
    }
    return (pinned + loose, evicted)
  }
}
