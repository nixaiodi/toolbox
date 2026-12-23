// Copyright 2026 Toolbox. All rights reserved.
//
// DiskAnalyzerWindow.swift
// 独立磁盘空间分析窗口：借鉴 DaisyDisk 双层互动旭日图 + OmniDiskSweeper 排名列表 + 腾讯柠檬直觉清理

import AppKit
import SwiftUI

/// 磁盘分析统一配色板（深色毛玻璃下高辨识度、柔和协调）
private enum DiskPalette {
  static let colors: [Color] = [
    Color(red: 0.29, green: 0.62, blue: 1.00), // 蓝
    Color(red: 0.22, green: 0.78, blue: 0.72), // 青绿
    Color(red: 0.98, green: 0.65, blue: 0.22), // 暖橙
    Color(red: 0.66, green: 0.48, blue: 0.98), // 紫
    Color(red: 0.96, green: 0.40, blue: 0.50), // 粉红
    Color(red: 0.42, green: 0.80, blue: 0.36), // 鲜绿
    Color(red: 0.96, green: 0.80, blue: 0.26), // 亮黄
    Color(red: 0.30, green: 0.75, blue: 0.95), // 天蓝
    Color(red: 0.92, green: 0.52, blue: 0.34), // 珊瑚
    Color(red: 0.58, green: 0.70, blue: 0.95), // 淡蓝紫
  ]

  static let otherColor = Color.white.opacity(0.28)

  static func color(for index: Int) -> Color {
    if index < 0 { return otherColor }
    return colors[index % colors.count]
  }
}

/// 磁盘分析窗口视图模型（关闭窗口即释放）
final class DiskAnalyzerViewModel: ObservableObject {

  enum Phase {
    case home
    case scanning
    case results
  }

  @Published var phase: Phase = .home
  @Published var rootNode: DiskNode?
  @Published var currentNode: DiskNode?
  @Published var slices: [SunburstSlice] = []
  @Published var hoveredSliceID: String?
  @Published var hoveredNodeID: String?

  @Published var progress = DiskScanProgress(scannedFiles: 0, scannedBytes: 0, currentPath: "", skippedRestrictedCount: 0)
  @Published var elapsedSeconds: Double = 0
  @Published var skippedRestrictedCount: Int = 0
  @Published var wasCancelled: Bool = false
  @Published var hasFullDiskAccess: Bool = true
  @Published var statusBanner: String?

  @Published var diskTotalBytes: UInt64 = 0
  @Published var diskUsedBytes: UInt64 = 0

  @Published var pendingPermanentDeleteNode: DiskNode?

  private var activeScanner: DiskAnalyzerScanner?
  private var lastScanRootPath: String?

  init() {
    refreshOverview()
  }

  func refreshOverview() {
    hasFullDiskAccess = AppUninstallerScanner.hasFullDiskAccessHint()
    let url = URL(fileURLWithPath: "/")
    let keys: Set<URLResourceKey> = [
      .volumeTotalCapacityKey,
      .volumeAvailableCapacityForImportantUsageKey,
      .volumeAvailableCapacityKey,
    ]
    if let values = try? url.resourceValues(forKeys: keys),
       let total = values.volumeTotalCapacity, total > 0 {
      let avail = values.volumeAvailableCapacityForImportantUsage
        ?? values.volumeAvailableCapacity.map(Int64.init)
        ?? 0
      let metrics = SystemMetricsPolicy.diskMetrics(
        totalBytes: UInt64(max(0, total)),
        availableBytes: UInt64(max(0, avail))
      )
      diskTotalBytes = metrics.totalBytes
      diskUsedBytes = metrics.usedBytes
    }
  }

  func startScan(path: String) {
    cancelScan()
    statusBanner = nil
    hoveredSliceID = nil
    hoveredNodeID = nil
    lastScanRootPath = path
    progress = DiskScanProgress(scannedFiles: 0, scannedBytes: 0, currentPath: path, skippedRestrictedCount: 0)
    phase = .scanning

    let scanner = DiskAnalyzerScanner()
    activeScanner = scanner

    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let result = scanner.scan(rootPath: path) { snap in
        self?.progress = snap
      }
      DispatchQueue.main.async {
        guard let self else { return }
        self.activeScanner = nil
        self.rootNode = result.rootNode
        self.elapsedSeconds = result.elapsedSeconds
        self.skippedRestrictedCount = result.skippedRestrictedCount
        self.wasCancelled = result.wasCancelled
        self.navigate(to: result.rootNode)
        self.phase = .results
      }
    }
  }

  func cancelScan() {
    activeScanner?.cancel()
  }

  func chooseCustomFolder() {
    let panel = NSOpenPanel()
    panel.title = "选择要分析的文件夹或硬盘"
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.allowsMultipleSelection = false
    if panel.runModal() == .OK, let url = panel.url {
      startScan(path: url.path)
    }
  }

  func rescanCurrentRoot() {
    if let path = lastScanRootPath {
      startScan(path: path)
    }
  }

  func backToHome() {
    cancelScan()
    phase = .home
    rootNode = nil
    currentNode = nil
    slices = []
    statusBanner = nil
    refreshOverview()
  }

  func navigate(to node: DiskNode) {
    hoveredSliceID = nil
    hoveredNodeID = nil
    // 若该目录处于保留深度最底层、实际有体积但未展开子节点，自动按需钻取扫描该目录！
    if node.isDirectory && !node.isSyntheticGroup && node.children.isEmpty && node.sizeBytes > 0 {
      startScan(path: node.path)
      return
    }
    currentNode = node
    slices = DiskAnalyzerPolicy.buildSunburstSlices(for: node)
  }

  func navigateUp() {
    guard let parent = currentNode?.parent else { return }
    navigate(to: parent)
  }

  var breadcrumbs: [DiskNode] {
    guard let current = currentNode else { return [] }
    return DiskAnalyzerPolicy.breadcrumbChain(for: current)
  }

  var currentChildren: [DiskNode] {
    guard let current = currentNode else { return [] }
    return current.children.sorted { $0.sizeBytes > $1.sizeBytes }
  }

  /// 为右侧列表的节点匹配与左侧旭日图相同的颜色索引
  func colorIndex(for node: DiskNode) -> Int {
    if let match = slices.first(where: { $0.depth == 1 && $0.nodeID == node.id }) {
      return match.colorIndex
    }
    return -1
  }

  /// 移入废纸篓（按约定无需二次弹窗，直接移入并实时扣减树体积）
  func moveToTrash(_ node: DiskNode) {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    guard !node.isSyntheticGroup, DiskAnalyzerPolicy.canDelete(path: node.path, homeDirectory: home) else {
      statusBanner = "该路径受系统保护或为聚合项，已阻止删除"
      return
    }
    let url = URL(fileURLWithPath: node.path)
    do {
      try FileManager.default.trashItem(at: url, resultingItemURL: nil)
      let freed = node.sizeBytes
      DiskAnalyzerPolicy.removeNodeFromTree(node)
      if let cur = currentNode {
        slices = DiskAnalyzerPolicy.buildSunburstSlices(for: cur)
        objectWillChange.send()
      }
      statusBanner = "已将「\(node.name)」移入废纸篓（约 \(SystemMetricsPolicy.formatBytes(freed))）"
      refreshOverview()
    } catch {
      statusBanner = "移入废纸篓失败：\(error.localizedDescription)"
    }
  }

  /// 彻底删除（由弹窗确认后调用）
  func deletePermanently(_ node: DiskNode) {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    guard !node.isSyntheticGroup, DiskAnalyzerPolicy.canDelete(path: node.path, homeDirectory: home) else {
      statusBanner = "该路径受系统保护或为聚合项，已阻止删除"
      return
    }
    do {
      try FileManager.default.removeItem(atPath: node.path)
      let freed = node.sizeBytes
      DiskAnalyzerPolicy.removeNodeFromTree(node)
      if let cur = currentNode {
        slices = DiskAnalyzerPolicy.buildSunburstSlices(for: cur)
        objectWillChange.send()
      }
      statusBanner = "已彻底删除「\(node.name)」，释放 \(SystemMetricsPolicy.formatBytes(freed))"
      refreshOverview()
    } catch {
      statusBanner = "彻底删除失败：\(error.localizedDescription)"
    }
  }

  func openFullDiskAccessSettings() {
    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
      NSWorkspace.shared.open(url)
    }
  }
}

/// 磁盘分析主视图
struct DiskAnalyzerWindowView: View {

  @ObservedObject var viewModel: DiskAnalyzerViewModel

  var body: some View {
    Group {
      switch viewModel.phase {
      case .home:
        homeView
      case .scanning:
        scanningView
      case .results:
        resultsView
      }
    }
    .frame(minWidth: 880, minHeight: 560)
    .background(DiskAnalyzerBlurBackground())
    .preferredColorScheme(.dark)
    .alert(
      "确认彻底删除？",
      isPresented: Binding(
        get: { viewModel.pendingPermanentDeleteNode != nil },
        set: { if !$0 { viewModel.pendingPermanentDeleteNode = nil } }
      )
    ) {
      Button("取消", role: .cancel) {
        viewModel.pendingPermanentDeleteNode = nil
      }
      Button("彻底删除", role: .destructive) {
        if let target = viewModel.pendingPermanentDeleteNode {
          viewModel.pendingPermanentDeleteNode = nil
          viewModel.deletePermanently(target)
        }
      }
    } message: {
      if let target = viewModel.pendingPermanentDeleteNode {
        Text("即将永久删除「\(target.name)」（约 \(SystemMetricsPolicy.formatBytes(target.sizeBytes) )），操作不可恢复。\n路径：\(target.path)")
      }
    }
  }

  // MARK: - 1. 首页

  private var homeView: some View {
    VStack(spacing: 24) {
      Spacer()

      VStack(spacing: 8) {
        Image(systemName: "internaldrive.fill")
          .font(.system(size: 40))
          .foregroundColor(Color(red: 0.36, green: 0.78, blue: 1.0))
        Text("磁盘空间分析")
          .font(.system(size: 24, weight: .semibold))
          .foregroundColor(.white)
        Text("多核高速扫描 APFS 真实物理占用，可视化定位最占空间的文件夹")
          .font(.system(size: 12.5))
          .foregroundColor(.white.opacity(0.6))
      }

      // 启动盘容量总览条
      if viewModel.diskTotalBytes > 0 {
        let ratio = min(1.0, Double(viewModel.diskUsedBytes) / Double(max(1, viewModel.diskTotalBytes)))
        let freeBytes = viewModel.diskTotalBytes >= viewModel.diskUsedBytes
          ? viewModel.diskTotalBytes - viewModel.diskUsedBytes : 0
        VStack(spacing: 8) {
          HStack {
            Text("启动盘（Macintosh HD）")
              .font(.system(size: 12, weight: .medium))
              .foregroundColor(.white.opacity(0.88))
            Spacer()
            Text("已用 \(SystemMetricsPolicy.formatBytes(viewModel.diskUsedBytes)) / 共 \(SystemMetricsPolicy.formatBytes(viewModel.diskTotalBytes)) · 可用 \(SystemMetricsPolicy.formatBytes(freeBytes))")
              .font(.system(size: 11).monospacedDigit())
              .foregroundColor(.white.opacity(0.58))
          }
          GeometryReader { geo in
            ZStack(alignment: .leading) {
              Capsule().fill(Color.white.opacity(0.1))
              Capsule()
                .fill(ratio > 0.85 ? Color.orange : Color(red: 0.32, green: 0.68, blue: 1.0))
                .frame(width: max(8, geo.size.width * ratio))
            }
          }
          .frame(height: 10)
        }
        .padding(16)
        .frame(width: 620)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color.white.opacity(0.06)))
      }

      // 3 张快捷扫描入口卡片
      HStack(spacing: 14) {
        scanCard(
          icon: "house.fill",
          color: Color(red: 0.32, green: 0.72, blue: 1.0),
          title: "扫描主目录",
          subtitle: "推荐 · 极快\n覆盖下载/文稿/缓存/应用数据",
          action: { viewModel.startScan(path: FileManager.default.homeDirectoryForCurrentUser.path) }
        )
        scanCard(
          icon: "externaldrive.fill.badge.checkmark",
          color: Color(red: 0.62, green: 0.50, blue: 0.98),
          title: "扫描整块硬盘",
          subtitle: "自动跳过 APFS 镜像卷\n避免双倍统计虚标空间",
          action: { viewModel.startScan(path: "/") }
        )
        scanCard(
          icon: "folder.badge.plus",
          color: Color(red: 0.28, green: 0.80, blue: 0.68),
          title: "选择文件夹…",
          subtitle: "精准分析指定目录\n或外接固态硬盘",
          action: { viewModel.chooseCustomFolder() }
        )
      }
      .frame(width: 620)

      if !viewModel.hasFullDiskAccess {
        fdaTipRow
          .frame(width: 620)
      }

      Spacer()
    }
    .padding(24)
  }

  private func scanCard(icon: String, color: Color, title: String, subtitle: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      VStack(spacing: 10) {
        Image(systemName: icon)
          .font(.system(size: 24))
          .foregroundColor(color)
          .frame(width: 48, height: 48)
          .background(Circle().fill(color.opacity(0.16)))
        Text(title)
          .font(.system(size: 13.5, weight: .semibold))
          .foregroundColor(.white)
        Text(subtitle)
          .font(.system(size: 10.5))
          .foregroundColor(.white.opacity(0.55))
          .multilineTextAlignment(.center)
          .lineSpacing(2)
      }
      .frame(maxWidth: .infinity)
      .padding(.vertical, 18)
      .padding(.horizontal, 10)
      .background(RoundedRectangle(cornerRadius: 14).fill(Color.white.opacity(0.06)))
      .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.white.opacity(0.1), lineWidth: 0.6))
    }
    .buttonStyle(.plain)
  }

  private var fdaTipRow: some View {
    HStack(spacing: 8) {
      Image(systemName: "lock.shield")
        .foregroundColor(.orange)
      Text("提示：未授予「完全磁盘访问权限」时，部分受保护目录会被跳过；授予后扫描结果更完整。")
        .font(.system(size: 11))
        .foregroundColor(.white.opacity(0.76))
      Spacer()
      Button("去设置") {
        viewModel.openFullDiskAccessSettings()
      }
      .buttonStyle(.plain)
      .font(.system(size: 11, weight: .medium))
      .foregroundColor(Color(red: 0.4, green: 0.8, blue: 1))
      .padding(.horizontal, 10)
      .padding(.vertical, 4)
      .background(Capsule().fill(Color.white.opacity(0.1)))
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 8)
    .background(RoundedRectangle(cornerRadius: 10).fill(Color.orange.opacity(0.12)))
  }

  // MARK: - 2. 扫描中视图

  private var scanningView: some View {
    VStack(spacing: 18) {
      Spacer()
      ProgressView()
        .scaleEffect(1.25)
      Text("正在高速扫描磁盘…")
        .font(.system(size: 18, weight: .semibold))
        .foregroundColor(.white)
      HStack(spacing: 24) {
        VStack(spacing: 2) {
          Text(SystemMetricsPolicy.formatBytes(viewModel.progress.scannedBytes))
            .font(.system(size: 20, weight: .bold).monospacedDigit())
            .foregroundColor(Color(red: 0.36, green: 0.78, blue: 1.0))
          Text("已发现占用")
            .font(.system(size: 11))
            .foregroundColor(.white.opacity(0.5))
        }
        VStack(spacing: 2) {
          Text("\(viewModel.progress.scannedFiles)")
            .font(.system(size: 20, weight: .bold).monospacedDigit())
            .foregroundColor(.white)
          Text("已扫描文件")
            .font(.system(size: 11))
            .foregroundColor(.white.opacity(0.5))
        }
      }
      Text(viewModel.progress.currentPath)
        .font(.system(size: 11))
        .foregroundColor(.white.opacity(0.45))
        .lineLimit(1)
        .truncationMode(.middle)
        .frame(maxWidth: 540)

      Button("停止并查看已扫结果") {
        viewModel.cancelScan()
      }
      .buttonStyle(.plain)
      .font(.system(size: 12, weight: .medium))
      .foregroundColor(.white.opacity(0.9))
      .padding(.horizontal, 16)
      .padding(.vertical, 8)
      .background(Capsule().fill(Color.white.opacity(0.12)))
      Spacer()
    }
    .padding(24)
  }

  // MARK: - 3. 结果双视图（左旭日图 + 右层级列表）

  private var resultsView: some View {
    VStack(spacing: 0) {
      topNavBar

      if viewModel.skippedRestrictedCount > 0 && !viewModel.hasFullDiskAccess {
        fdaTipRow
          .padding(.horizontal, 14)
          .padding(.top, 8)
      }

      if let banner = viewModel.statusBanner {
        HStack(spacing: 6) {
          Image(systemName: "info.circle.fill")
            .foregroundColor(Color(red: 0.36, green: 0.78, blue: 1.0))
          Text(banner)
            .font(.system(size: 11.5))
            .foregroundColor(.white.opacity(0.9))
          Spacer()
          Button(action: { viewModel.statusBanner = nil }) {
            Image(systemName: "xmark")
              .font(.system(size: 10))
              .foregroundColor(.white.opacity(0.5))
          }
          .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(Color.white.opacity(0.06))
      }

      HStack(spacing: 0) {
        // 左侧：互动双层旭日图（借鉴 DaisyDisk）
        sunburstPane
          .frame(width: 410)

        Divider()
          .background(Color.white.opacity(0.1))

        // 右侧：占用降序排名列表（借鉴 OmniDiskSweeper / 腾讯柠檬）
        listPane
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
  }

  private var topNavBar: some View {
    HStack(spacing: 10) {
      Button(action: { viewModel.backToHome() }) {
        HStack(spacing: 4) {
          Image(systemName: "house")
          Text("首页")
        }
        .font(.system(size: 11.5))
        .foregroundColor(.white.opacity(0.85))
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.1)))
      }
      .buttonStyle(.plain)

      Button(action: { viewModel.navigateUp() }) {
        Image(systemName: "chevron.left")
          .font(.system(size: 11, weight: .semibold))
          .foregroundColor(viewModel.currentNode?.parent == nil ? .white.opacity(0.28) : .white.opacity(0.88))
          .frame(width: 26, height: 24)
          .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.08)))
      }
      .buttonStyle(.plain)
      .disabled(viewModel.currentNode?.parent == nil)
      .help("返回上一级")

      // 面包屑导航
      ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: 4) {
          ForEach(Array(viewModel.breadcrumbs.enumerated()), id: \.element.id) { idx, node in
            if idx > 0 {
              Image(systemName: "chevron.right")
                .font(.system(size: 9))
                .foregroundColor(.white.opacity(0.35))
            }
            Button(action: { viewModel.navigate(to: node) }) {
              Text(node.name)
                .font(.system(size: 11.5, weight: idx == viewModel.breadcrumbs.count - 1 ? .semibold : .regular))
                .foregroundColor(idx == viewModel.breadcrumbs.count - 1 ? .white : .white.opacity(0.62))
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(
                  RoundedRectangle(cornerRadius: 4)
                    .fill(idx == viewModel.breadcrumbs.count - 1 ? Color.white.opacity(0.1) : Color.clear)
                )
            }
            .buttonStyle(.plain)
          }
        }
      }

      Spacer(minLength: 8)

      let summaryText = String(format: "%.1fs", viewModel.elapsedSeconds) +
        (viewModel.wasCancelled ? "（部分）" : "")
      Text(summaryText)
        .font(.system(size: 10.5).monospacedDigit())
        .foregroundColor(.white.opacity(0.45))

      Button(action: { viewModel.rescanCurrentRoot() }) {
        Image(systemName: "arrow.clockwise")
          .font(.system(size: 11))
          .foregroundColor(.white.opacity(0.82))
          .frame(width: 26, height: 24)
          .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.08)))
      }
      .buttonStyle(.plain)
      .help("重新扫描")
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 10)
    .background(Color.black.opacity(0.24))
  }

  private var sunburstPane: some View {
    VStack(spacing: 12) {
      Spacer(minLength: 8)

      if let cur = viewModel.currentNode {
        SunburstChartView(
          slices: viewModel.slices,
          centerTitle: hoveredSlice?.name ?? cur.name,
          centerSize: SystemMetricsPolicy.formatBytes(hoveredSlice?.sizeBytes ?? cur.sizeBytes),
          centerSubtitle: hoveredSlice.map { DiskAnalyzerPolicy.formatPercent($0.percent) }
            ?? "\(cur.fileCount) 个文件",
          highlightedSliceID: viewModel.hoveredSliceID,
          highlightedNodeID: viewModel.hoveredNodeID,
          onHoverSlice: { slice in
            viewModel.hoveredSliceID = slice?.id
            viewModel.hoveredNodeID = slice?.nodeID
          },
          onClickSlice: { slice in
            guard !slice.isSyntheticGroup, slice.isDirectory else { return }
            if let match = findNode(id: slice.nodeID, in: cur) {
              viewModel.navigate(to: match)
            }
          },
          onClickCenter: {
            viewModel.navigateUp()
          }
        )
        .frame(width: 340, height: 340)
      }

      Text("悬停扇区联动预览 · 点击目录钻取 · 点圆心返回上一级")
        .font(.system(size: 10.5))
        .foregroundColor(.white.opacity(0.45))

      Spacer(minLength: 8)
    }
    .padding(16)
  }

  private var hoveredSlice: SunburstSlice? {
    if let sid = viewModel.hoveredSliceID {
      return viewModel.slices.first { $0.id == sid }
    }
    if let nid = viewModel.hoveredNodeID {
      return viewModel.slices.first { $0.depth == 1 && $0.nodeID == nid }
    }
    return nil
  }

  private func findNode(id: String, in root: DiskNode) -> DiskNode? {
    if root.id == id { return root }
    for child in root.children {
      if child.id == id { return child }
      if let found = findNode(id: id, in: child) { return found }
    }
    return nil
  }

  private var listPane: some View {
    VStack(spacing: 0) {
      HStack {
        Text("占用排行（共 \(viewModel.currentChildren.count) 项）")
          .font(.system(size: 11.5, weight: .semibold))
          .foregroundColor(.white.opacity(0.88))
        Spacer()
        if let cur = viewModel.currentNode {
          Text("合计 \(SystemMetricsPolicy.formatBytes(cur.sizeBytes))")
            .font(.system(size: 11).monospacedDigit())
            .foregroundColor(.white.opacity(0.55))
        }
      }
      .padding(.horizontal, 14)
      .padding(.vertical, 9)

      Divider()
        .background(Color.white.opacity(0.08))

      ScrollView {
        LazyVStack(spacing: 3) {
          let total = Double(max(1, viewModel.currentNode?.sizeBytes ?? 1))
          ForEach(viewModel.currentChildren) { child in
            nodeRow(child, parentTotal: total)
          }
        }
        .padding(10)
      }
    }
  }

  private func nodeRow(_ node: DiskNode, parentTotal: Double) -> some View {
    let pct = Double(node.sizeBytes) / parentTotal * 100.0
    let ratio = min(1.0, max(0.02, Double(node.sizeBytes) / parentTotal))
    let colorIdx = viewModel.colorIndex(for: node)
    let dotColor = DiskPalette.color(for: colorIdx)
    let isHovered = viewModel.hoveredNodeID == node.id
    let deletable = !node.isSyntheticGroup &&
      DiskAnalyzerPolicy.canDelete(path: node.path, homeDirectory: FileManager.default.homeDirectoryForCurrentUser.path)

    return ZStack(alignment: .leading) {
      GeometryReader { geo in
        RoundedRectangle(cornerRadius: 7)
          .fill(dotColor.opacity(isHovered ? 0.24 : 0.10))
          .frame(width: max(20, geo.size.width * ratio))
      }

      HStack(spacing: 8) {
        Circle()
          .fill(dotColor)
          .frame(width: 8, height: 8)

        Image(systemName: node.isSyntheticGroup ? "square.stack.3d.down.right" : (node.isDirectory ? "folder.fill" : "doc.fill"))
          .font(.system(size: 12.5))
          .foregroundColor(node.isDirectory ? dotColor : .white.opacity(0.65))
          .frame(width: 16)

        VStack(alignment: .leading, spacing: 1) {
          Text(node.name)
            .font(.system(size: 12, weight: isHovered ? .semibold : .regular))
            .foregroundColor(.white.opacity(0.94))
            .lineLimit(1)
            .truncationMode(.middle)
          if node.isDirectory && !node.isSyntheticGroup {
            Text("\(node.fileCount) 个文件")
              .font(.system(size: 9.5))
              .foregroundColor(.white.opacity(0.45))
          }
        }

        Spacer(minLength: 6)

        if isHovered && !node.isSyntheticGroup {
          HStack(spacing: 5) {
            Button(action: {
              NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: node.path)])
            }) {
              Image(systemName: "folder")
                .font(.system(size: 11))
                .foregroundColor(.white.opacity(0.85))
                .frame(width: 24, height: 22)
                .background(RoundedRectangle(cornerRadius: 5).fill(Color.white.opacity(0.12)))
            }
            .buttonStyle(.plain)
            .help("在访达中定位")

            if deletable {
              Button(action: {
                viewModel.moveToTrash(node)
              }) {
                Image(systemName: "trash")
                  .font(.system(size: 11))
                  .foregroundColor(.orange)
                  .frame(width: 24, height: 22)
                  .background(RoundedRectangle(cornerRadius: 5).fill(Color.orange.opacity(0.16)))
              }
              .buttonStyle(.plain)
              .help("移入废纸篓")

              Button(action: {
                viewModel.pendingPermanentDeleteNode = node
              }) {
                Image(systemName: "xmark.bin.fill")
                  .font(.system(size: 11))
                  .foregroundColor(Color(red: 1.0, green: 0.42, blue: 0.40))
                  .frame(width: 24, height: 22)
                  .background(RoundedRectangle(cornerRadius: 5).fill(Color.red.opacity(0.18)))
              }
              .buttonStyle(.plain)
              .help("彻底删除（不可恢复）")
            }
          }
        }

        VStack(alignment: .trailing, spacing: 1) {
          Text(SystemMetricsPolicy.formatBytes(node.sizeBytes))
            .font(.system(size: 11.5, weight: .medium).monospacedDigit())
            .foregroundColor(.white.opacity(0.9))
          Text(DiskAnalyzerPolicy.formatPercent(pct))
            .font(.system(size: 9.5).monospacedDigit())
            .foregroundColor(.white.opacity(0.48))
        }
        .frame(width: 62, alignment: .trailing)
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 6)
    }
    .frame(height: 40)
    .contentShape(Rectangle())
    .onHover { hovering in
      if hovering {
        viewModel.hoveredNodeID = node.id
        viewModel.hoveredSliceID = viewModel.slices.first { $0.depth == 1 && $0.nodeID == node.id }?.id
      } else if viewModel.hoveredNodeID == node.id {
        viewModel.hoveredNodeID = nil
        viewModel.hoveredSliceID = nil
      }
    }
    .onTapGesture {
      if node.isDirectory && !node.isSyntheticGroup {
        viewModel.navigate(to: node)
      }
    }
  }
}

/// 原生 SwiftUI Canvas 双层互动旭日图
private struct SunburstChartView: View {

  let slices: [SunburstSlice]
  let centerTitle: String
  let centerSize: String
  let centerSubtitle: String
  let highlightedSliceID: String?
  let highlightedNodeID: String?
  let onHoverSlice: (SunburstSlice?) -> Void
  let onClickSlice: (SunburstSlice) -> Void
  let onClickCenter: () -> Void

  var body: some View {
    GeometryReader { geo in
      let size = min(geo.size.width, geo.size.height)
      let center = CGPoint(x: size / 2, y: size / 2)
      let centerRadius = size * 0.25
      let ring1Inner = centerRadius + 4
      let ring1Outer = size * 0.39
      let ring2Inner = ring1Outer + 3
      let ring2Outer = size * 0.48

      ZStack {
        Canvas { context, _ in
          for slice in slices {
            let isActive = highlightedSliceID == slice.id ||
              (highlightedSliceID == nil && highlightedNodeID == slice.nodeID)
            let innerR = slice.depth == 1 ? ring1Inner : ring2Inner
            let outerR = (slice.depth == 1 ? ring1Outer : ring2Outer) + (isActive ? 5 : 0)

            let baseColor = DiskPalette.color(for: slice.colorIndex)
            let fillAlpha: Double = slice.depth == 1
              ? (isActive ? 1.0 : 0.85)
              : (isActive ? 0.92 : 0.56)

            var path = Path()
            path.addArc(center: center, radius: outerR, startAngle: .radians(slice.startAngle), endAngle: .radians(slice.endAngle), clockwise: false)
            path.addArc(center: center, radius: innerR, startAngle: .radians(slice.endAngle), endAngle: .radians(slice.startAngle), clockwise: true)
            path.closeSubpath()

            context.fill(path, with: .color(baseColor.opacity(fillAlpha)))
            context.stroke(path, with: .color(Color.black.opacity(0.45)), lineWidth: 1.0)
          }
        }

        // 中心圆洞详情（点击返回上一级）
        Button(action: onClickCenter) {
          VStack(spacing: 4) {
            Text(centerSize)
              .font(.system(size: 18, weight: .bold).monospacedDigit())
              .foregroundColor(.white)
            Text(centerTitle)
              .font(.system(size: 11.5, weight: .medium))
              .foregroundColor(.white.opacity(0.84))
              .lineLimit(2)
              .multilineTextAlignment(.center)
              .padding(.horizontal, 12)
            Text(centerSubtitle)
              .font(.system(size: 10))
              .foregroundColor(.white.opacity(0.48))
          }
          .frame(width: centerRadius * 1.9, height: centerRadius * 1.9)
          .background(Circle().fill(Color.black.opacity(0.32)))
          .contentShape(Circle())
        }
        .buttonStyle(.plain)
      }
      .onContinuousHover { phase in
        switch phase {
        case .active(let location):
          let hit = hitTest(point: location, center: center, r1In: ring1Inner, r1Out: ring1Outer, r2In: ring2Inner, r2Out: ring2Outer)
          onHoverSlice(hit)
        case .ended:
          onHoverSlice(nil)
        }
      }
      .onTapGesture { location in
        if let hit = hitTest(point: location, center: center, r1In: ring1Inner, r1Out: ring1Outer, r2In: ring2Inner, r2Out: ring2Outer) {
          onClickSlice(hit)
        }
      }
    }
  }

  private func hitTest(point: CGPoint, center: CGPoint, r1In: CGFloat, r1Out: CGFloat, r2In: CGFloat, r2Out: CGFloat) -> SunburstSlice? {
    let dx = point.x - center.x
    let dy = point.y - center.y
    let dist = hypot(dx, dy)
    let depth: Int
    if dist >= r1In && dist <= r1Out {
      depth = 1
    } else if dist >= r2In && dist <= r2Out + 5 {
      depth = 2
    } else {
      return nil
    }
    let angle = DiskAnalyzerPolicy.normalizeAngle(atan2(Double(dy), Double(dx)))
    return slices.first { $0.depth == depth && angle >= $0.startAngle && angle <= $0.endAngle }
  }
}

private struct DiskAnalyzerBlurBackground: NSViewRepresentable {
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

/// 独立磁盘分析窗口控制器（按需创建，关闭即取消扫描并彻底释放）
final class DiskAnalyzerWindowController: NSObject, NSWindowDelegate {

  static let shared = DiskAnalyzerWindowController()

  private var window: NSWindow?
  private var viewModel: DiskAnalyzerViewModel?

  private override init() {}

  func show() {
    if let existing = window {
      existing.makeKeyAndOrderFront(nil)
      NSApp.activate(ignoringOtherApps: true)
      return
    }

    let vm = DiskAnalyzerViewModel()
    let hosting = NSHostingController(rootView: DiskAnalyzerWindowView(viewModel: vm))
    let win = NSWindow(contentViewController: hosting)
    win.title = "磁盘分析 — 工具箱"
    win.styleMask = [.titled, .closable, .miniaturizable, .resizable]
    win.setContentSize(NSSize(width: 960, height: 620))
    win.minSize = NSSize(width: 880, height: 560)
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
    autoreleasepool {
      viewModel?.cancelScan()
      viewModel?.rootNode = nil
      viewModel?.currentNode = nil
      viewModel?.slices = []
      window?.contentViewController = nil
      window = nil
      viewModel = nil
    }
  }
}
