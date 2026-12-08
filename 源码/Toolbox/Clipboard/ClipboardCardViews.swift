// Copyright 2026 Toolbox. All rights reserved.
//
// ClipboardCardViews.swift
// 晾衣绳剪贴板视觉层：抛物线绳索、金属衣夹、备忘录撕纸卡片、物理动效与拖拽桥接

import AppKit
import SwiftUI

// MARK: - 观察状态模型

final class ClotheslineViewModel: ObservableObject {
  @Published var revealed = false
  @Published var scrollOffset: CGFloat = 0
  @Published var visibleCount: Int = 8
  @Published var loadedLimit: Int = ClotheslineLayoutPolicy.defaultPageSize
  @Published var gustTick: Int = 0
  @Published var copiedID: UUID?
  @Published var selectedIDs: Set<UUID> = []
  @Published var fallingIDs: Set<UUID> = []
  @Published var draggingID: UUID?
  @Published var isSearching = false
  @Published var query = ""

  func triggerGust() {
    gustTick &+= 1
  }
}

private struct ClotheslineRenderEntry: Identifiable {
  let index: Int
  let item: ClipboardItem
  var id: UUID { item.id }
}

// MARK: - 主晾衣绳视图

struct ClotheslineView: View {
  @ObservedObject var store: ClipboardStore
  @ObservedObject var vm: ClotheslineViewModel

  let onCardClick: (ClipboardItem) -> Void
  let onCardDoubleClick: (ClipboardItem) -> Void
  let onCancelAutoHide: () -> Void
  let onCardOpen: (ClipboardItem) -> Void
  let onDelete: ([UUID]) -> Void
  let onTogglePin: (UUID) -> Void
  let onHold: (ClipboardItem) -> Void
  let onCopyPath: ([UUID]) -> Void
  let onClearLoose: () -> Void
  let onLoadMore: () -> Void
  let onScrollToNewest: () -> Void
  let onRequestSearchFocus: () -> Void
  let onDismiss: () -> Void

  private var trimmedQuery: String {
    vm.query.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private var isFiltering: Bool {
    !trimmedQuery.isEmpty
  }

  private var filteredItems: [ClipboardItem] {
    let all = store.items
    guard isFiltering else { return all }
    return all.filter { vm.fallingIDs.contains($0.id) || store.matchesQuery($0, query: trimmedQuery) }
  }

  private var pageResult: (items: [ClipboardItem], hiddenOlderCount: Int) {
    let all = filteredItems
    let slots = all.map { ClotheslineSlotItem(id: $0.id, isPinned: $0.isPinned, createdAt: $0.createdAt) }
    let slice = ClotheslineLayoutPolicy.pageSlice(
      items: slots,
      loadedLimit: vm.loadedLimit,
      isSearching: !vm.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    )
    let byID = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })
    return (slice.visibleItems.compactMap { byID[$0.id] }, slice.hiddenOlderCount)
  }

  var body: some View {
    GeometryReader { geo in
      let width = geo.size.width
      let page = pageResult
      let shownItems = page.items
      let hiddenOlderCount = page.hiddenOlderCount
      let pinnedLeadCount = !isFiltering
        ? shownItems.prefix { $0.isPinned }.count
        : 0
      let scroll = vm.scrollOffset
      let kx = !isFiltering
        ? knotX(items: shownItems, width: width, scroll: scroll, pinned: pinnedLeadCount)
        : nil
      let renderIndices = ClotheslineLayoutPolicy.visibleRenderIndices(
        count: shownItems.count,
        width: width,
        visibleCount: vm.visibleCount,
        scrollOffset: scroll,
        pinnedCount: pinnedLeadCount
      )
      let renderEntries = renderIndices.map { ClotheslineRenderEntry(index: $0, item: shownItems[$0]) }
      let anchorsPinned = pinnedLeadCount > 0 && pinnedLeadCount < vm.visibleCount - 1 && shownItems.count > vm.visibleCount

      ZStack(alignment: .topLeading) {
        Color.clear
          .contentShape(Rectangle())
          .onTapGesture { onDismiss() }

        ClotheslineRopeView(width: width)

        if shownItems.isEmpty {
          emptyHint(width: width)
            .transition(.opacity)
        }

        if let kx {
          ClotheslineKnotView()
            .position(x: kx, y: ClotheslineLayoutPolicy.ropeY(x: kx, width: width) + 1)
            .transition(.opacity)
        }

        // 「加载更多」挂牌：放在最老一条未 Pin 历史的左侧尽头，滚入视野时按需渲染
        if hiddenOlderCount > 0, pinnedLeadCount < shownItems.count {
          let loadMoreX = ClotheslineLayoutPolicy.cardCenterX(
            index: pinnedLeadCount,
            count: shownItems.count,
            width: width,
            visibleCount: vm.visibleCount,
            scrollOffset: scroll,
            pinnedCount: pinnedLeadCount
          ) - ClotheslineLayoutPolicy.cardSpacing
          let knotLimit = (anchorsPinned ? (kx ?? 0) : 0)
          if loadMoreX >= -ClotheslineLayoutPolicy.cardWidth && loadMoreX <= width + ClotheslineLayoutPolicy.cardWidth {
            let ropeY = ClotheslineLayoutPolicy.ropeY(x: loadMoreX, width: width)
            let fadeBehindKnot = anchorsPinned ? min(1, max(0, (loadMoreX - knotLimit) / 70)) : 1
            let edgeFade = min(1, max(0, min(loadMoreX, width - loadMoreX) / 80)) * fadeBehindKnot
            LoadMoreClotheslineCard(
              remainingCount: hiddenOlderCount,
              stepCount: min(ClotheslineLayoutPolicy.loadMoreStep, hiddenOlderCount),
              onTap: onLoadMore
            )
            .frame(width: ClotheslineLayoutPolicy.cardWidth, height: ClotheslineLayoutPolicy.panelHeight - ropeY, alignment: .top)
            .opacity(edgeFade)
            .allowsHitTesting(edgeFade > 0.25)
            .position(
              x: loadMoreX,
              y: ropeY - ClotheslineLayoutPolicy.pinAbove + (ClotheslineLayoutPolicy.panelHeight - ropeY) / 2
            )
          }
        }

        // 视口裁剪 + 按 item.id 稳定标识（滚动/删改绝不串状态）
        ForEach(renderEntries) { entry in
          let index = entry.index
          let item = entry.item
          let x = ClotheslineLayoutPolicy.cardCenterX(
            index: index,
            count: shownItems.count,
            width: width,
            visibleCount: vm.visibleCount,
            scrollOffset: scroll,
            pinnedCount: pinnedLeadCount
          )
          let ropeY = ClotheslineLayoutPolicy.ropeY(x: x, width: width)
          let behindKnotFade: CGFloat = {
            guard anchorsPinned, index >= pinnedLeadCount, let kx else { return 1 }
            let dist = x - (kx + ClotheslineLayoutPolicy.cardWidth * 0.35)
            return min(1, max(0, dist / 55))
          }()
          let edgeFade = min(1, max(0, min(x, width - x) / 80)) * behindKnotFade

          ClipboardCardItemView(
            item: item,
            store: store,
            vm: vm,
            onClick: { onCardClick(item) },
            onDoubleClick: { onCardDoubleClick(item) },
            onCancelAutoHide: onCancelAutoHide,
            onCmdOpen: { onCardOpen(item) },
            onDelete: {
              if vm.selectedIDs.contains(item.id) && vm.selectedIDs.count > 1 {
                let ordered = store.items.map(\.id).filter { vm.selectedIDs.contains($0) }
                onDelete(ordered)
              } else {
                onDelete([item.id])
              }
            },
            onTogglePin: { onTogglePin(item.id) },
            onHold: { onHold(item) },
            onCopyPath: {
              if vm.selectedIDs.contains(item.id) && vm.selectedIDs.count > 1 {
                let ordered = store.items.map(\.id).filter { vm.selectedIDs.contains($0) }
                onCopyPath(ordered)
              } else {
                onCopyPath([item.id])
              }
            },
            onClearLoose: onClearLoose
          )
          .frame(
            width: ClotheslineLayoutPolicy.cardWidth,
            height: ClotheslineLayoutPolicy.panelHeight - ropeY,
            alignment: .top
          )
          .opacity(edgeFade)
          .allowsHitTesting(edgeFade > 0.2)
          .zIndex(index < pinnedLeadCount ? 2 : 1)
          .position(
            x: x,
            y: ropeY - ClotheslineLayoutPolicy.pinAbove + (ClotheslineLayoutPolicy.panelHeight - ropeY) / 2
          )
        }

        if vm.scrollOffset > 24 && !vm.isSearching {
          Button(action: onScrollToNewest) {
            HStack(spacing: 4) {
              Text("回到最新")
                .font(.system(size: 11, weight: .medium))
              Image(systemName: "arrow.right")
                .font(.system(size: 10, weight: .semibold))
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().stroke(Color.white.opacity(0.32), lineWidth: 0.6))
          }
          .buttonStyle(.plain)
          .position(x: width - 64, y: ClotheslineLayoutPolicy.panelHeight + 12)
          .transition(.opacity)
        }

        if vm.isSearching {
          searchBarOverlay(width: width)
        }
      }
      .animation(.spring(response: 0.48, dampingFraction: 0.8), value: shownItems.map(\.id))
      .animation(.spring(response: 0.48, dampingFraction: 0.8), value: shownItems.map(\.isPinned))
      .offset(y: vm.revealed ? 0 : -(ClotheslineLayoutPolicy.panelHeight + 48))
      .animation(
        vm.revealed
          ? .spring(response: 0.40, dampingFraction: 0.82)
          : .easeIn(duration: 0.20),
        value: vm.revealed
      )
    }
  }

  private func emptyHint(width: CGFloat) -> some View {
    let text = !isFiltering ? "复制文本、链接或图片后，内容会挂在这里" : "未找到匹配的剪贴板记录"
    return Text(text)
      .font(.system(size: 12, weight: .medium, design: .rounded))
      .foregroundStyle(.secondary)
      .padding(.horizontal, 14)
      .padding(.vertical, 6)
      .background(.regularMaterial, in: Capsule())
      .overlay(Capsule().stroke(Color.white.opacity(0.22), lineWidth: 0.5))
      .position(
        x: width / 2,
        y: ClotheslineLayoutPolicy.ropeY(x: width / 2, width: width) + 46
      )
  }

  private func searchBarOverlay(width: CGFloat) -> some View {
    HStack(spacing: 8) {
      Image(systemName: "magnifyingglass")
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(.secondary)
      TextField("搜索剪贴板（Esc 退出）", text: $vm.query)
        .textFieldStyle(.plain)
        .font(.system(size: 12.5))
      if !vm.query.isEmpty {
        Button(action: { vm.query = "" }) {
          Image(systemName: "xmark.circle.fill")
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
      }
      Button(action: onDismiss) {
        Text("收起")
          .font(.system(size: 10.5, weight: .medium))
          .foregroundStyle(.secondary)
      }
      .buttonStyle(.plain)
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 7)
    .frame(width: 300)
    .background(.ultraThinMaterial, in: Capsule())
    .overlay(
      Capsule().stroke(Color.white.opacity(0.35), lineWidth: 0.75)
    )
    .position(x: width / 2, y: ClotheslineLayoutPolicy.panelHeight + 18)
    .onAppear { onRequestSearchFocus() }
  }

  private func knotX(items: [ClipboardItem], width: CGFloat, scroll: CGFloat, pinned: Int) -> CGFloat? {
    guard let lastPin = items.lastIndex(where: \.isPinned) else { return nil }
    let xAt = { (i: Int) in
      ClotheslineLayoutPolicy.cardCenterX(
        index: i,
        count: items.count,
        width: width,
        visibleCount: vm.visibleCount,
        scrollOffset: scroll,
        pinnedCount: pinned
      )
    }
    if items.count > vm.visibleCount, pinned > 0, pinned < vm.visibleCount - 1 {
      return xAt(lastPin) + ClotheslineLayoutPolicy.cardSpacing / 2
    }
    let next = lastPin + 1 < items.count ? xAt(lastPin + 1) : xAt(lastPin) + ClotheslineLayoutPolicy.cardSpacing
    return (xAt(lastPin) + next) / 2
  }
}

// MARK: - 抛物线绳索与绳结

struct ClotheslineRopeView: View {
  let width: CGFloat

  private var path: Path {
    Path { p in
      let top = ClotheslineLayoutPolicy.ropeTop
      p.move(to: CGPoint(x: -20, y: top))
      p.addQuadCurve(
        to: CGPoint(x: width + 20, y: top),
        control: CGPoint(x: width / 2, y: top + 2 * ClotheslineLayoutPolicy.sag(width: width))
      )
    }
  }

  var body: some View {
    ZStack {
      path.stroke(Color.black.opacity(0.24), lineWidth: 1.5).offset(y: 1.2).blur(radius: 1.1)
      path.stroke(Color(white: 0.56), lineWidth: 1.2)
      path.stroke(Color.white.opacity(0.45), lineWidth: 0.4).offset(y: -0.35)
    }
    .mask(
      LinearGradient(
        stops: [
          .init(color: .clear, location: 0),
          .init(color: .black, location: 0.08),
          .init(color: .black, location: 0.92),
          .init(color: .clear, location: 1),
        ],
        startPoint: .leading,
        endPoint: .trailing
      )
    )
    .allowsHitTesting(false)
  }
}

// MARK: - 尽头「加载更多」挂牌卡片

struct LoadMoreClotheslineCard: View {
  let remainingCount: Int
  let stepCount: Int
  let onTap: () -> Void

  @State private var hovering = false

  var body: some View {
    VStack(spacing: -12) {
      ClothespinView(pinned: false)
        .zIndex(1)

      Button(action: onTap) {
        VStack(spacing: 6) {
          Image(systemName: "plus.circle.fill")
            .font(.system(size: 20, weight: .medium))
            .foregroundStyle(.primary)

          Text("加载更多 +\(stepCount)")
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(.primary)

          Text("还有 \(remainingCount) 条历史")
            .font(.system(size: 9.5))
            .foregroundStyle(.secondary)
        }
        .frame(width: ClotheslineLayoutPolicy.cardWidth - 14, height: ClotheslineLayoutPolicy.photoMaxHeight)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
          RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(Color.white.opacity(hovering ? 0.45 : 0.20), lineWidth: 0.75)
        )
        .padding(4)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
          RoundedRectangle(cornerRadius: 16, style: .continuous)
            .stroke(
              LinearGradient(
                colors: [Color.white.opacity(0.55), Color.white.opacity(0.12)],
                startPoint: .top,
                endPoint: .bottom
              ),
              lineWidth: 0.75
            )
        )
        .scaleEffect(hovering ? 1.04 : 1, anchor: .top)
        .animation(.easeOut(duration: 0.16), value: hovering)
      }
      .buttonStyle(.plain)
      .onHover { hovering = $0 }
    }
  }
}

struct ClotheslineKnotView: View {
  var body: some View {
    ZStack {
      Ellipse()
        .fill(Color(white: 0.5))
        .frame(width: 7.5, height: 5.5)
      Path { p in
        p.move(to: CGPoint(x: 3.5, y: 3))
        p.addQuadCurve(to: CGPoint(x: 1.5, y: 11), control: CGPoint(x: 3.8, y: 7))
        p.move(to: CGPoint(x: 4, y: 3))
        p.addQuadCurve(to: CGPoint(x: 6.5, y: 10), control: CGPoint(x: 4.5, y: 7))
      }
      .stroke(Color(white: 0.55), style: StrokeStyle(lineWidth: 1, lineCap: .round))
      .frame(width: 8, height: 12)
      .offset(y: 5)
    }
    .allowsHitTesting(false)
  }
}

// MARK: - 金属衣夹

struct ClothespinView: View {
  var pinned: Bool = false

  private let silver = LinearGradient(
    stops: [
      .init(color: Color(white: 0.70), location: 0),
      .init(color: Color(white: 0.94), location: 0.35),
      .init(color: Color(white: 0.82), location: 0.65),
      .init(color: Color(white: 0.62), location: 1),
    ],
    startPoint: .leading,
    endPoint: .trailing
  )

  private let spaceGrey = LinearGradient(
    stops: [
      .init(color: Color(white: 0.30), location: 0),
      .init(color: Color(white: 0.47), location: 0.35),
      .init(color: Color(white: 0.38), location: 0.65),
      .init(color: Color(white: 0.24), location: 1),
    ],
    startPoint: .leading,
    endPoint: .trailing
  )

  var body: some View {
    RoundedRectangle(cornerRadius: 3.5, style: .continuous)
      .fill(pinned ? spaceGrey : silver)
      .frame(width: 9, height: 26)
      .overlay(
        RoundedRectangle(cornerRadius: 3.5, style: .continuous)
          .stroke(
            LinearGradient(
              colors: [Color.white.opacity(pinned ? 0.45 : 0.9), Color.black.opacity(0.18)],
              startPoint: .top,
              endPoint: .bottom
            ),
            lineWidth: 0.6
          )
      )
      .overlay(alignment: .top) {
        Capsule()
          .fill(Color.black.opacity(pinned ? 0.55 : 0.32))
          .frame(width: 5, height: 1.4)
          .padding(.top, 8.5)
      }
      .allowsHitTesting(false)
  }
}

// MARK: - 单张卡片视图（物理摇摆 + 玻璃边框 + 交互）

struct ClipboardCardItemView: View {
  let item: ClipboardItem
  @ObservedObject var store: ClipboardStore
  @ObservedObject var vm: ClotheslineViewModel

  let onClick: () -> Void
  let onDoubleClick: () -> Void
  let onCancelAutoHide: () -> Void
  let onCmdOpen: () -> Void
  let onDelete: () -> Void
  let onTogglePin: () -> Void
  let onHold: () -> Void
  let onCopyPath: () -> Void
  let onClearLoose: () -> Void

  @State private var swing: Double = 0
  @State private var hovering = false
  @State private var arrived = true

  private var copied: Bool { vm.copiedID == item.id }
  private var selected: Bool { vm.selectedIDs.contains(item.id) }
  private var falling: Bool { vm.fallingIDs.contains(item.id) }
  private var dragging: Bool { vm.draggingID == item.id }

  private var contentSize: CGSize {
    let maxW = ClotheslineLayoutPolicy.cardWidth - 14
    let maxH = ClotheslineLayoutPolicy.photoMaxHeight
    guard item.kind == .image,
          let pw = item.pixelWidth, let ph = item.pixelHeight,
          pw > 0, ph > 0 else {
      return CGSize(width: maxW, height: maxH)
    }
    let scale = min(maxW / CGFloat(pw), maxH / CGFloat(ph))
    return CGSize(width: max(54, CGFloat(pw) * scale), height: max(48, CGFloat(ph) * scale))
  }

  var body: some View {
    let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    VStack(spacing: -12) {
      ClothespinView(pinned: item.isPinned)
        .zIndex(1)

      cardContent
        .frame(width: contentSize.width, height: contentSize.height)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
          RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5)
        )
        .padding(4)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
          RoundedRectangle(cornerRadius: 16, style: .continuous)
            .stroke(
              LinearGradient(
                colors: [Color.white.opacity(0.55), Color.white.opacity(0.12)],
                startPoint: .top,
                endPoint: .bottom
              ),
              lineWidth: 0.75
            )
        )
        .overlay {
          if selected {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
              .strokeBorder(Color.accentColor, lineWidth: 2.5)
              .allowsHitTesting(false)
          }
        }
        .scaleEffect(hovering ? 1.035 : 1, anchor: .top)
        .opacity(dragging ? 0.45 : 1)
        .overlay(alignment: .topLeading) {
          Image(systemName: item.isPinned ? "pin.slash" : "xmark")
            .font(.system(size: 8, weight: .bold))
            .foregroundStyle(.primary)
            .frame(width: 20, height: 20)
            .background(.ultraThinMaterial, in: Circle())
            .overlay(Circle().stroke(Color.white.opacity(0.35), lineWidth: 0.5))
            .padding(3)
            .opacity(hovering && !dragging ? 1 : 0)
            .scaleEffect(hovering ? 1 : 0.6)
            .allowsHitTesting(false)
        }
        .overlay(
          ClipboardCardInteractionOverlay(
            item: item,
            fileURL: store.fileURL(for: item),
            dragImage: item.kind == .image ? store.thumbnail(for: item) : nil,
            allowCornerAction: hovering && !dragging,
            onClick: {
              if vm.selectedIDs.contains(item.id) && vm.selectedIDs.count > 1 {
                onClick()
              } else {
                vm.selectedIDs.removeAll()
                onClick()
              }
            },
            onDoubleClick: {
              if !vm.selectedIDs.contains(item.id) || vm.selectedIDs.count <= 1 {
                vm.selectedIDs.removeAll()
              }
              onDoubleClick()
            },
            onCancelAutoHide: onCancelAutoHide,
            onShiftClick: {
              if !vm.selectedIDs.insert(item.id).inserted {
                vm.selectedIDs.remove(item.id)
              }
            },
            onCmdOpen: onCmdOpen,
            onCornerButton: {
              if item.isPinned {
                onTogglePin()
              } else {
                onDelete()
              }
            },
            onDragStart: { vm.draggingID = item.id },
            onDragEnd: { vm.draggingID = nil },
            onTogglePin: onTogglePin,
            onHold: onHold,
            onCopyPath: onCopyPath,
            onDelete: onDelete,
            onClearLoose: onClearLoose,
            dragTextProvider: { [weak store] in
              guard let store, item.kind != .image else { return nil }
              return store.fullText(for: item)
            }
          )
        )
        .overlay(alignment: .bottom) {
          if copied {
            Label("已复制", systemImage: "checkmark")
              .font(.system(size: 11, weight: .semibold))
              .foregroundStyle(.primary)
              .fixedSize()
              .padding(.horizontal, 10)
              .padding(.vertical, 4.5)
              .background(.ultraThinMaterial, in: Capsule())
              .overlay(Capsule().stroke(Color.white.opacity(0.35), lineWidth: 0.5))
              .offset(y: 16)
              .transition(.opacity.combined(with: .offset(y: -4)))
          }
        }
        .animation(.easeOut(duration: 0.16), value: hovering)
        .animation(.easeOut(duration: 0.16), value: copied)
        .onHover { hovering = $0 }
    }
    .rotationEffect(.degrees(reduceMotion ? 0 : (swing + item.tiltDegrees)), anchor: .top)
    .offset(y: falling ? 240 : (arrived ? 0 : -36))
    .opacity(falling ? 0 : (arrived ? 1 : 0))
    .rotationEffect(.degrees(falling && !reduceMotion ? 16 : 0), anchor: .top)
    .animation(falling ? .easeIn(duration: 0.35) : .spring(response: 0.42, dampingFraction: 0.72), value: falling)
    .onAppear {
      if !reduceMotion && !vm.revealed {
        arrived = false
        swing = 8
        withAnimation(.spring(response: 0.42, dampingFraction: 0.72)) { arrived = true }
        withAnimation(.interpolatingSpring(stiffness: 44, damping: 2.6)) { swing = 0 }
      } else {
        arrived = true
      }
    }
    .onChange(of: vm.gustTick) { _, _ in
      guard !reduceMotion, vm.revealed else { return }
      let delay = Double.random(in: 0...0.28)
      DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
        nudge(Double.random(in: 1.8...3.4))
      }
    }
    .onChange(of: copied) { _, isCopied in
      if isCopied && !reduceMotion {
        nudge(3.2)
      }
    }
  }

  @ViewBuilder
  private var cardContent: some View {
    if item.kind == .image, let img = store.thumbnail(for: item) {
      Image(nsImage: img)
        .resizable()
        .interpolation(.high)
        .aspectRatio(contentMode: .fill)
    } else {
      ClipboardNoteCardView(item: item, width: contentSize.width, height: contentSize.height)
    }
  }

  private func nudge(_ degrees: Double) {
    withAnimation(.easeOut(duration: 0.24)) { swing = degrees }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.24) {
      withAnimation(.interpolatingSpring(stiffness: 38, damping: 2.5)) { swing = 0 }
    }
  }
}

// MARK: - 备忘录撕纸便签卡片

struct ClipboardNoteCardView: View {
  let item: ClipboardItem
  let width: CGFloat
  let height: CGFloat?

  @Environment(\.colorScheme) private var scheme
  private var u: CGFloat { max(0.75, width / 136) }
  private var dark: Bool { scheme == .dark }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      LinearGradient(
        colors: [
          Color(red: 1, green: 0.886, blue: 0.49),
          Color(red: 0.973, green: 0.788, blue: 0.235),
        ],
        startPoint: .top,
        endPoint: .bottom
      )
      .frame(height: 8.5 * u)

      // 虚线撕口
      Path { p in
        p.move(to: CGPoint(x: 6 * u, y: 2 * u))
        p.addLine(to: CGPoint(x: width - 6 * u, y: 2 * u))
      }
      .stroke(
        dark ? Color(white: 0.42) : Color(red: 0.78, green: 0.76, blue: 0.71),
        style: StrokeStyle(lineWidth: 1.2 * u, lineCap: .round, dash: [0, 3.2 * u])
      )
      .frame(height: 3.5 * u)

      VStack(alignment: .leading, spacing: 3 * u) {
        if item.kind == .link {
          HStack(spacing: 4 * u) {
            Image(systemName: "link")
              .font(.system(size: 9.5 * u, weight: .semibold))
              .foregroundStyle(dark ? Color(red: 0.9, green: 0.706, blue: 0.133) : Color(red: 0.788, green: 0.604, blue: 0))
            Text(item.previewTitle.isEmpty ? "网页链接" : item.previewTitle)
              .font(.system(size: 11 * u, weight: .bold))
              .foregroundStyle(dark ? Color(white: 0.96) : Color(white: 0.11))
              .lineLimit(1)
          }
          if !item.linkPath.isEmpty {
            Text(item.linkPath)
              .font(.system(size: 8.5 * u))
              .foregroundStyle(dark ? Color.white.opacity(0.6) : Color(white: 0.45))
              .lineLimit(2)
              .truncationMode(.middle)
          } else {
            Text(item.previewBody)
              .font(.system(size: 8 * u))
              .foregroundStyle(dark ? Color.white.opacity(0.6) : Color(white: 0.45))
              .lineLimit(2)
              .truncationMode(.middle)
          }
        } else if item.isCode {
          Text(item.previewBody)
            .font(.system(size: 7.5 * u, design: .monospaced))
            .foregroundStyle(dark ? Color(white: 0.94) : Color(white: 0.12))
            .lineSpacing(1.2 * u)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(4.5 * u)
            .background(
              RoundedRectangle(cornerRadius: 4 * u, style: .continuous)
                .fill(dark ? Color(white: 0.17) : Color(red: 0.95, green: 0.95, blue: 0.97))
            )
        } else {
          if !item.previewTitle.isEmpty {
            Text(item.previewTitle)
              .font(.system(size: (item.previewBody.isEmpty ? 12 : 10.5) * u, weight: .bold))
              .foregroundStyle(dark ? Color(white: 0.96) : Color(white: 0.11))
              .lineLimit(item.previewBody.isEmpty ? 4 : 2)
          }
          if !item.previewBody.isEmpty {
            Text(item.previewBody)
              .font(.system(size: (item.previewTitle.isEmpty ? 9.5 : 8.5) * u))
              .foregroundStyle(dark ? Color.white.opacity(0.75) : Color(white: 0.24))
              .lineSpacing(1 * u)
          }
        }

        Spacer(minLength: 0)

        Text(item.relativeTimeText)
          .font(.system(size: 7.2 * u))
          .foregroundStyle(Color(red: 0.557, green: 0.557, blue: 0.576))
          .lineLimit(1)
      }
      .padding(.top, 4 * u)
      .padding(.horizontal, 8.5 * u)
      .padding(.bottom, 6.5 * u)
    }
    .frame(width: width, height: height, alignment: .top)
    .background(dark ? Color(white: 0.118) : Color.white)
  }
}

// MARK: - AppKit 鼠标与拖拽桥接（单击/Shift 多选/双击/角标/拖拽/右键菜单）

struct ClipboardCardInteractionOverlay: NSViewRepresentable {
  let item: ClipboardItem
  let fileURL: URL
  let dragImage: NSImage?
  let allowCornerAction: Bool
  let onClick: () -> Void
  let onDoubleClick: () -> Void
  let onCancelAutoHide: () -> Void
  let onShiftClick: () -> Void
  let onCmdOpen: () -> Void
  let onCornerButton: () -> Void
  let onDragStart: () -> Void
  let onDragEnd: () -> Void
  let onTogglePin: () -> Void
  let onHold: () -> Void
  let onCopyPath: () -> Void
  let onDelete: () -> Void
  let onClearLoose: () -> Void
  let dragTextProvider: () -> String?

  func makeNSView(context: Context) -> CardGrabNSView {
    let view = CardGrabNSView()
    configure(view)
    return view
  }

  func updateNSView(_ nsView: CardGrabNSView, context: Context) {
    configure(nsView)
  }

  private func configure(_ view: CardGrabNSView) {
    view.item = item
    view.fileURL = fileURL
    view.dragImage = dragImage
    view.allowCornerAction = allowCornerAction
    view.onClick = onClick
    view.onDoubleClick = onDoubleClick
    view.onCancelAutoHide = onCancelAutoHide
    view.onShiftClick = onShiftClick
    view.onCmdOpen = onCmdOpen
    view.onCornerButton = onCornerButton
    view.onDragStart = onDragStart
    view.onDragEnd = onDragEnd
    view.onTogglePin = onTogglePin
    view.onHold = onHold
    view.onCopyPath = onCopyPath
    view.onDelete = onDelete
    view.onClearLoose = onClearLoose
    view.dragTextProvider = dragTextProvider
  }
}

final class CardGrabNSView: NSView, NSDraggingSource {
  var item: ClipboardItem?
  var fileURL: URL?
  var dragImage: NSImage?
  var allowCornerAction = false
  var onClick: (() -> Void)?
  var onDoubleClick: (() -> Void)?
  var onCancelAutoHide: (() -> Void)?
  var onShiftClick: (() -> Void)?
  var onCmdOpen: (() -> Void)?
  var onCornerButton: (() -> Void)?
  var onDragStart: (() -> Void)?
  var onDragEnd: (() -> Void)?
  var onTogglePin: (() -> Void)?
  var onHold: (() -> Void)?
  var onCopyPath: (() -> Void)?
  var onDelete: (() -> Void)?
  var onClearLoose: (() -> Void)?
  var dragTextProvider: (() -> String?)?

  private var mouseDownPoint: NSPoint?
  private var pressedCornerButton = false
  private var didDrag = false
  private var activeDragOperationMask: NSDragOperation = [.copy]

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  private var cornerRect: NSRect {
    NSRect(x: 0, y: bounds.height - 28, width: 28, height: 28)
  }

  override func mouseDown(with event: NSEvent) {
    didDrag = false
    let pt = convert(event.locationInWindow, from: nil)
    mouseDownPoint = pt
    pressedCornerButton = allowCornerAction && cornerRect.contains(pt)

    let mods = event.modifierFlags.intersection([.command, .shift, .control, .option])
    if event.clickCount >= 2 && !pressedCornerButton && mods.isEmpty {
      onCancelAutoHide?()
    }
  }

  override func mouseDragged(with event: NSEvent) {
    guard let start = mouseDownPoint, !didDrag, !pressedCornerButton, let item else { return }
    let current = convert(event.locationInWindow, from: nil)
    let dist = hypot(current.x - start.x, current.y - start.y)
    guard dist > 6 else { return }

    let writer: NSPasteboardWriting
    switch item.kind {
    case .image:
      guard let url = fileURL else { return }
      let pbItem = NSPasteboardItem()
      pbItem.setString(url.absoluteString, forType: .fileURL)
      writer = pbItem
      activeDragOperationMask = [.copy]
    case .link:
      let text = (dragTextProvider?()).flatMap { $0.isEmpty ? nil : $0 } ?? item.previewBody
      guard !text.isEmpty else { return }
      if let webURL = item.linkURL {
        let pbItem = NSPasteboardItem()
        pbItem.setString(webURL.absoluteString, forType: .URL)
        pbItem.setString(text, forType: .string)
        writer = pbItem
      } else {
        writer = text as NSString
      }
      activeDragOperationMask = [.copy, .move, .generic]
    case .text:
      let text = (dragTextProvider?()).flatMap { $0.isEmpty ? nil : $0 } ?? item.previewBody
      guard !text.isEmpty else { return }
      // 使用原生 NSString 写入完整系统纯文本拖拽类型，且不附带 .fileURL
      writer = text as NSString
      activeDragOperationMask = [.copy, .move, .generic]
    }

    didDrag = true
    mouseDownPoint = nil
    onDragStart?()

    let draggingItem = NSDraggingItem(pasteboardWriter: writer)
    let preview = dragImage ?? makeTextDragPreview(size: bounds.size)
    draggingItem.setDraggingFrame(bounds.insetBy(dx: 8, dy: 8), contents: preview)
    beginDraggingSession(with: [draggingItem], event: event, source: self)
  }

  override func mouseUp(with event: NSEvent) {
    defer {
      mouseDownPoint = nil
      pressedCornerButton = false
    }
    let pt = convert(event.locationInWindow, from: nil)
    let isCornerRelease = pressedCornerButton && cornerRect.contains(pt)
    let mods = event.modifierFlags.intersection([.command, .shift, .control, .option])
    let action = ClipboardPastePolicy.clickAction(
      clickCount: event.clickCount,
      hasCommand: mods.contains(.command),
      hasShift: mods.contains(.shift),
      hasControlOrOption: mods.contains(.control) || mods.contains(.option),
      isCornerButton: pressedCornerButton,
      didDrag: didDrag
    )
    switch action {
    case .cornerAction:
      if isCornerRelease {
        onCornerButton?()
      }
    case .none:
      return
    case .openWithDefault:
      guard mouseDownPoint != nil else { return }
      onCmdOpen?()
    case .toggleSelection:
      guard mouseDownPoint != nil else { return }
      onShiftClick?()
    case .doubleClickPaste:
      guard mouseDownPoint != nil else { return }
      onDoubleClick?()
    case .singleClickCopy:
      guard mouseDownPoint != nil else { return }
      onClick?()
    }
  }

  override func menu(for event: NSEvent) -> NSMenu? {
    guard let item else { return nil }
    let menu = NSMenu()
    menu.addItem(ClosureMenuItem(title: "粘贴到当前输入框 (双击)") { [weak self] in self?.onDoubleClick?() })
    menu.addItem(ClosureMenuItem(title: "复制 (单击)") { [weak self] in self?.onClick?() })
    menu.addItem(ClosureMenuItem(title: "复制文件路径") { [weak self] in self?.onCopyPath?() })
    if item.kind == .link, let url = item.linkURL {
      menu.addItem(ClosureMenuItem(title: "在浏览器打开 (⌘点击)") { NSWorkspace.shared.open(url) })
    } else {
      menu.addItem(ClosureMenuItem(title: "用默认应用打开 (⌘点击)") { [weak self] in self?.onCmdOpen?() })
    }
    menu.addItem(.separator())
    menu.addItem(ClosureMenuItem(title: item.isPinned ? "取消钉住" : "钉到绳结左侧") { [weak self] in
      self?.onTogglePin?()
    })
    menu.addItem(ClosureMenuItem(title: "摘下桌面悬浮") { [weak self] in
      self?.onHold?()
    })
    menu.addItem(.separator())
    menu.addItem(ClosureMenuItem(title: "删除") { [weak self] in self?.onDelete?() })
    menu.addItem(ClosureMenuItem(title: "清空未钉住条目") { [weak self] in self?.onClearLoose?() })
    return menu
  }

  private func makeTextDragPreview(size: NSSize) -> NSImage {
    let w = max(90, size.width - 16)
    let h = max(64, size.height - 16)
    let img = NSImage(size: NSSize(width: w, height: h), flipped: false) { rect in
      let path = NSBezierPath(roundedRect: rect, xRadius: 10, yRadius: 10)
      NSColor(white: 0.16, alpha: 0.90).setFill()
      path.fill()
      NSColor.white.withAlphaComponent(0.32).setStroke()
      path.lineWidth = 0.8
      path.stroke()
      let title = (self.item?.previewTitle.isEmpty == false ? self.item?.previewTitle : self.item?.previewBody) ?? "剪贴板文本"
      let attrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 10.5, weight: .medium),
        .foregroundColor: NSColor.white,
      ]
      let str = NSAttributedString(string: String(title.prefix(48)), attributes: attrs)
      str.draw(in: rect.insetBy(dx: 8, dy: 8))
      return true
    }
    return img
  }

  func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
    activeDragOperationMask
  }

  func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
    activeDragOperationMask = [.copy]
    onDragEnd?()
  }
}
