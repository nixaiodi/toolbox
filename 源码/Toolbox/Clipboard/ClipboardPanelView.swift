// Copyright 2026 Toolbox. All rights reserved.
//
// ClipboardPanelView.swift
// 剪切板历史面板 UI（F1）
//
// 结构：分类筛选 pill 行 + 条目列表（文本预览/图片缩略图）+ 底部提示。
// 视觉风格与工具箱下拉面板保持一致（深色毛玻璃 + 胶囊筛选）。

import SwiftUI
import AppKit

/// 剪切板面板主视图
struct ClipboardPanelView: View {

  @ObservedObject var viewModel: ClipboardPanelViewModel
  /// 点击条目的回调（写回+自动粘贴+关面板）
  let onPick: (ClipboardItem) -> Void

  var body: some View {
    VStack(spacing: 0) {
      headerBar

      filterBar
        .padding(.top, 8)

      if viewModel.items.isEmpty {
        emptyState
      } else {
        itemList
      }

      footerHint
    }
    .frame(width: 380, height: 480)
    .background(
      RoundedRectangle(cornerRadius: 16)
        .fill(Color.black.opacity(0.86))
        .background(BlurView())
    )
    .overlay(
      RoundedRectangle(cornerRadius: 16)
        .stroke(Color.white.opacity(0.14), lineWidth: 0.5)
    )
    .clipShape(RoundedRectangle(cornerRadius: 16))
    .preferredColorScheme(.dark)
  }

  // MARK: - 头部

  private var headerBar: some View {
    HStack {
      Image(systemName: "doc.on.doc.fill")
        .font(.system(size: 13))
        .foregroundColor(.white.opacity(0.75))
      Text("剪切板")
        .font(.system(size: 14, weight: .semibold))
        .foregroundColor(.white.opacity(0.92))
      Spacer()
      Text("\(viewModel.items.count) 条")
        .font(.system(size: 11))
        .foregroundColor(.white.opacity(0.45))
    }
    .padding(.horizontal, 16)
    .padding(.top, 14)
  }

  // MARK: - 分类筛选

  private var filterBar: some View {
    HStack(spacing: 6) {
      ForEach(ClipboardFilter.allCases) { filter in
        Button(action: {
          withAnimation(.easeInOut(duration: 0.15)) {
            viewModel.filter = filter
          }
        }) {
          Text(filter.title)
            .font(.system(size: 11, weight: .medium))
            .foregroundColor(viewModel.filter == filter ? .white : .white.opacity(0.45))
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(
              Capsule()
                .fill(viewModel.filter == filter ? Color.white.opacity(0.18) : Color.white.opacity(0.06))
            )
        }
        .buttonStyle(.plain)
      }
      Spacer()
    }
    .padding(.horizontal, 16)
  }

  // MARK: - 列表

  private var itemList: some View {
    ScrollViewReader { proxy in
      listScrollContent
        .onChange(of: viewModel.selectedHash) { _, newHash in
          guard let hash = newHash else { return }
          proxy.scrollTo(hash, anchor: .center)
        }
    }
    .padding(.top, 6)
  }

  /// 行身份 = contentHash（数据库 UNIQUE 约束保证唯一）。
  /// 不使用下标身份：置顶插入会让全体下标位移，LazyVStack 整批重建行视图，
  /// 是「条目显示两遍」渲染伪影的根因。
  private var listScrollContent: some View {
    ScrollView(showsIndicators: false) {
      LazyVStack(spacing: 4) {
        ForEach(viewModel.items, id: \.contentHash) { item in
          itemRow(item: item)
        }
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 6)
    }
  }

  @ViewBuilder
  private func itemRow(item: ClipboardItem) -> some View {
    // 高亮跟随 activeHash（悬停优先）；悬停不改动 selectedHash，
    // 因此鼠标划过不会触发 scrollTo，列表只随滚轮/触控板滚动
    let isActive = viewModel.activeHash == item.contentHash
    ClipboardItemRow(item: item, isSelected: isActive)
      .contentShape(Rectangle())
      .onHover { hovering in
        guard hovering else { return }
        viewModel.setHovered(hash: item.contentHash)
      }
      .onTapGesture {
        onPick(item)
      }
      // 拖拽粘贴（2026-09-18 用户需求）：按住条目拖到目标应用松手即插入。
      // 标准 NSItemProvider 拖放（text/url/image），目标应用原生支持文本/图片落点。
      .onDrag {
        Self.dragProvider(item: item)
      }
  }

  /// 拖放提供者：按条目类型给系统拖放剪贴板
  private static func dragProvider(item: ClipboardItem) -> NSItemProvider {
    switch item.category {
    case .image:
      if let path = item.imagePath, let image = NSImage(contentsOfFile: path) {
        return NSItemProvider(object: image)
      }
      return NSItemProvider()
    case .link:
      if let text = item.fullText, let url = URL(string: text) {
        return NSItemProvider(object: url as NSURL)
      }
      return NSItemProvider(object: (item.fullText ?? item.preview) as NSString)
    case .text:
      return NSItemProvider(object: (item.fullText ?? item.preview) as NSString)
    }
  }

  // MARK: - 空态

  private var emptyState: some View {
    VStack(spacing: 8) {
      Image(systemName: "doc.on.doc")
        .font(.system(size: 30))
        .foregroundColor(.white.opacity(0.25))
      Text("暂无记录")
        .font(.system(size: 13))
        .foregroundColor(.white.opacity(0.5))
      Text("复制任意内容后自动出现在这里")
        .font(.system(size: 11))
        .foregroundColor(.white.opacity(0.35))
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  // MARK: - 底部提示

  private var footerHint: some View {
    HStack(spacing: 12) {
      hint("↑↓ 选择")
      hint("↩ 粘贴")
      hint("Esc 关闭")
      Spacer()
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 10)
    .background(Color.white.opacity(0.04))
  }

  private func hint(_ text: String) -> some View {
    Text(text)
      .font(.system(size: 10))
      .foregroundColor(.white.opacity(0.35))
  }
}

// MARK: - 单条条目行

private struct ClipboardItemRow: View {

  let item: ClipboardItem
  let isSelected: Bool

  var body: some View {
    HStack(spacing: 10) {
      categoryIcon

      contentArea
        .frame(maxWidth: .infinity, alignment: .leading)

      VStack(alignment: .trailing, spacing: 3) {
        Text(Self.relativeTime(item.createdAt))
          .font(.system(size: 9))
          .foregroundColor(.white.opacity(0.4))
        if let source = Self.sourceName(item.sourceApp) {
          Text(source)
            .font(.system(size: 9))
            .foregroundColor(.white.opacity(0.35))
            .lineLimit(1)
        }
      }
    }
    .padding(.horizontal, 10)
    .padding(.vertical, 7)
    .background(
      RoundedRectangle(cornerRadius: 9)
        .fill(isSelected ? Color.white.opacity(0.14) : Color.white.opacity(0.04))
    )
  }

  private var categoryIcon: some View {
    Image(systemName: iconName)
      .font(.system(size: 12))
      .foregroundColor(iconColor)
      .frame(width: 24, height: 24)
      .background(
        RoundedRectangle(cornerRadius: 6)
          .fill(Color.white.opacity(0.07))
      )
  }

  private var iconName: String {
    switch item.category {
    case .text: return "text.alignleft"
    case .image: return "photo"
    case .link: return "link"
    }
  }

  private var iconColor: Color {
    switch item.category {
    case .text: return .white.opacity(0.65)
    case .image: return Color(red: 0.4, green: 0.7, blue: 1.0).opacity(0.85)
    case .link: return Color(red: 0.45, green: 0.85, blue: 0.55).opacity(0.85)
    }
  }

  @ViewBuilder
  private var contentArea: some View {
    switch item.category {
    case .image:
      if let path = item.imagePath, let image = NSImage(contentsOfFile: path) {
        Image(nsImage: image)
          .resizable()
          .aspectRatio(contentMode: .fill)
          .frame(maxWidth: .infinity)
          .frame(height: 56)
          .clipShape(RoundedRectangle(cornerRadius: 6))
          .clipped()
      } else {
        fallbackText("图片已丢失")
      }
    case .link:
      VStack(alignment: .leading, spacing: 2) {
        Text(item.preview)
          .font(.system(size: 12))
          .foregroundColor(Color(red: 0.55, green: 0.78, blue: 1.0))
          .lineLimit(1)
        Text("链接")
          .font(.system(size: 9))
          .foregroundColor(.white.opacity(0.4))
      }
    case .text:
      fallbackText(item.preview)
    }
  }

  private func fallbackText(_ text: String) -> some View {
    Text(text.isEmpty ? "（空白）" : text)
      .font(.system(size: 12))
      .foregroundColor(.white.opacity(0.82))
      .lineLimit(2)
      .multilineTextAlignment(.leading)
      .fixedSize(horizontal: false, vertical: true)
  }

  // MARK: - Helpers

  /// 相对时间文案（刚刚 / N 分钟前 / 今天 HH:mm / M-d HH:mm）
  static func relativeTime(_ date: Date) -> String {
    let interval = Date().timeIntervalSince(date)
    if interval < 60 { return "刚刚" }
    if interval < 3600 { return "\(Int(interval / 60)) 分钟前" }

    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "zh_CN")
    let calendar = Calendar.current
    if calendar.isDateInToday(date) {
      formatter.dateFormat = "HH:mm"
    } else {
      formatter.dateFormat = "M-d HH:mm"
    }
    return formatter.string(from: date)
  }

  /// 来源应用展示名（bundleID 取最后一段，尽力而为）
  static func sourceName(_ bundleID: String?) -> String? {
    guard let bundleID, !bundleID.isEmpty else { return nil }
    return bundleID.split(separator: ".").last.map(String.init)
  }
}
