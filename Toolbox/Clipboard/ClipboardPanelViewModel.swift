// Copyright 2026 Toolbox. All rights reserved.
//
// ClipboardPanelViewModel.swift
// 剪切板面板视图模型（F1）
//
// 持有当前分类筛选、条目列表与键盘选中态；数据来自 ClipboardStore。
// 选中态以 contentHash 为标识（而非下标）：列表置顶位移时选中行保持稳定，
// 也避免 SwiftUI 行身份随下标变化引发的整表重建。

import Foundation
import Combine

/// 剪切板面板分类筛选
enum ClipboardFilter: String, CaseIterable, Identifiable {
  case all
  case text
  case image
  case link

  var id: String { rawValue }

  var title: String {
    switch self {
    case .all: return "全部"
    case .text: return "文本"
    case .image: return "图片"
    case .link: return "链接"
    }
  }

  /// nil 表示不过滤（全部）
  var category: ClipboardItem.Category? {
    switch self {
    case .all: return nil
    case .text: return .text
    case .image: return .image
    case .link: return .link
    }
  }
}

/// 面板视图模型
final class ClipboardPanelViewModel: ObservableObject {

  @Published private(set) var items: [ClipboardItem] = []
  @Published var filter: ClipboardFilter = .all {
    didSet {
      guard oldValue != filter else { return }
      reload()
    }
  }
  /// 键盘/悬停选中的条目哈希（nil = 未选中）
  @Published private(set) var selectedHash: String?

  private let store: ClipboardStore
  private let settingsService: SettingsService

  init(store: ClipboardStore, settingsService: SettingsService) {
    self.store = store
    self.settingsService = settingsService
  }

  // MARK: - 数据

  func reload() {
    store.fetch(category: filter.category, limit: settingsService.clipboardMaxItems) { [weak self] results in
      guard let self else { return }
      self.items = results
      // 默认选中最新一条；结果变化时若原选中项仍在列表则保持
      if let current = self.selectedHash, results.contains(where: { $0.contentHash == current }) {
        // 保持原选中
      } else {
        self.selectedHash = results.first?.contentHash
      }
    }
  }

  /// 监听器捕获到新条目时置顶插入（避免整表刷新）
  func prepend(item: ClipboardItem) {
    guard filterMatches(item) else { return }
    guard let index = items.firstIndex(where: { $0.contentHash == item.contentHash }) else {
      items.insert(item, at: 0)
      trimToLimit()
      selectedHash = item.contentHash
      return
    }
    // 已存在：移到顶部（与数据库 upsert 置顶行为一致）
    let existing = items.remove(at: index)
    items.insert(existing, at: 0)
    selectedHash = existing.contentHash
  }

  var selectedItem: ClipboardItem? {
    items.first { $0.contentHash == selectedHash }
  }

  /// 直接选中某个条目（悬停高亮用）；等值时静默返回，避免无效重渲染
  func select(hash: String) {
    guard selectedHash != hash else { return }
    selectedHash = hash
  }

  func moveSelection(forward: Bool) {
    guard !items.isEmpty else { return }
    let currentIndex = items.firstIndex { $0.contentHash == selectedHash } ?? 0
    let next = forward ? min(currentIndex + 1, items.count - 1) : max(currentIndex - 1, 0)
    selectedHash = items[next].contentHash
  }

  /// 面板打开时同步一次选中到首行（键盘操作起点）
  func resetSelectionToTop() {
    selectedHash = items.first?.contentHash
  }

  private func filterMatches(_ item: ClipboardItem) -> Bool {
    guard let category = filter.category else { return true }
    return item.category == category
  }

  private func trimToLimit() {
    let limit = settingsService.clipboardMaxItems
    if items.count > limit {
      items.removeLast(items.count - limit)
    }
  }
}
