// Copyright 2026 Toolbox. All rights reserved.
//
// AppUninstallerWindow.swift
// 独立软件卸载管理窗口：左栏应用列表 + 右栏关联文件扫描、勾选/全选与彻底删除

import AppKit
import SwiftUI

/// 窗口视图模型（仅窗口打开期间存在，关闭即销毁；主线程访问）
final class AppUninstallerViewModel: ObservableObject {

  enum SortMode: String, CaseIterable {
    case size = "按体积"
    case name = "按名称"
  }

  @Published var apps: [InstalledAppInfo] = []
  @Published var searchText: String = ""
  @Published var sortMode: SortMode = .size
  @Published var selectedAppID: String?

  @Published var relatedItems: [UninstallRelatedItem] = []
  @Published var restrictedDirectories: [String] = []
  @Published var isLoadingApps = false
  @Published var isScanningRelated = false
  @Published var isDeleting = false
  @Published var hasFullDiskAccess = true
  @Published var statusBanner: String?

  var filteredApps: [InstalledAppInfo] {
    let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let base = trimmed.isEmpty
      ? apps
      : apps.filter {
          $0.name.lowercased().contains(trimmed) ||
          ($0.bundleIdentifier?.lowercased().contains(trimmed) ?? false)
        }
    switch sortMode {
    case .size:
      return base.sorted { $0.sizeBytes > $1.sizeBytes }
    case .name:
      return base.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
  }

  var selectedApp: InstalledAppInfo? {
    apps.first { $0.id == selectedAppID }
  }

  var selectedRelatedItems: [UninstallRelatedItem] {
    relatedItems.filter(\.isSelected)
  }

  var selectedTotalBytes: UInt64 {
    selectedRelatedItems.reduce(0) { $0 &+ $1.sizeBytes }
  }

  var allSelected: Bool {
    !relatedItems.isEmpty && relatedItems.allSatisfy(\.isSelected)
  }

  func loadInstalledApps(keepSelection: Bool = false) {
    isLoadingApps = true
    statusBanner = nil
    hasFullDiskAccess = AppUninstallerScanner.hasFullDiskAccessHint()
    let previousID = keepSelection ? selectedAppID : nil

    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let scanned = AppUninstallerScanner.scanInstalledApps()
      DispatchQueue.main.async {
        guard let self else { return }
        self.apps = scanned
        self.isLoadingApps = false
        if let prev = previousID, scanned.contains(where: { $0.id == prev }) {
          self.selectApp(prev)
        } else if let first = self.filteredApps.first {
          self.selectApp(first.id)
        } else {
          self.selectedAppID = nil
          self.relatedItems = []
        }
      }
    }
  }

  func selectApp(_ appID: String?) {
    selectedAppID = appID
    statusBanner = nil
    guard let appID, let app = apps.first(where: { $0.id == appID }) else {
      relatedItems = []
      restrictedDirectories = []
      return
    }
    rescanRelated(for: app)
  }

  func rescanRelated(for app: InstalledAppInfo) {
    isScanningRelated = true
    let targetID = app.id
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let result = AppUninstallerScanner.scanRelatedItems(for: app)
      DispatchQueue.main.async {
        guard let self, self.selectedAppID == targetID else { return }
        self.relatedItems = result.items
        self.restrictedDirectories = result.restrictedDirectories
        self.isScanningRelated = false
      }
    }
  }

  func toggleAllSelection() {
    let target = !allSelected
    for idx in relatedItems.indices {
      relatedItems[idx].isSelected = target
    }
  }

  func toggleItemSelection(id: String) {
    guard let idx = relatedItems.firstIndex(where: { $0.id == id }) else { return }
    relatedItems[idx].isSelected.toggle()
  }

  func terminateSelectedApp() {
    guard let app = selectedApp else { return }
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      AppUninstallerScanner.stopAllRelatedProcesses(for: app)
      DispatchQueue.main.async {
        guard let self, let idx = self.apps.firstIndex(where: { $0.id == app.id }) else { return }
        self.apps[idx].isRunning = false
        self.statusBanner = "已停止「\(app.name)」及其关联后台进程"
      }
    }
  }

  func executeDelete(permanent: Bool) {
    let targets = selectedRelatedItems
    guard !targets.isEmpty, !isDeleting else { return }
    let appRemoved = targets.contains { $0.category == .appBundle }
    let currentApp = selectedApp
    isDeleting = true
    statusBanner = nil

    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let result = AppUninstallerScanner.deleteItems(targets, forApp: currentApp, permanent: permanent)
      DispatchQueue.main.async {
        guard let self else { return }
        self.isDeleting = false
        let actionLabel = permanent ? "彻底删除" : "移入废纸篓"
        if result.failedItems.isEmpty {
          self.statusBanner = "已\(actionLabel) \(result.removedPaths.count) 项，释放 \(SystemMetricsPolicy.formatBytes(result.freedBytes))"
        } else {
          let firstReason = result.failedItems.first?.reason ?? "未知错误"
          self.statusBanner = "成功 \(result.removedPaths.count) 项，失败 \(result.failedItems.count) 项（\(firstReason)）"
        }

        if appRemoved && result.removedPaths.contains(currentApp?.appBundlePath ?? "") {
          self.apps.removeAll { $0.id == currentApp?.id }
          self.selectedAppID = nil
          self.relatedItems = []
          if let next = self.filteredApps.first {
            self.selectApp(next.id)
          }
        } else if let app = currentApp {
          self.rescanRelated(for: app)
        }
      }
    }
  }

  func openFullDiskAccessSettings() {
    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
      NSWorkspace.shared.open(url)
    }
  }
}

/// 独立窗口 SwiftUI 主视图
struct AppUninstallerWindowView: View {

  @ObservedObject var viewModel: AppUninstallerViewModel
  @State private var showPermanentConfirm = false

  var body: some View {
    HStack(spacing: 0) {
      sidebarView
        .frame(width: 270)
        .background(ToolboxGlassTheme.swiftUIPlainWellFill)

      Divider()
        .background(ToolboxGlassTheme.swiftUISubtleDivider)

      detailPaneView
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    .padding(.top, 28)
    .frame(minWidth: 760, minHeight: 480)
    .background(UninstallerBlurBackground().ignoresSafeArea())
    .onAppear {
      if viewModel.apps.isEmpty {
        viewModel.loadInstalledApps()
      }
    }
    .alert("确认彻底删除所选项目？", isPresented: $showPermanentConfirm) {
      Button("取消", role: .cancel) {}
      Button("彻底删除", role: .destructive) {
        viewModel.executeDelete(permanent: true)
      }
    } message: {
      let count = viewModel.selectedRelatedItems.count
      let size = SystemMetricsPolicy.formatBytes(viewModel.selectedTotalBytes)
      let hasAdmin = viewModel.selectedRelatedItems.contains(where: \.requiresAdmin)
      let isRunning = viewModel.selectedApp?.isRunning == true
      Text(
        "即将永久删除 \(count) 项文件/文件夹（共约 \(size)），操作不可恢复。\n" +
        (isRunning ? "将先自动退出该软件及全部后台/菜单栏关联进程。\n" : "") +
        (hasAdmin ? "其中包含系统级文件，执行时系统会弹出管理员密码授权窗口。" : "请确认没有勾选其他软件共享的数据目录。")
      )
    }
  }

  // MARK: - 左栏：应用列表

  private var sidebarView: some View {
    VStack(spacing: 0) {
      VStack(spacing: 8) {
        HStack(spacing: 6) {
          Image(systemName: "magnifyingglass")
            .font(.system(size: 11))
            .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
          TextField("搜索已安装软件…", text: $viewModel.searchText)
            .textFieldStyle(.plain)
            .font(.system(size: 12))
            .foregroundColor(ToolboxGlassTheme.swiftUILabelPrimary)
          if !viewModel.searchText.isEmpty {
            Button(action: { viewModel.searchText = "" }) {
              Image(systemName: "xmark.circle.fill")
                .font(.system(size: 11))
                .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
            }
            .buttonStyle(.plain)
          }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(
          RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(ToolboxGlassTheme.swiftUIPlainWellFill)
            .overlay(
              RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(ToolboxGlassTheme.swiftUISubtleDivider, lineWidth: 0.5)
            )
        )

        HStack {
          Picker("", selection: $viewModel.sortMode) {
            ForEach(AppUninstallerViewModel.SortMode.allCases, id: \.self) { mode in
              Text(mode.rawValue).tag(mode)
            }
          }
          .pickerStyle(.segmented)
          .labelsHidden()

          Button(action: { viewModel.loadInstalledApps(keepSelection: true) }) {
            Image(systemName: "arrow.clockwise")
              .font(.system(size: 11))
              .frame(width: 24, height: 22)
          }
          .buttonStyle(.toolboxGlass(.clear, cornerRadius: 6))
          .help("重新扫描已安装软件")
        }
      }
      .padding(12)

      Divider()
        .background(ToolboxGlassTheme.swiftUISubtleDivider)

      if viewModel.isLoadingApps {
        VStack(spacing: 8) {
          ProgressView()
          Text("正在扫描已安装软件…")
            .font(.system(size: 11.5))
            .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        ScrollView {
          LazyVStack(spacing: 2) {
            ForEach(viewModel.filteredApps) { app in
              sidebarAppRow(app)
            }
          }
          .padding(.horizontal, 8)
          .padding(.vertical, 6)
        }
      }

      Divider()
        .background(ToolboxGlassTheme.swiftUISubtleDivider)

      HStack {
        Text("共 \(viewModel.filteredApps.count) 个应用")
          .font(.system(size: 10.5))
          .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
        Spacer()
        let total = viewModel.filteredApps.reduce(UInt64(0)) { $0 &+ $1.sizeBytes }
        Text(SystemMetricsPolicy.formatBytes(total))
          .font(.system(size: 10.5).monospacedDigit())
          .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
      }
      .padding(.horizontal, 12)
      .padding(.vertical, 8)
    }
  }

  private func sidebarAppRow(_ app: InstalledAppInfo) -> some View {
    let selected = viewModel.selectedAppID == app.id
    return Button(action: {
      viewModel.selectApp(app.id)
    }) {
      HStack(spacing: 8) {
        if let icon = app.icon {
          Image(nsImage: icon)
            .resizable()
            .interpolation(.high)
            .frame(width: 28, height: 28)
            .cornerRadius(6)
        } else {
          Image(systemName: "app.fill")
            .font(.system(size: 22))
            .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
            .frame(width: 28, height: 28)
        }

        VStack(alignment: .leading, spacing: 2) {
          HStack(spacing: 4) {
            Text(app.name)
              .font(.system(size: 12, weight: selected ? .semibold : .regular))
              .foregroundColor(ToolboxGlassTheme.swiftUILabelPrimary)
              .lineLimit(1)
            if app.isRunning {
              Circle()
                .fill(ToolboxGlassTheme.swiftUISwitchGreen)
                .frame(width: 6, height: 6)
                .help("正在运行")
            }
          }
          Text(app.version.isEmpty ? " " : "v\(app.version)")
            .font(.system(size: 10))
            .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
            .lineLimit(1)
        }

        Spacer(minLength: 4)

        Text(SystemMetricsPolicy.formatBytes(app.sizeBytes))
          .font(.system(size: 10.5).monospacedDigit())
          .foregroundColor(selected ? ToolboxGlassTheme.swiftUILabelPrimary : ToolboxGlassTheme.swiftUILabelSecondary)
      }
      .padding(.horizontal, 8)
      .padding(.vertical, 6)
      .background(
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .fill(selected ? ToolboxGlassTheme.swiftUIAccentBlue.opacity(0.20) : Color.clear)
      )
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
  }

  // MARK: - 右栏：关联文件清单与操作

  private var detailPaneView: some View {
    VStack(spacing: 0) {
      if let app = viewModel.selectedApp {
        appHeader(app)

        if !viewModel.hasFullDiskAccess || !viewModel.restrictedDirectories.isEmpty {
          fdaHintBanner
        }

        if let banner = viewModel.statusBanner {
          HStack(spacing: 6) {
            Image(systemName: "checkmark.circle.fill")
              .foregroundColor(ToolboxGlassTheme.swiftUISwitchGreen)
            Text(banner)
              .font(.system(size: 11.5))
              .foregroundColor(ToolboxGlassTheme.swiftUILabelPrimary)
            Spacer()
          }
          .padding(.horizontal, 14)
          .padding(.vertical, 7)
          .background(ToolboxGlassTheme.swiftUIPlainWellFill)
        }

        selectionToolbar(app)

        Divider()
          .background(ToolboxGlassTheme.swiftUISubtleDivider)

        if viewModel.isScanningRelated {
          VStack(spacing: 8) {
            ProgressView()
            Text("正在扫描关联文件与残留文件夹…")
              .font(.system(size: 12))
              .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
          }
          .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
          ScrollView {
            LazyVStack(spacing: 4) {
              ForEach(viewModel.relatedItems) { item in
                relatedItemRow(item)
              }
            }
            .padding(12)
          }
        }

        Divider()
          .background(ToolboxGlassTheme.swiftUISubtleDivider)

        actionFooter
      } else {
        VStack(spacing: 8) {
          Image(systemName: "trash.square")
            .font(.system(size: 36))
            .foregroundColor(ToolboxGlassTheme.swiftUILabelMuted)
          Text("在左侧选择一个软件，查看并勾选要彻底删除的关联文件夹")
            .font(.system(size: 12.5))
            .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    }
  }

  private func appHeader(_ app: InstalledAppInfo) -> some View {
    HStack(spacing: 12) {
      if let icon = app.icon {
        Image(nsImage: icon)
          .resizable()
          .interpolation(.high)
          .frame(width: 46, height: 46)
          .cornerRadius(10)
      }

      VStack(alignment: .leading, spacing: 3) {
        HStack(spacing: 8) {
          Text(app.name)
            .font(.system(size: 16, weight: .semibold))
            .foregroundColor(ToolboxGlassTheme.swiftUILabelPrimary)
          if !app.version.isEmpty {
            Text("v\(app.version)")
              .font(.system(size: 11))
              .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
          }
          if app.isRunning {
            Text("正在运行")
              .font(.system(size: 10, weight: .medium))
              .foregroundColor(ToolboxGlassTheme.swiftUISwitchGreenText)
              .padding(.horizontal, 6)
              .padding(.vertical, 2)
              .background(Capsule().fill(ToolboxGlassTheme.swiftUISwitchGreen.opacity(0.20)))
          }
        }
        Text(app.bundleIdentifier ?? app.appBundlePath)
          .font(.system(size: 11))
          .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
          .lineLimit(1)
          .truncationMode(.middle)
      }

      Spacer()

      if app.isRunning {
        Button {
          viewModel.terminateSelectedApp()
        } label: {
          Text("先退出")
            .font(.system(size: 11, weight: .semibold))
            .padding(.horizontal, 11)
            .padding(.vertical, 5)
        }
        .buttonStyle(.toolboxGlass(.tinted(Color(red: 0.88, green: 0.44, blue: 0.04)), cornerRadius: 7))
      }

      Button(action: {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: app.appBundlePath)])
      }) {
        HStack(spacing: 4) {
          Image(systemName: "folder")
          Text("访达显示")
        }
        .font(.system(size: 11, weight: .medium))
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
      }
      .buttonStyle(.toolboxGlass(.clear, cornerRadius: 7))
    }
    .padding(14)
    .background(ToolboxGlassTheme.swiftUIPlainWellFill.opacity(0.5))
  }

  private var fdaHintBanner: some View {
    HStack(spacing: 8) {
      Image(systemName: "lock.shield")
        .foregroundColor(ToolboxGlassTheme.swiftUIWarningOrange)
      Text("部分沙盒容器（如 Containers / Group Containers）受系统保护，授予「完全磁盘访问权限」可扫描更彻底")
        .font(.system(size: 11))
        .foregroundColor(ToolboxGlassTheme.swiftUILabelPrimary)
        .lineLimit(2)
      Spacer()
      Button {
        viewModel.openFullDiskAccessSettings()
      } label: {
        Text("去设置")
          .font(.system(size: 11, weight: .medium))
          .foregroundColor(ToolboxGlassTheme.swiftUIAccentBlue)
          .padding(.horizontal, 10)
          .padding(.vertical, 4)
      }
      .buttonStyle(.toolboxGlass(.clear))
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 8)
    .background(ToolboxGlassTheme.swiftUIWarningOrange.opacity(0.12))
  }

  private func selectionToolbar(_ app: InstalledAppInfo) -> some View {
    HStack(spacing: 10) {
      Button(action: {
        viewModel.toggleAllSelection()
      }) {
        HStack(spacing: 6) {
          Image(systemName: viewModel.allSelected ? "checkmark.square.fill" : "square")
            .foregroundColor(viewModel.allSelected ? ToolboxGlassTheme.swiftUIAccentBlue : ToolboxGlassTheme.swiftUILabelSecondary)
          Text(viewModel.allSelected ? "取消全选" : "全选")
            .font(.system(size: 11.5, weight: .medium))
            .foregroundColor(ToolboxGlassTheme.swiftUILabelPrimary)
        }
      }
      .buttonStyle(.plain)

      Text("共发现 \(viewModel.relatedItems.count) 项关联文件/文件夹")
        .font(.system(size: 11))
        .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)

      Spacer()

      Button(action: {
        viewModel.rescanRelated(for: app)
      }) {
        HStack(spacing: 4) {
          Image(systemName: "arrow.clockwise")
          Text("重新扫描")
        }
        .font(.system(size: 11, weight: .medium))
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
      }
      .buttonStyle(.toolboxGlass(.subtle, cornerRadius: 6))
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 8)
  }

  private func relatedItemRow(_ item: UninstallRelatedItem) -> some View {
    HStack(spacing: 10) {
      Button(action: {
        viewModel.toggleItemSelection(id: item.id)
      }) {
        Image(systemName: item.isSelected ? "checkmark.square.fill" : "square")
          .font(.system(size: 14))
          .foregroundColor(item.isSelected ? ToolboxGlassTheme.swiftUIAccentBlue : ToolboxGlassTheme.swiftUILabelMuted)
      }
      .buttonStyle(.plain)

      Text(item.category.rawValue)
        .font(.system(size: 9.5, weight: .medium))
        .foregroundColor(categoryColor(item.category))
        .padding(.horizontal, 6)
        .padding(.vertical, 2.5)
        .frame(width: 68)
        .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(categoryColor(item.category).opacity(0.14)))

      VStack(alignment: .leading, spacing: 2) {
        HStack(spacing: 5) {
          Text(item.displayName)
            .font(.system(size: 11.5, weight: .medium))
            .foregroundColor(ToolboxGlassTheme.swiftUILabelPrimary)
            .lineLimit(1)
          if item.requiresAdmin {
            Image(systemName: "lock.fill")
              .font(.system(size: 9))
              .foregroundColor(ToolboxGlassTheme.swiftUIWarningOrange)
              .help("删除此项需要管理员密码授权")
          }
        }
        Text(item.path)
          .font(.system(size: 10))
          .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
          .lineLimit(1)
          .truncationMode(.middle)
      }

      Spacer(minLength: 6)

      Text(SystemMetricsPolicy.formatBytes(item.sizeBytes))
        .font(.system(size: 11).monospacedDigit())
        .foregroundColor(ToolboxGlassTheme.swiftUILabelPrimary)

      Button(action: {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)])
      }) {
        Image(systemName: "arrow.right.circle")
          .font(.system(size: 12))
          .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
      }
      .buttonStyle(.toolboxGlass(.subtle, cornerRadius: 5))
      .help("在访达中定位")
    }
    .padding(.horizontal, 10)
    .padding(.vertical, 7)
    .background(
      RoundedRectangle(cornerRadius: 8, style: .continuous)
        .fill(item.isSelected ? ToolboxGlassTheme.swiftUIPlainWellFill : Color.clear)
    )
    .contentShape(Rectangle())
    .onTapGesture {
      viewModel.toggleItemSelection(id: item.id)
    }
  }

  private func categoryColor(_ category: UninstallItemCategory) -> Color {
    switch category {
    case .appBundle: return ToolboxGlassTheme.swiftUIAccentBlue
    case .appSupport: return ToolboxGlassTheme.swiftUISwitchGreen
    case .caches, .webData: return ToolboxGlassTheme.swiftUIWarningOrange
    case .container, .groupContainer: return Color(red: 0.62, green: 0.44, blue: 0.92)
    case .launchItem, .helperTool: return ToolboxGlassTheme.swiftUIDangerRed
    default: return ToolboxGlassTheme.swiftUILabelSecondary
    }
  }

  private var actionFooter: some View {
    let disabled = viewModel.selectedRelatedItems.isEmpty || viewModel.isDeleting
    return HStack(spacing: 12) {
      VStack(alignment: .leading, spacing: 1) {
        Text("已勾选 \(viewModel.selectedRelatedItems.count) 项")
          .font(.system(size: 11.5, weight: .medium))
          .foregroundColor(ToolboxGlassTheme.swiftUILabelPrimary)
        Text("预计释放 \(SystemMetricsPolicy.formatBytes(viewModel.selectedTotalBytes))")
          .font(.system(size: 10.5).monospacedDigit())
          .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
      }

      Spacer()

      if viewModel.isDeleting {
        ProgressView()
          .scaleEffect(0.75)
        Text("正在清理…")
          .font(.system(size: 11.5))
          .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
      }

      Button(action: {
        viewModel.executeDelete(permanent: false)
      }) {
        Text("移入废纸篓")
          .font(.system(size: 12, weight: .medium))
          .padding(.horizontal, 14)
          .padding(.vertical, 7)
      }
      .buttonStyle(.toolboxGlass(.clear, cornerRadius: 8))
      .opacity(disabled ? 0.45 : 1.0)
      .disabled(disabled)

      Button(action: {
        showPermanentConfirm = true
      }) {
        HStack(spacing: 5) {
          Image(systemName: "trash.fill")
            .font(.system(size: 11))
          Text("彻底删除所选")
            .font(.system(size: 12, weight: .semibold))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
      }
      .buttonStyle(.toolboxGlass(.tinted(ToolboxGlassTheme.swiftUIDangerRed), cornerRadius: 8))
      .opacity(disabled ? 0.45 : 1.0)
      .disabled(disabled)
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 11)
    .background(ToolboxGlassTheme.swiftUIPlainWellFill)
  }
}

private struct UninstallerBlurBackground: NSViewRepresentable {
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

/// 独立卸载管理窗口控制器（按需创建，关闭即释放；主线程访问）
final class AppUninstallerWindowController: NSObject, NSWindowDelegate {

  static let shared = AppUninstallerWindowController()

  private var window: NSWindow?
  private var viewModel: AppUninstallerViewModel?

  private override init() {}

  func show() {
    if let existing = window {
      existing.makeKeyAndOrderFront(nil)
      NSApp.activate(ignoringOtherApps: true)
      return
    }

    let vm = AppUninstallerViewModel()
    let hosting = NSHostingController(rootView: AppUninstallerWindowView(viewModel: vm))
    let win = NSWindow(contentViewController: hosting)
    win.title = "软件卸载 — 工具箱"
    win.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
    win.titlebarAppearsTransparent = true
    win.isMovableByWindowBackground = true
    win.setContentSize(NSSize(width: 860, height: 560))
    win.minSize = NSSize(width: 760, height: 480)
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
    window = nil
    viewModel = nil
  }
}
