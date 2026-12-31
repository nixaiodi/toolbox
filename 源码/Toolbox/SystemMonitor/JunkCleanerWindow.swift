// Copyright 2026 Toolbox. All rights reserved.
//
// JunkCleanerWindow.swift
// 独立垃圾清理与废纸篓管理窗口（按需扫描、分层默认勾选、废纸篓优先可逆清理、关闭即释放）

import AppKit
import SwiftUI

/// 垃圾清理窗口视图模型（仅窗口打开期间存在，关闭即销毁）
final class JunkCleanerViewModel: ObservableObject {

  enum FilterTab: String, CaseIterable, Identifiable {
    case all = "全部"
    case safe = "安全垃圾"
    case dev = "开发缓存"
    case trash = "废纸篓"

    var id: String { rawValue }
  }

  @Published var items: [JunkItem] = []
  @Published var activeTab: FilterTab = .all
  @Published var isScanning = false
  @Published var isCleaning = false
  @Published var scanStatusText = "准备扫描…"
  @Published var skippedRestrictedCount = 0
  @Published var trashAccessDenied = false
  @Published var lastElapsedSeconds: Double = 0
  @Published var statusBanner: String?
  @Published var pendingConfirmPermanent = false
  @Published var pendingConfirmEmptyTrash = false
  @Published var pendingConfirmMixedTrashMove = false

  private var activeScanner: JunkCleanerScanner?
  private var scanToken = UUID()

  var filteredItems: [JunkItem] {
    switch activeTab {
    case .all:
      return items
    case .safe:
      return items.filter { $0.category == .updater || $0.category == .appCache || $0.category == .logs }
    case .dev:
      return items.filter { $0.category == .devCache }
    case .trash:
      return items.filter { $0.category == .trash }
    }
  }

  var selectedItems: [JunkItem] {
    items.filter(\.isSelected)
  }

  var selectedTotalBytes: UInt64 {
    selectedItems.reduce(0) { $0 &+ $1.sizeBytes }
  }

  var selectedContainsTrash: Bool {
    selectedItems.contains { $0.category == .trash }
  }

  var trashItems: [JunkItem] {
    items.filter { $0.category == .trash }
  }

  var trashTotalBytes: UInt64 {
    trashItems.reduce(0) { $0 &+ $1.sizeBytes }
  }

  var totalBytesAll: UInt64 {
    items.reduce(0) { $0 &+ $1.sizeBytes }
  }

  var safeTotalBytes: UInt64 {
    items.filter { $0.category == .updater || $0.category == .appCache || $0.category == .logs }
      .reduce(0) { $0 &+ $1.sizeBytes }
  }

  var devTotalBytes: UInt64 {
    items.filter { $0.category == .devCache }.reduce(0) { $0 &+ $1.sizeBytes }
  }

  var allFilteredSelected: Bool {
    let list = filteredItems
    return !list.isEmpty && list.allSatisfy(\.isSelected)
  }

  func startScan() {
    cancelScan()
    isScanning = true
    statusBanner = nil
    scanStatusText = "正在扫描…"
    let scanner = JunkCleanerScanner()
    activeScanner = scanner
    let token = UUID()
    scanToken = token

    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let result = scanner.scan { status in
        guard self?.scanToken == token else { return }
        self?.scanStatusText = status
      }
      DispatchQueue.main.async {
        guard let self, self.scanToken == token else { return }
        self.activeScanner = nil
        self.isScanning = false
        if result.wasCancelled { return }
        self.items = result.items
        self.skippedRestrictedCount = result.skippedRestrictedCount
        self.trashAccessDenied = result.trashAccessDenied
        self.lastElapsedSeconds = result.elapsedSeconds
      }
    }
  }

  func cancelScan() {
    scanToken = UUID()
    activeScanner?.cancel()
    activeScanner = nil
    isScanning = false
  }

  func toggleItem(id: String) {
    guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
    items[idx].isSelected.toggle()
  }

  func toggleSelectAllFiltered() {
    let target = !allFilteredSelected
    let visibleIDs = Set(filteredItems.map(\.id))
    for idx in items.indices where visibleIDs.contains(items[idx].id) {
      items[idx].isSelected = target
    }
  }

  func triggerCleanToTrashOrPrompt() {
    guard !selectedItems.isEmpty, !isCleaning else { return }
    if selectedContainsTrash {
      pendingConfirmMixedTrashMove = true
    } else {
      executeClean(permanent: false)
    }
  }

  func executeClean(permanent: Bool) {
    let targets = selectedItems
    guard !targets.isEmpty, !isCleaning else { return }
    isCleaning = true
    statusBanner = nil

    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let result = JunkCleanerScanner.clean(items: targets, permanent: permanent)
      DispatchQueue.main.async {
        guard let self else { return }
        self.isCleaning = false
        let removedSet = Set(result.removedPaths)
        self.items.removeAll { removedSet.contains($0.id) }

        var msgParts: [String] = []
        if result.movedToTrashCount > 0 {
          msgParts.append("已移入废纸篓 \(result.movedToTrashCount) 项")
        }
        if result.permanentlyDeletedCount > 0 {
          msgParts.append("已彻底删除 \(result.permanentlyDeletedCount) 项")
        }
        if result.freedBytes > 0 {
          msgParts.append("释放约 \(SystemMetricsPolicy.formatBytes(result.freedBytes))")
        }
        if !result.failedItems.isEmpty {
          msgParts.append("失败 \(result.failedItems.count) 项")
        }
        self.statusBanner = msgParts.isEmpty ? "没有可清理的项目" : msgParts.joined(separator: "，")
      }
    }
  }

  func emptyTrashNow() {
    guard !isCleaning else { return }
    isCleaning = true
    statusBanner = nil
    let currentTrash = trashItems
    let denied = trashAccessDenied

    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let message: String
      var clearedTrashIDs: Set<String> = []

      if !denied && !currentTrash.isEmpty {
        let result = JunkCleanerScanner.clean(items: currentTrash, permanent: true)
        clearedTrashIDs = Set(result.removedPaths)
        if result.failedItems.isEmpty {
          message = "已清空废纸篓（\(result.permanentlyDeletedCount) 项，释放约 \(SystemMetricsPolicy.formatBytes(result.freedBytes))）"
        } else {
          message = "已清理 \(result.permanentlyDeletedCount) 项，失败 \(result.failedItems.count) 项（可尝试在访达中清空）"
        }
      } else {
        let res = JunkCleanerScanner.emptyTrashViaFinder()
        if res.ok {
          clearedTrashIDs = Set(currentTrash.map(\.id))
          message = "已通过访达清空废纸篓"
        } else {
          message = res.errorMessage ?? "清空废纸篓失败"
        }
      }

      DispatchQueue.main.async {
        guard let self else { return }
        self.isCleaning = false
        if !clearedTrashIDs.isEmpty {
          self.items.removeAll { clearedTrashIDs.contains($0.id) }
        }
        self.statusBanner = message
      }
    }
  }

  func openTrashInFinder() {
    let trashURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".Trash")
    NSWorkspace.shared.open(trashURL)
  }

  func openFullDiskAccessSettings() {
    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
      NSWorkspace.shared.open(url)
    }
  }
}

/// 垃圾清理独立窗口视图
struct JunkCleanerWindowView: View {

  @ObservedObject var viewModel: JunkCleanerViewModel
  private let homeDir = FileManager.default.homeDirectoryForCurrentUser.path

  var body: some View {
    VStack(spacing: 0) {
      headerBar
      filterBar
      Divider().background(ToolboxGlassTheme.swiftUISubtleDivider)

      if let banner = viewModel.statusBanner {
        statusBannerView(banner)
      }

      if viewModel.activeTab == .trash && viewModel.trashAccessDenied {
        trashPermissionBanner
      }

      contentArea

      Divider().background(ToolboxGlassTheme.swiftUISubtleDivider)
      footerBar
    }
    .padding(.top, 28)
    .frame(minWidth: 760, minHeight: 500)
    .background(JunkCleanerBlurBackground().ignoresSafeArea())
    .onAppear {
      if viewModel.items.isEmpty && !viewModel.isScanning {
        viewModel.startScan()
      }
    }
    .alert("确认彻底删除所选项目？", isPresented: $viewModel.pendingConfirmPermanent) {
      Button("取消", role: .cancel) {}
      Button("彻底删除", role: .destructive) {
        viewModel.executeClean(permanent: true)
      }
    } message: {
      Text("即将永久删除 \(viewModel.selectedItems.count) 项（约 \(SystemMetricsPolicy.formatBytes(viewModel.selectedTotalBytes))），操作不可恢复。")
    }
    .alert("确认清空废纸篓？", isPresented: $viewModel.pendingConfirmEmptyTrash) {
      Button("取消", role: .cancel) {}
      Button("清空废纸篓", role: .destructive) {
        viewModel.emptyTrashNow()
      }
    } message: {
      if viewModel.trashItems.isEmpty && viewModel.trashAccessDenied {
        Text("将调用访达清空废纸篓中的所有文件，操作不可恢复。")
      } else {
        Text("将永久删除废纸篓中的 \(viewModel.trashItems.count) 项（约 \(SystemMetricsPolicy.formatBytes(viewModel.trashTotalBytes))），操作不可恢复。")
      }
    }
    .alert("包含废纸篓项目", isPresented: $viewModel.pendingConfirmMixedTrashMove) {
      Button("取消", role: .cancel) {}
      Button("继续清理", role: .destructive) {
        viewModel.executeClean(permanent: false)
      }
    } message: {
      Text("所选内容中包含已在废纸篓里的项目：普通缓存会先移入废纸篓，废纸篓项目将被直接永久删除（不可恢复）。")
    }
  }

  private var headerBar: some View {
    HStack(spacing: 12) {
      Image(systemName: "sparkles")
        .font(.system(size: 20, weight: .semibold))
        .foregroundColor(ToolboxGlassTheme.swiftUIAccentBlue)
        .frame(width: 34, height: 34)
        .background(
          RoundedRectangle(cornerRadius: 9, style: .continuous)
            .fill(ToolboxGlassTheme.swiftUIAccentBlue.opacity(0.14))
        )

      VStack(alignment: .leading, spacing: 2) {
        Text("垃圾清理")
          .font(.system(size: 16, weight: .semibold))
          .foregroundColor(ToolboxGlassTheme.swiftUILabelPrimary)
        Text(headerSubtitle)
          .font(.system(size: 11))
          .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
      }

      Spacer()

      Button {
        if viewModel.isScanning {
          viewModel.cancelScan()
        } else {
          viewModel.startScan()
        }
      } label: {
        HStack(spacing: 4) {
          Image(systemName: viewModel.isScanning ? "stop.fill" : "arrow.clockwise")
            .font(.system(size: 10.5, weight: .semibold))
          Text(viewModel.isScanning ? "停止扫描" : "重新扫描")
            .font(.system(size: 11.5, weight: .medium))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
      }
      .buttonStyle(.toolboxGlass(.clear, cornerRadius: 8))
      .disabled(viewModel.isCleaning)
    }
    .padding(.horizontal, 18)
    .padding(.top, 4)
    .padding(.bottom, 12)
  }

  private var headerSubtitle: String {
    if viewModel.isScanning {
      return viewModel.scanStatusText
    }
    if viewModel.items.isEmpty {
      return "已严格排除系统、微信/企业微信、钥匙串与桌面文稿"
    }
    let extra = viewModel.skippedRestrictedCount > 0 ? " · 已跳过受限目录 \(viewModel.skippedRestrictedCount) 处" : ""
    return String(
      format: "共发现 %d 项（约 %@）· 耗时 %.1fs%@",
      viewModel.items.count,
      SystemMetricsPolicy.formatBytes(viewModel.totalBytesAll),
      viewModel.lastElapsedSeconds,
      extra
    )
  }

  private var filterBar: some View {
    HStack(spacing: 8) {
      filterChip(.all, size: viewModel.totalBytesAll)
      filterChip(.safe, size: viewModel.safeTotalBytes)
      filterChip(.dev, size: viewModel.devTotalBytes)
      filterChip(.trash, size: viewModel.trashTotalBytes)

      Spacer()

      if !viewModel.filteredItems.isEmpty {
        Button {
          viewModel.toggleSelectAllFiltered()
        } label: {
          Text(viewModel.allFilteredSelected ? "取消全选" : "全选当前")
            .font(.system(size: 11, weight: .medium))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
        }
        .buttonStyle(.toolboxGlass(.subtle, cornerRadius: 6))
      }
    }
    .padding(.horizontal, 18)
    .padding(.bottom, 10)
  }

  private func filterChip(_ tab: JunkCleanerViewModel.FilterTab, size: UInt64) -> some View {
    let selected = (viewModel.activeTab == tab)
    return Button {
      viewModel.activeTab = tab
    } label: {
      HStack(spacing: 5) {
        Text(tab.rawValue)
          .font(.system(size: 11.5, weight: selected ? .semibold : .medium))
        if size > 0 {
          Text(SystemMetricsPolicy.formatBytes(size))
            .font(.system(size: 10).monospacedDigit())
            .foregroundColor(selected ? ToolboxGlassTheme.swiftUIAccentBlue : ToolboxGlassTheme.swiftUILabelMuted)
        }
      }
      .foregroundColor(selected ? ToolboxGlassTheme.swiftUIAccentBlue : ToolboxGlassTheme.swiftUILabelPrimary)
      .padding(.horizontal, 11)
      .padding(.vertical, 5)
      .background(
        Capsule(style: .continuous)
          .fill(selected ? ToolboxGlassTheme.swiftUIAccentBlue.opacity(0.16) : ToolboxGlassTheme.swiftUIPlainWellFill)
      )
      .overlay(
        Capsule(style: .continuous)
          .strokeBorder(
            selected ? ToolboxGlassTheme.swiftUIAccentBlue.opacity(0.42) : ToolboxGlassTheme.swiftUISubtleDivider,
            lineWidth: 0.7
          )
      )
    }
    .buttonStyle(.plain)
  }

  private func statusBannerView(_ text: String) -> some View {
    HStack(spacing: 8) {
      Image(systemName: "checkmark.circle.fill")
        .foregroundColor(ToolboxGlassTheme.swiftUISwitchGreen)
      Text(text)
        .font(.system(size: 11.5))
        .foregroundColor(ToolboxGlassTheme.swiftUILabelPrimary)
      Spacer()
      Button {
        viewModel.statusBanner = nil
      } label: {
        Image(systemName: "xmark")
          .font(.system(size: 10, weight: .semibold))
          .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
      }
      .buttonStyle(.plain)
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 8)
    .background(ToolboxGlassTheme.swiftUISwitchGreen.opacity(0.12))
  }

  private var trashPermissionBanner: some View {
    HStack(spacing: 8) {
      Image(systemName: "lock.shield")
        .foregroundColor(ToolboxGlassTheme.swiftUIWarningOrange)
      Text("读取废纸篓明细需要「完全磁盘访问权限」；你也可以直接点下方「清空废纸篓」通过访达安全清空。")
        .font(.system(size: 11))
        .foregroundColor(ToolboxGlassTheme.swiftUILabelPrimary)
      Spacer()
      Button {
        viewModel.openTrashInFinder()
      } label: {
        Text("打开废纸篓")
          .font(.system(size: 11, weight: .medium))
          .padding(.horizontal, 9)
          .padding(.vertical, 4)
      }
      .buttonStyle(.toolboxGlass(.clear, cornerRadius: 6))

      Button {
        viewModel.openFullDiskAccessSettings()
      } label: {
        Text("去授权")
          .font(.system(size: 11, weight: .medium))
          .padding(.horizontal, 9)
          .padding(.vertical, 4)
      }
      .buttonStyle(.toolboxGlass(.clear, cornerRadius: 6))
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 8)
    .background(ToolboxGlassTheme.swiftUIWarningOrange.opacity(0.12))
  }

  private var contentArea: some View {
    Group {
      if viewModel.isScanning && viewModel.items.isEmpty {
        VStack(spacing: 10) {
          ProgressView()
          Text(viewModel.scanStatusText)
            .font(.system(size: 12))
            .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else if viewModel.filteredItems.isEmpty {
        VStack(spacing: 8) {
          Image(systemName: viewModel.activeTab == .trash ? "trash.slash" : "checkmark.seal")
            .font(.system(size: 32))
            .foregroundColor(ToolboxGlassTheme.swiftUILabelMuted)
          Text(viewModel.activeTab == .trash ? (viewModel.trashAccessDenied ? "未读取到废纸篓明细" : "废纸篓是空的") : "当前分类没有可清理项目")
            .font(.system(size: 13))
            .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        ScrollView {
          LazyVStack(spacing: 6) {
            ForEach(viewModel.filteredItems) { item in
              junkRow(item)
            }
          }
          .padding(.horizontal, 16)
          .padding(.vertical, 10)
        }
      }
    }
  }

  private func junkRow(_ item: JunkItem) -> some View {
    HStack(spacing: 10) {
      Button {
        viewModel.toggleItem(id: item.id)
      } label: {
        Image(systemName: item.isSelected ? "checkmark.square.fill" : "square")
          .font(.system(size: 15))
          .foregroundColor(item.isSelected ? ToolboxGlassTheme.swiftUIAccentBlue : ToolboxGlassTheme.swiftUILabelMuted)
      }
      .buttonStyle(.plain)

      tagBadge(for: item)

      VStack(alignment: .leading, spacing: 2) {
        HStack(spacing: 6) {
          Text(item.displayName)
            .font(.system(size: 12.5, weight: .medium))
            .foregroundColor(ToolboxGlassTheme.swiftUILabelPrimary)
            .lineLimit(1)
          if item.isRunningApp {
            Text("运行中")
              .font(.system(size: 9.5, weight: .medium))
              .foregroundColor(ToolboxGlassTheme.swiftUIWarningOrange)
              .padding(.horizontal, 5)
              .padding(.vertical, 1.5)
              .background(Capsule().fill(ToolboxGlassTheme.swiftUIWarningOrange.opacity(0.16)))
          }
        }
        Text(JunkCleanerPolicy.compactDisplayPath(item.path, homeDirectory: homeDir))
          .font(.system(size: 10.5))
          .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
          .lineLimit(1)
          .truncationMode(.middle)
      }

      Spacer()

      Text(SystemMetricsPolicy.formatBytes(item.sizeBytes))
        .font(.system(size: 12, weight: .medium).monospacedDigit())
        .foregroundColor(ToolboxGlassTheme.swiftUILabelPrimary)

      Button {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)])
      } label: {
        Image(systemName: "arrow.right.circle")
          .font(.system(size: 12))
          .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
          .frame(width: 24, height: 24)
      }
      .buttonStyle(.toolboxGlass(.subtle, cornerRadius: 6))
      .help("在访达中定位")
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 8)
    .background(
      RoundedRectangle(cornerRadius: 10, style: .continuous)
        .fill(ToolboxGlassTheme.swiftUIPlainWellFill)
        .overlay(
          RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(ToolboxGlassTheme.swiftUISubtleDivider, lineWidth: 0.6)
        )
    )
    .contentShape(Rectangle())
    .onTapGesture {
      viewModel.toggleItem(id: item.id)
    }
  }

  private func tagBadge(for item: JunkItem) -> some View {
    let color: Color
    switch item.category {
    case .updater:
      color = ToolboxGlassTheme.swiftUISwitchGreen
    case .logs:
      color = ToolboxGlassTheme.swiftUIAccentBlue
    case .appCache:
      color = ToolboxGlassTheme.swiftUIAccentBlue
    case .devCache:
      color = ToolboxGlassTheme.swiftUIWarningOrange
    case .trash:
      color = ToolboxGlassTheme.swiftUIDangerRed
    }
    return Text(item.category.riskLabel)
      .font(.system(size: 9.5, weight: .semibold))
      .foregroundColor(color)
      .frame(width: 48)
      .padding(.vertical, 3)
      .background(
        RoundedRectangle(cornerRadius: 5, style: .continuous)
          .fill(color.opacity(0.14))
      )
  }

  private var footerBar: some View {
    let disabled = viewModel.selectedItems.isEmpty || viewModel.isCleaning || viewModel.isScanning
    let canEmptyTrash = !viewModel.isCleaning && !viewModel.isScanning && (!viewModel.trashItems.isEmpty || viewModel.trashAccessDenied)

    return HStack(spacing: 10) {
      VStack(alignment: .leading, spacing: 1) {
        Text("已选 \(viewModel.selectedItems.count) 项 · 预计释放 \(SystemMetricsPolicy.formatBytes(viewModel.selectedTotalBytes))")
          .font(.system(size: 12, weight: .medium).monospacedDigit())
          .foregroundColor(ToolboxGlassTheme.swiftUILabelPrimary)
        Text("默认「移入废纸篓」可随时恢复；废纸篓项目将直接永久删除")
          .font(.system(size: 10))
          .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
      }

      Spacer()

      if canEmptyTrash {
        Button {
          viewModel.pendingConfirmEmptyTrash = true
        } label: {
          HStack(spacing: 4) {
            Image(systemName: "trash.slash")
            Text("清空废纸篓")
          }
          .font(.system(size: 11.5, weight: .medium))
          .foregroundColor(ToolboxGlassTheme.swiftUIDangerRed)
          .padding(.horizontal, 12)
          .padding(.vertical, 7)
        }
        .buttonStyle(.toolboxGlass(.clear, cornerRadius: 8))
      }

      Button {
        viewModel.triggerCleanToTrashOrPrompt()
      } label: {
        Text("移入废纸篓")
          .font(.system(size: 11.5, weight: .medium))
          .padding(.horizontal, 14)
          .padding(.vertical, 7)
      }
      .buttonStyle(.toolboxGlass(.clear, cornerRadius: 8))
      .opacity(disabled ? 0.45 : 1.0)
      .disabled(disabled)

      Button {
        viewModel.pendingConfirmPermanent = true
      } label: {
        HStack(spacing: 4) {
          Image(systemName: "trash.fill")
          Text(viewModel.isCleaning ? "清理中…" : "彻底删除所选")
        }
        .font(.system(size: 11.5, weight: .semibold))
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
      }
      .buttonStyle(.toolboxGlass(.tinted(ToolboxGlassTheme.swiftUIDangerRed), cornerRadius: 8))
      .opacity(disabled ? 0.45 : 1.0)
      .disabled(disabled)
    }
    .padding(.horizontal, 18)
    .padding(.vertical, 12)
  }
}

private struct JunkCleanerBlurBackground: NSViewRepresentable {
  func makeNSView(context: Context) -> NSView {
    let container = NSView()
    container.wantsLayer = true
    let cornerRadius: CGFloat = {
      if #available(macOS 26.0, *) { return 16 }
      return 10
    }()
    _ = ToolboxGlass.installGlass(in: container, cornerRadius: cornerRadius, style: .clear, tint: ToolboxGlassTheme.panelTint)
    return container
  }

  func updateNSView(_ nsView: NSView, context: Context) {}
}

/// 独立垃圾清理窗口控制器（按需创建，关闭即取消扫描并彻底释放）
final class JunkCleanerWindowController: NSObject, NSWindowDelegate {

  static let shared = JunkCleanerWindowController()

  private var window: NSWindow?
  private var viewModel: JunkCleanerViewModel?

  private override init() {}

  func show() {
    if let existing = window {
      existing.makeKeyAndOrderFront(nil)
      NSApp.activate(ignoringOtherApps: true)
      return
    }

    let vm = JunkCleanerViewModel()
    let hosting = NSHostingController(rootView: JunkCleanerWindowView(viewModel: vm))
    let win = NSWindow(contentViewController: hosting)
    win.title = "垃圾清理 — 工具箱"
    win.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
    win.titlebarAppearsTransparent = true
    win.isMovableByWindowBackground = true
    win.setContentSize(NSSize(width: 840, height: 560))
    win.minSize = NSSize(width: 760, height: 500)
    win.center()
    win.isReleasedWhenClosed = false
    win.isOpaque = false
    win.backgroundColor = .clear
    win.delegate = self

    self.viewModel = vm
    self.window = win

    win.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
  }

  func windowDidChangeScreen(_ notification: Notification) {
    guard let win = notification.object as? NSWindow else { return }
    WindowBackingScale.apply(win, for: win.screen)
  }

  func windowWillClose(_ notification: Notification) {
    viewModel?.cancelScan()
    viewModel = nil
    window?.contentViewController = nil
    window = nil
  }
}
