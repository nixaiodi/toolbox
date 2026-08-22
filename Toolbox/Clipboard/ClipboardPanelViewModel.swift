// Copyright 2026 Toolbox. All rights reserved.
//
// ClipboardPanelViewModel.swift
// 剪切板面板视图模型（F1）
//
// 持有当前分类筛选、条目列表与键盘选中态；数据来自 ClipboardStore。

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
  /// 键盘导航的当前选中下标（nil = 未选中）
  @Published private(set) var selectedIndex: Int?

  private let store: ClipboardStore
  private let settingsService: SettingsService

  init(store: ClipboardStore, settingsService: SettingsService) {
    self.store = store
    self.settingsService = settingsService
  }

  // MARK: - 数据

  func reload() {
    store.fetch(category: filter.category, limit: settingsService.clipboardMaxItems) { [weak self] results in
      self?.items = results
      if results.isEmpty {
        self?.selectedIndex = nil
      } else {
        self?.selectedIndex = 0
      }
    }
  }

  /// 监听器捕获到新条目时置顶插入（避免整表刷新）
  func prepend(item: ClipboardItem) {
    guard filterMatches(item) else { return }
    items.removeAll { $0.contentHash == item.contentHash }
    items.insert(item, at: 0)
    if items.count > settingsService.clipboardMaxItems {
      items.removeLast(items.count - settingsService.clipboardMaxItems)
    }
    selectedIndex = 0
  }

  var selectedItem: ClipboardItem? {
    guard let index = selectedIndex, items.indices.contains(index) else { return nil }
    return items[index]
  }

  /// 直接选中某个下标（悬停高亮用）
  func select(at index: Int) {
    guard items.indices.contains(index) else { return }
    selectedIndex = index
  }

  func moveSelection(forward: Bool) {
    guard !items.isEmpty else { return }
    let current = selectedIndex ?? 0
    let next = forward ? min(current + 1, items.count - 1) : max(current - 1, 0)
    selectedIndex = next
  }

  private func filterMatches(_ item: ClipboardItem) -> Bool {
    guard let category = filter.category else { return true }
    return item.category == category
  }
}
