// Copyright 2026 Toolbox. All rights reserved.
//
// ClotheslineLayoutPolicy.swift
// 晾衣绳容量淘汰、分页加载、视口裁剪、Pin 绳结分区与抛物线几何纯逻辑

import CoreGraphics
import Foundation

/// 用于布局/淘汰计算的轻量条目快照
struct ClotheslineSlotItem: Equatable {
  let id: UUID
  let isPinned: Bool
  let createdAt: Date
}

/// 分页切片结果（默认加载最新 50 条，点击加载更多每次递增 50 条）
struct ClotheslinePageSlice: Equatable {
  /// 供晾衣绳当前展示的条目下标范围（对应已排序 items 的子集）
  let visibleItems: [ClotheslineSlotItem]
  /// 未加载的更早历史条目数量（> 0 时在最左端尽头展示「加载更多」）
  let hiddenOlderCount: Int
}

enum ClotheslineLayoutPolicy {

  static let ropeTop: CGFloat = 10
  static let pinAbove: CGFloat = 9.5
  static let cardWidth: CGFloat = 148
  static let cardSpacing: CGFloat = cardWidth + 22
  static let photoMaxHeight: CGFloat = 104
  static let panelHeight: CGFloat = photoMaxHeight + 108

  /// 分页默认加载条数与每次递增步长
  static let defaultPageSize = 50
  static let loadMoreStep = 50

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

  /// 分页切片：Pin 项全保留在左侧，未 Pin 历史项默认从最新端往前加载 `loadedLimit` 条
  static func pageSlice(
    items: [ClotheslineSlotItem],
    loadedLimit: Int,
    isSearching: Bool
  ) -> ClotheslinePageSlice {
    if isSearching {
      return ClotheslinePageSlice(visibleItems: items, hiddenOlderCount: 0)
    }
    let pinned = items.filter(\.isPinned)
    let loose = items.filter { !$0.isPinned }
    let limit = max(defaultPageSize, loadedLimit)
    if loose.count <= limit {
      return ClotheslinePageSlice(visibleItems: pinned + loose, hiddenOlderCount: 0)
    }
    let slice = Array(loose.suffix(limit))
    return ClotheslinePageSlice(
      visibleItems: pinned + slice,
      hiddenOlderCount: loose.count - slice.count
    )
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

  /// 视口裁剪：返回当前屏幕可见缓冲区间内需要渲染的卡片索引，避免几十上百条时全量渲染耗电/卡顿
  static func visibleRenderIndices(
    count: Int,
    width: CGFloat,
    visibleCount: Int,
    scrollOffset: CGFloat,
    pinnedCount: Int
  ) -> [Int] {
    guard count > 0 else { return [] }
    let minVisibleX = -cardWidth
    let maxVisibleX = width + cardWidth
    var result: [Int] = []
    result.reserveCapacity(min(count, visibleCount + 4))
    for index in 0..<count {
      let x = cardCenterX(
        index: index,
        count: count,
        width: width,
        visibleCount: visibleCount,
        scrollOffset: scrollOffset,
        pinnedCount: pinnedCount
      )
      if x >= minVisibleX && x <= maxVisibleX {
        result.append(index)
      }
    }
    return result
  }

  /// 最大可滚动偏移量（确保滑到最左端时还能为「加载更多」挂牌留出空间）
  static func maxScrollOffset(
    totalCount: Int,
    pinnedCount: Int,
    visibleCount: Int,
    hasMoreOlderItems: Bool
  ) -> CGFloat {
    let looseCount = max(0, totalCount - pinnedCount)
    let anchoredPinned = (pinnedCount > 0 && pinnedCount < visibleCount - 1) ? pinnedCount : 0
    let visibleLoose = max(1, visibleCount - anchoredPinned)
    let extraSlots = hasMoreOlderItems ? 1 : 0
    return CGFloat(max(0, looseCount - visibleLoose + extraSlots)) * cardSpacing
  }

  /// 将滚动事件映射为水平位移：
  /// - 触控板水平滑：`scrollingDeltaX` 直接主导（右拉看左侧旧历史）
  /// - 鼠标垂直滚轮：`-scrollingDeltaY` 映射（向下滚翻看左侧旧历史，向上滚回到右侧最新）
  static func horizontalScrollDelta(
    deltaX: CGFloat,
    deltaY: CGFloat,
    hasPreciseDeltas: Bool
  ) -> CGFloat {
    let raw: CGFloat = abs(deltaX) >= abs(deltaY) ? deltaX : -deltaY
    return hasPreciseDeltas ? raw : raw * 42
  }

  /// 按规则重排（Pin 项置左，普通项按时间升序在右——最新在最右端）并执行容量淘汰。
  /// Pin 项绝不被容量自动挤掉；超出 maxItems 时淘汰最旧的非 Pin 项。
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
