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
    let running = NSWorkspace.shared.runningApplications.filter {
      $0.bundleURL?.path == app.appBundlePath ||
      (app.bundleIdentifier != nil && $0.bundleIdentifier == app.bundleIdentifier)
    }
    for instance in running {
      _ = instance.terminate()
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in
      guard let self, let idx = self.apps.firstIndex(where: { $0.id == app.id }) else { return }
      let stillRunning = NSWorkspace.shared.runningApplications.contains {
        $0.bundleURL?.path == app.appBundlePath
      }
      self.apps[idx].isRunning = stillRunning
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
      let result = AppUninstallerScanner.deleteItems(targets, permanent: permanent)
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
        .background(Color.black.opacity(0.28))

      Divider()
        .background(Color.white.opacity(0.1))

      detailPaneView
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    .frame(minWidth: 760, minHeight: 480)
    .background(UninstallerBlurBackground())
    .preferredColorScheme(.dark)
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
      Text(
        "即将永久删除 \(count) 项文件/文件夹（共约 \(size)），操作不可恢复。\n" +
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
            .foregroundColor(.white.opacity(0.45))
          TextField("搜索已安装软件…", text: $viewModel.searchText)
            .textFieldStyle(.plain)
            .font(.system(size: 12))
            .foregroundColor(.white)
          if !viewModel.searchText.isEmpty {
            Button(action: { viewModel.searchText = "" }) {
              Image(systemName: "xmark.circle.fill")
                .font(.system(size: 11))
                .foregroundColor(.white.opacity(0.45))
            }
            .buttonStyle(.plain)
          }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.08)))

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
              .foregroundColor(.white.opacity(0.7))
              .frame(width: 24, height: 22)
              .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.08)))
          }
          .buttonStyle(.plain)
          .help("重新扫描已安装软件")
        }
      }
      .padding(12)

      Divider()
        .background(Color.white.opacity(0.08))

      if viewModel.isLoadingApps {
        VStack(spacing: 8) {
          ProgressView()
          Text("正在扫描已安装软件…")
            .font(.system(size: 11.5))
            .foregroundColor(.white.opacity(0.55))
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
        .background(Color.white.opacity(0.08))

      HStack {
        Text("共 \(viewModel.filteredApps.count) 个应用")
          .font(.system(size: 10.5))
          .foregroundColor(.white.opacity(0.5))
        Spacer()
        let total = viewModel.filteredApps.reduce(UInt64(0)) { $0 &+ $1.sizeBytes }
        Text(SystemMetricsPolicy.formatBytes(total))
          .font(.system(size: 10.5).monospacedDigit())
          .foregroundColor(.white.opacity(0.5))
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
            .foregroundColor(.white.opacity(0.5))
            .frame(width: 28, height: 28)
        }

        VStack(alignment: .leading, spacing: 2) {
          HStack(spacing: 4) {
            Text(app.name)
              .font(.system(size: 12, weight: selected ? .semibold : .regular))
              .foregroundColor(.white.opacity(0.94))
              .lineLimit(1)
            if app.isRunning {
              Circle()
                .fill(Color(red: 0.188, green: 0.82, blue: 0.345))
                .frame(width: 6, height: 6)
                .help("正在运行")
            }
          }
          Text(app.version.isEmpty ? " " : "v\(app.version)")
            .font(.system(size: 10))
            .foregroundColor(.white.opacity(0.45))
            .lineLimit(1)
        }

        Spacer(minLength: 4)

        Text(SystemMetricsPolicy.formatBytes(app.sizeBytes))
          .font(.system(size: 10.5).monospacedDigit())
          .foregroundColor(.white.opacity(selected ? 0.9 : 0.58))
      }
      .padding(.horizontal, 8)
      .padding(.vertical, 6)
      .background(
        RoundedRectangle(cornerRadius: 8)
          .fill(selected ? Color(red: 0.25, green: 0.55, blue: 0.95).opacity(0.35) : Color.clear)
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
              .foregroundColor(Color(red: 0.188, green: 0.82, blue: 0.345))
            Text(banner)
              .font(.system(size: 11.5))
              .foregroundColor(.white.opacity(0.9))
            Spacer()
          }
          .padding(.horizontal, 14)
          .padding(.vertical, 7)
          .background(Color.white.opacity(0.06))
        }

        selectionToolbar(app)

        Divider()
          .background(Color.white.opacity(0.08))

        if viewModel.isScanningRelated {
          VStack(spacing: 8) {
            ProgressView()
            Text("正在扫描关联文件与残留文件夹…")
              .font(.system(size: 12))
              .foregroundColor(.white.opacity(0.6))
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
          .background(Color.white.opacity(0.1))

        actionFooter
      } else {
        VStack(spacing: 8) {
          Image(systemName: "trash.square")
            .font(.system(size: 36))
            .foregroundColor(.white.opacity(0.28))
          Text("在左侧选择一个软件，查看并勾选要彻底删除的关联文件夹")
            .font(.system(size: 12.5))
            .foregroundColor(.white.opacity(0.55))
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
            .foregroundColor(.white)
          if !app.version.isEmpty {
            Text("v\(app.version)")
              .font(.system(size: 11))
              .foregroundColor(.white.opacity(0.55))
          }
          if app.isRunning {
            Text("正在运行")
              .font(.system(size: 10, weight: .medium))
              .foregroundColor(Color(red: 0.188, green: 0.82, blue: 0.345))
              .padding(.horizontal, 6)
              .padding(.vertical, 2)
              .background(Capsule().fill(Color(red: 0.188, green: 0.82, blue: 0.345).opacity(0.16)))
          }
        }
        Text(app.bundleIdentifier ?? app.appBundlePath)
          .font(.system(size: 11))
          .foregroundColor(.white.opacity(0.52))
          .lineLimit(1)
          .truncationMode(.middle)
      }

      Spacer()

      if app.isRunning {
        Button("先退出") {
          viewModel.terminateSelectedApp()
        }
        .buttonStyle(.plain)
        .font(.system(size: 11, weight: .medium))
        .foregroundColor(.white)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.orange.opacity(0.38)))
      }

      Button(action: {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: app.appBundlePath)])
      }) {
        HStack(spacing: 4) {
          Image(systemName: "folder")
          Text("访达显示")
        }
        .font(.system(size: 11))
        .foregroundColor(.white.opacity(0.85))
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.1)))
      }
      .buttonStyle(.plain)
    }
    .padding(14)
    .background(Color.white.opacity(0.03))
  }

  private var fdaHintBanner: some View {
    HStack(spacing: 8) {
      Image(systemName: "lock.shield")
        .foregroundColor(.orange)
      Text("部分沙盒容器（如 Containers / Group Containers）受系统保护，授予「完全磁盘访问权限」可扫描更彻底")
        .font(.system(size: 11))
        .foregroundColor(.white.opacity(0.82))
        .lineLimit(2)
      Spacer()
      Button("去设置") {
        viewModel.openFullDiskAccessSettings()
      }
      .buttonStyle(.plain)
      .font(.system(size: 11, weight: .medium))
      .foregroundColor(Color(red: 0.4, green: 0.8, blue: 1))
      .padding(.horizontal, 9)
      .padding(.vertical, 4)
      .background(Capsule().fill(Color.white.opacity(0.1)))
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 8)
    .background(Color.orange.opacity(0.12))
  }

  private func selectionToolbar(_ app: InstalledAppInfo) -> some View {
    HStack(spacing: 10) {
      Button(action: {
        viewModel.toggleAllSelection()
      }) {
        HStack(spacing: 6) {
          Image(systemName: viewModel.allSelected ? "checkmark.square.fill" : "square")
            .foregroundColor(viewModel.allSelected ? Color(red: 0.36, green: 0.74, blue: 1.0) : .white.opacity(0.5))
          Text(viewModel.allSelected ? "取消全选" : "全选")
            .font(.system(size: 11.5, weight: .medium))
            .foregroundColor(.white.opacity(0.9))
        }
      }
      .buttonStyle(.plain)

      Text("共发现 \(viewModel.relatedItems.count) 项关联文件/文件夹")
        .font(.system(size: 11))
        .foregroundColor(.white.opacity(0.52))

      Spacer()

      Button(action: {
        viewModel.rescanRelated(for: app)
      }) {
        HStack(spacing: 4) {
          Image(systemName: "arrow.clockwise")
          Text("重新扫描")
        }
        .font(.system(size: 11))
        .foregroundColor(.white.opacity(0.75))
      }
      .buttonStyle(.plain)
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
          .foregroundColor(item.isSelected ? Color(red: 0.36, green: 0.74, blue: 1.0) : .white.opacity(0.4))
      }
      .buttonStyle(.plain)

      Text(item.category.rawValue)
        .font(.system(size: 9.5, weight: .medium))
        .foregroundColor(categoryColor(item.category))
        .padding(.horizontal, 6)
        .padding(.vertical, 2.5)
        .frame(width: 68)
        .background(RoundedRectangle(cornerRadius: 4).fill(categoryColor(item.category).opacity(0.16)))

      VStack(alignment: .leading, spacing: 2) {
        HStack(spacing: 5) {
          Text(item.displayName)
            .font(.system(size: 11.5, weight: .medium))
            .foregroundColor(.white.opacity(0.92))
            .lineLimit(1)
          if item.requiresAdmin {
            Image(systemName: "lock.fill")
              .font(.system(size: 9))
              .foregroundColor(.orange.opacity(0.85))
              .help("删除此项需要管理员密码授权")
          }
        }
        Text(item.path)
          .font(.system(size: 10))
          .foregroundColor(.white.opacity(0.44))
          .lineLimit(1)
          .truncationMode(.middle)
      }

      Spacer(minLength: 6)

      Text(SystemMetricsPolicy.formatBytes(item.sizeBytes))
        .font(.system(size: 11).monospacedDigit())
        .foregroundColor(.white.opacity(0.75))

      Button(action: {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)])
      }) {
        Image(systemName: "arrow.right.circle")
          .font(.system(size: 12))
          .foregroundColor(.white.opacity(0.42))
      }
      .buttonStyle(.plain)
      .help("在访达中定位")
    }
    .padding(.horizontal, 10)
    .padding(.vertical, 7)
    .background(
      RoundedRectangle(cornerRadius: 8)
        .fill(item.isSelected ? Color.white.opacity(0.06) : Color.white.opacity(0.02))
    )
    .contentShape(Rectangle())
    .onTapGesture {
      viewModel.toggleItemSelection(id: item.id)
    }
  }

  private func categoryColor(_ category: UninstallItemCategory) -> Color {
    switch category {
    case .appBundle: return Color(red: 0.4, green: 0.8, blue: 1.0)
    case .appSupport: return Color(red: 0.52, green: 0.78, blue: 0.45)
    case .caches, .webData: return Color(red: 1.0, green: 0.72, blue: 0.3)
    case .container, .groupContainer: return Color(red: 0.76, green: 0.56, blue: 1.0)
    case .launchItem, .helperTool: return Color(red: 1.0, green: 0.48, blue: 0.45)
    default: return Color.white.opacity(0.72)
    }
  }

  private var actionFooter: some View {
    HStack(spacing: 12) {
      VStack(alignment: .leading, spacing: 1) {
        Text("已勾选 \(viewModel.selectedRelatedItems.count) 项")
          .font(.system(size: 11.5, weight: .medium))
          .foregroundColor(.white.opacity(0.9))
        Text("预计释放 \(SystemMetricsPolicy.formatBytes(viewModel.selectedTotalBytes))")
          .font(.system(size: 10.5).monospacedDigit())
          .foregroundColor(.white.opacity(0.55))
      }

      Spacer()

      if viewModel.isDeleting {
        ProgressView()
          .scaleEffect(0.75)
        Text("正在清理…")
          .font(.system(size: 11.5))
          .foregroundColor(.white.opacity(0.7))
      }

      Button(action: {
        viewModel.executeDelete(permanent: false)
      }) {
        Text("移入废纸篓")
          .font(.system(size: 12, weight: .medium))
          .foregroundColor(.white.opacity(0.88))
          .padding(.horizontal, 14)
          .padding(.vertical, 7)
          .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.12)))
      }
      .buttonStyle(.plain)
      .disabled(viewModel.selectedRelatedItems.isEmpty || viewModel.isDeleting)

      Button(action: {
        showPermanentConfirm = true
      }) {
        HStack(spacing: 5) {
          Image(systemName: "trash.fill")
            .font(.system(size: 11))
          Text("彻底删除所选")
            .font(.system(size: 12, weight: .semibold))
        }
        .foregroundColor(.white)
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
        .background(
          RoundedRectangle(cornerRadius: 8)
            .fill(viewModel.selectedRelatedItems.isEmpty ? Color.red.opacity(0.3) : Color(red: 0.88, green: 0.24, blue: 0.22))
        )
      }
      .buttonStyle(.plain)
      .disabled(viewModel.selectedRelatedItems.isEmpty || viewModel.isDeleting)
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 11)
    .background(Color.black.opacity(0.22))
  }
}

private struct UninstallerBlurBackground: NSViewRepresentable {
  func makeNSView(context: Context) -> NSVisualEffectView {
    let view = NSVisualEffectView()
    view.blendingMode = .behindWindow
    view.material = .sidebar
    view.state = .active
    view.appearance = NSAppearance(named: .darkAqua)
    return view
  }

  func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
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
    win.styleMask = [.titled, .closable, .miniaturizable, .resizable]
    win.setContentSize(NSSize(width: 860, height: 560))
    win.minSize = NSSize(width: 760, height: 480)
    win.center()
    win.isReleasedWhenClosed = false
    win.appearance = NSAppearance(named: .darkAqua)
    win.backgroundColor = NSColor(white: 0.1, alpha: 0.96)
    win.delegate = self

    self.viewModel = vm
    self.window = win

    win.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
  }

  func windowWillClose(_ notification: Notification) {
    window = nil
    viewModel = nil
  }
}
