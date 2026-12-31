// Copyright 2026 Toolbox. All rights reserved.
//
// PopoverView.swift
// 工具箱 下拉面板主视图

import SwiftUI

/// Popover 选中标签（5 页签布局：监控 / 常用 / 剪贴板 / 截·录 / 调度中心，支持拖动自定义顺序）
enum PopoverTab: Int, CaseIterable {
  case monitor = 0
  case common = 1
  case clipboard = 2
  case screenshot = 3
  case missionControl = 4

  static let selectTabNotification = Notification.Name("com.toolbox.popover.selectTab")

  var title: String {
    switch self {
    case .monitor: return "监控"
    case .common: return "常用"
    case .clipboard: return "剪贴板"
    case .screenshot: return "截·录"
    case .missionControl: return "调度中心"
    }
  }

  /// 规范化持久化顺序：去重、忽略非法值、自动补齐缺失项
  static func normalizedOrder(_ raw: [Int]) -> [PopoverTab] {
    var result: [PopoverTab] = []
    var seen = Set<PopoverTab>()
    for value in raw {
      guard let tab = PopoverTab(rawValue: value), !seen.contains(tab) else { continue }
      seen.insert(tab)
      result.append(tab)
    }
    for tab in PopoverTab.allCases where !seen.contains(tab) {
      result.append(tab)
    }
    return result
  }
}

/// 下拉面板主视图
struct PopoverView: View {

  @ObservedObject var accessibilityService: AccessibilityService
  @ObservedObject var settingsService: SettingsService
  let selectedTab: PopoverTab
  var onSelectTab: ((PopoverTab) -> Void)? = nil
  var onLayoutChanged: (() -> Void)? = nil

  @State private var showWelcome = !UserDefaults.standard.bool(forKey: AppSettings.hasSeenWelcome)

  private var visibleTabs: [PopoverTab] {
    PopoverTab.normalizedOrder(settingsService.popoverTabOrder)
  }

  var body: some View {
    VStack(spacing: 0) {
      headerView

      if showWelcome && accessibilityService.allPermissionsGranted {
        welcomeCard
          .padding(.horizontal, 16)
          .padding(.top, 4)
      }

      pillTabBar
        .padding(.top, 2)

      contentArea
        .padding(.top, 16)

      footerCard
        .padding(.top, 12)
    }
    .frame(width: 360, alignment: .top)
    .fixedSize(horizontal: false, vertical: true)
    .onAppear {
      // B-4：面板每次显示时主动检测权限（事件驱动，零常驻）
      accessibilityService.refreshPermissionsNow()
    }
    .onReceive(NotificationCenter.default.publisher(for: PopoverTab.selectTabNotification)) { note in
      if let raw = note.userInfo?["tab"] as? Int, let tab = PopoverTab(rawValue: raw) {
        onSelectTab?(tab)
      }
    }
    .onChange(of: showWelcome) { _, _ in onLayoutChanged?() }
    .onChange(of: settingsService.enableScreenshot) { _, _ in onLayoutChanged?() }
    .onChange(of: settingsService.enableClipboard) { _, _ in onLayoutChanged?() }
    .onChange(of: settingsService.enableEdgeDock) { _, _ in onLayoutChanged?() }
    .onChange(of: settingsService.enableFinderEnhancement) { _, _ in onLayoutChanged?() }
    .onChange(of: settingsService.enableMCCloseEffect) { _, _ in onLayoutChanged?() }
  }

  // MARK: - Welcome（B-3）

  private var welcomeCard: some View {
    ToolboxPlainWell(cornerRadius: 12) {
      VStack(alignment: .leading, spacing: 8) {
        HStack {
          Text("快速了解")
            .font(.system(size: 12, weight: .semibold))
            .foregroundColor(ToolboxGlassTheme.swiftUILabelPrimary)
          Spacer()
          Button("知道了") {
            UserDefaults.standard.set(true, forKey: AppSettings.hasSeenWelcome)
            withAnimation(.easeOut(duration: 0.15)) { showWelcome = false }
          }
          .buttonStyle(.plain)
          .font(.system(size: 11, weight: .medium))
          .foregroundColor(ToolboxGlassTheme.swiftUIAccentBlue)
        }
        welcomeRow(icon: "display", title: "外接屏息屏", detail: "一键只熄灭外接显示器，内建屏继续工作")
        welcomeRow(icon: "paperclip", title: "晾衣绳剪贴板", detail: "快捷键在屏幕顶部呼出，支持左右翻页、拖拽与悬浮")
        welcomeRow(icon: "camera.viewfinder", title: "截图与文字识别", detail: "框选标注、原位 OCR 文字划选复制与桌面悬浮贴图")
        welcomeRow(icon: "rectangle.lefthalf.inset.filled", title: "窗口吸附与滚轮", detail: "边缘隐藏窗口；独立反转外接鼠标滚轮并平滑惯性")
        welcomeRow(icon: "macwindow.on.rectangle", title: "调度中心与清理", detail: "悬停缩略图快捷关窗；清理模式锁定键盘防误触")
      }
      .padding(12)
    }
  }

  private func welcomeRow(icon: String, title: String, detail: String) -> some View {
    HStack(alignment: .top, spacing: 8) {
      Image(systemName: icon)
        .font(.system(size: 12))
        .foregroundColor(ToolboxGlassTheme.swiftUIAccentBlue)
        .frame(width: 16)
      VStack(alignment: .leading, spacing: 1) {
        Text(title)
          .font(.system(size: 11, weight: .medium))
          .foregroundColor(ToolboxGlassTheme.swiftUILabelPrimary)
        Text(detail)
          .font(.system(size: 10))
          .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
  }

  // MARK: - Header

  private var headerView: some View {
    let mode = ToolboxAppearanceMode.from(rawValue: settingsService.uiAppearanceMode)
    return HStack {
      Text("工具箱")
        .font(.system(size: 17, weight: .semibold))
        .foregroundColor(ToolboxGlassTheme.swiftUILabelPrimary)
      Spacer()
      Button {
        settingsService.uiAppearanceMode = mode.next.rawValue
      } label: {
        HStack(spacing: 4) {
          Image(systemName: mode.iconName)
            .font(.system(size: 10.5, weight: .semibold))
          Text(mode.shortTitle)
            .font(.system(size: 10.5, weight: .medium))
        }
        .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
      }
      .buttonStyle(.toolboxGlass(.clear))
      .help("外观：\(mode.title)（点击切换：跟随系统 → 浅色 → 深色）")
    }
    .padding(.horizontal, 20)
    .padding(.top, 18)
    .padding(.bottom, 12)
  }

  // MARK: - Pill Tab Bar（支持按住左右拖动自定义顺序 + 右键恢复默认，零切页动画防闪烁）

  private var pillTabBar: some View {
    ReorderablePopoverTabBar(
      tabs: visibleTabs,
      selection: selectedTab,
      onSelect: { newTab in
        guard newTab != selectedTab else { return }
        onSelectTab?(newTab)
      },
      onReorder: { newOrder in
        let raw = newOrder.map(\.rawValue)
        if settingsService.popoverTabOrder != raw {
          settingsService.popoverTabOrder = raw
        }
      },
      onResetOrder: {
        let defaultOrder = PopoverTab.allCases.map(\.rawValue)
        if settingsService.popoverTabOrder != defaultOrder {
          settingsService.popoverTabOrder = defaultOrder
        }
      }
    )
    .padding(.horizontal, 14)
  }

  // MARK: - Content Area

  private var contentArea: some View {
    Group {
      switch selectedTab {
      case .common:
        CommonFeaturesSettingsView(
          controller: ExternalDisplaySleepController.shared,
          accessibilityService: accessibilityService,
          settingsService: settingsService
        )
      case .clipboard:
        ClipboardSettingsView(settingsService: settingsService)
      case .screenshot:
        ScreenshotSettingsView(settingsService: settingsService)
      case .monitor:
        SystemMonitorTabView(
          metricsService: SystemMetricsService.shared,
          settingsService: settingsService
        )
      case .missionControl:
        if accessibilityService.allPermissionsGranted {
          FeatureToggleView(settingsService: settingsService)
        } else {
          PermissionGuideView(accessibilityService: accessibilityService)
        }
      }
    }
    .transition(.identity)
    .transaction { txn in
      txn.animation = nil
      txn.disablesAnimations = true
    }
    .padding(.horizontal, 16)
  }

  // MARK: - Footer Card

  private var footerCard: some View {
    ToolboxPlainWell(cornerRadius: 14) {
      VStack(spacing: 0) {
        HStack(spacing: 8) {
          settingToggle(label: "暂停", isOn: $settingsService.isPaused)
          Spacer(minLength: 4)
          settingToggle(label: "自启", isOn: $settingsService.autoLaunch)
          Spacer(minLength: 4)
          HStack(spacing: 4) {
            Text("滚轮反转")
              .font(.system(size: 11.5))
              .lineLimit(1)
              .minimumScaleFactor(0.85)
              .foregroundColor(ToolboxGlassTheme.swiftUILabelPrimary)
            HelpTooltipButton(
              title: "滚轮方向反转说明",
              tips: [
                "仅反转外接鼠标滚轮并带平滑惯性，触控板手势原样放行",
                "关闭后立即停止独立滚轮监听线程，恢复系统默认方向",
              ]
            )
            GlassToggle(isOn: $settingsService.enableScrollWheelFlip)
              .accessibilityLabel("滚轮反转")
          }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 14)

        Divider()
          .background(ToolboxGlassTheme.swiftUISubtleDivider)

        HStack {
          Button(action: {
            NSApp.activate(ignoringOtherApps: true)
            let version = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "未知版本"
            NSApp.orderFrontStandardAboutPanel(options: [
              .applicationName: "工具箱",
              .applicationVersion: version,
            ])
          }) {
            Text("关于")
              .font(.system(size: 11, weight: .medium))
              .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
          }
          .buttonStyle(.plain)

          Spacer()

          Button(action: { NSApp.terminate(nil) }) {
            Text("退出")
              .font(.system(size: 11, weight: .medium))
              .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
          }
          .buttonStyle(.plain)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
      }
    }
    .padding(.horizontal, 16)
    .padding(.bottom, 14)
  }

  // MARK: - Helpers

  private func settingToggle(label: String, isOn: Binding<Bool>) -> some View {
    HStack(spacing: 5) {
      Text(label)
        .font(.system(size: 11.5))
        .lineLimit(1)
        .minimumScaleFactor(0.85)
        .foregroundColor(ToolboxGlassTheme.swiftUILabelPrimary)
      GlassToggle(isOn: isOn)
        .accessibilityLabel(label)
    }
  }
}

// MARK: - Reorderable Popover Tab Bar（单击零动画切页 + 按住拖动调序 + 右键恢复默认）

private struct ReorderablePopoverTabBar: View {
  let tabs: [PopoverTab]
  let selection: PopoverTab
  let onSelect: (PopoverTab) -> Void
  let onReorder: ([PopoverTab]) -> Void
  let onResetOrder: () -> Void

  @Environment(\.colorScheme) private var colorScheme
  @State private var draggingTab: PopoverTab?
  @State private var dragStartIndex: Int = 0
  @State private var dragTranslationX: CGFloat = 0
  @State private var didReorderDrag = false

  private let barHeight: CGFloat = 32
  private let innerPadding: CGFloat = 2.5
  private let itemSpacing: CGFloat = 2.0

  var body: some View {
    GeometryReader { geo in
      let count = max(1, tabs.count)
      let contentWidth = max(1, geo.size.width - innerPadding * 2)
      let totalSpacing = itemSpacing * CGFloat(max(0, count - 1))
      let itemWidth = max(1, (contentWidth - totalSpacing) / CGFloat(count))
      let step = itemWidth + itemSpacing

      HStack(spacing: itemSpacing) {
        ForEach(Array(tabs.enumerated()), id: \.element) { idx, tab in
          let isSelected = (tab == selection)
          let isDragging = (draggingTab == tab)
          let dragOffset: CGFloat = {
            guard isDragging, didReorderDrag else { return 0 }
            let raw = CGFloat(dragStartIndex - idx) * step + dragTranslationX
            let minX = -CGFloat(idx) * step
            let maxX = CGFloat(count - 1 - idx) * step
            return min(maxX, max(minX, raw))
          }()

          Text(tab.title)
            .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
            .lineLimit(1)
            .minimumScaleFactor(0.85)
            .foregroundColor(isSelected ? ToolboxGlassTheme.swiftUILabelPrimary : ToolboxGlassTheme.swiftUILabelSecondary)
            .frame(width: itemWidth, height: barHeight - innerPadding * 2)
            .background {
              if isSelected || isDragging {
                Capsule(style: .continuous)
                  .fill(
                    LinearGradient(
                      colors: colorScheme == .dark
                        ? [Color.white.opacity(isDragging ? 0.28 : 0.22), Color.white.opacity(isDragging ? 0.16 : 0.10)]
                        : [Color.white.opacity(isDragging ? 0.96 : 0.88), Color.white.opacity(isDragging ? 0.72 : 0.56)],
                      startPoint: .top,
                      endPoint: .bottom
                    )
                  )
                  .overlay(
                    Capsule(style: .continuous)
                      .strokeBorder(
                        LinearGradient(
                          colors: colorScheme == .dark
                            ? [Color.white.opacity(0.48), Color.white.opacity(0.14)]
                            : [Color.white.opacity(0.95), Color.black.opacity(0.08)],
                          startPoint: .top,
                          endPoint: .bottom
                        ),
                        lineWidth: 0.85
                      )
                  )
                  .shadow(
                    color: Color.black.opacity(colorScheme == .dark ? (isDragging ? 0.42 : 0.30) : (isDragging ? 0.20 : 0.12)),
                    radius: isDragging ? 6 : 4,
                    x: 0,
                    y: isDragging ? 2.5 : 1.5
                  )
              }
            }
            .contentShape(Capsule(style: .continuous))
            .scaleEffect(isDragging && didReorderDrag ? 1.04 : 1.0)
            .offset(x: dragOffset)
            .zIndex(isDragging ? 10 : 0)
            .help("点击切换，按住左右拖动调整顺序，右键恢复默认")
            .contextMenu {
              Button("恢复默认顺序") {
                onResetOrder()
              }
            }
            .gesture(
              DragGesture(minimumDistance: 0, coordinateSpace: .named("popoverTabBar"))
                .onChanged { value in
                  if draggingTab == nil {
                    draggingTab = tab
                    dragStartIndex = idx
                    didReorderDrag = false
                  }
                  guard draggingTab == tab else { return }
                  dragTranslationX = value.translation.width
                  if abs(value.translation.width) >= 6 {
                    didReorderDrag = true
                  }
                  guard didReorderDrag,
                        let currentIdx = tabs.firstIndex(of: tab) else { return }
                  let projectedCenterSlot = Int((CGFloat(dragStartIndex) + dragTranslationX / step).rounded())
                  let targetIdx = max(0, min(tabs.count - 1, projectedCenterSlot))
                  if targetIdx != currentIdx {
                    var next = tabs
                    let moved = next.remove(at: currentIdx)
                    next.insert(moved, at: targetIdx)
                    var txn = Transaction()
                    txn.disablesAnimations = true
                    txn.animation = nil
                    withTransaction(txn) {
                      onReorder(next)
                    }
                  }
                }
                .onEnded { _ in
                  let wasDrag = didReorderDrag
                  var txn = Transaction()
                  txn.disablesAnimations = true
                  txn.animation = nil
                  withTransaction(txn) {
                    draggingTab = nil
                    dragTranslationX = 0
                    didReorderDrag = false
                  }
                  if !wasDrag {
                    onSelect(tab)
                  }
                }
            )
        }
      }
      .padding(innerPadding)
      .frame(width: geo.size.width, height: barHeight)
      .coordinateSpace(name: "popoverTabBar")
    }
    .frame(height: barHeight)
    .background(
      Capsule(style: .continuous)
        .fill(ToolboxGlassTheme.swiftUIPlainWellFill)
        .overlay(
          Capsule(style: .continuous)
            .strokeBorder(ToolboxGlassTheme.swiftUISubtleDivider, lineWidth: 0.75)
        )
    )
    .transaction { txn in
      txn.animation = nil
      txn.disablesAnimations = true
    }
  }
}

// MARK: - Glass Toggle

struct GlassToggle: View {
  @Binding var isOn: Bool

  var body: some View {
    ToolboxGlassToggle(
      isOn: $isOn,
      tint: ToolboxGlassTheme.swiftUISwitchGreen,
      size: .compact
    )
  }
}

// MARK: - Blur View (已上移至 MenuBarController AppKit 根层真玻璃，保留占位类型兼容历史引用)

struct BlurView: NSViewRepresentable {
  func makeNSView(context: Context) -> NSView {
    let view = NSView()
    view.wantsLayer = true
    view.layer?.backgroundColor = NSColor.clear.cgColor
    return view
  }

  func updateNSView(_ nsView: NSView, context: Context) {}
}

