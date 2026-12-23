// Copyright 2026 Toolbox. All rights reserved.
//
// PopoverView.swift
// 工具箱 下拉面板主视图

import SwiftUI

/// Popover 选中标签（5 页签布局：监控 / 常用 / 剪贴板 / 截图 / 调度中心）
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
    case .screenshot: return "截图"
    case .missionControl: return "调度中心"
    }
  }
}

/// 下拉面板主视图
struct PopoverView: View {

  @ObservedObject var accessibilityService: AccessibilityService
  @ObservedObject var settingsService: SettingsService

  @State private var selectedTab: PopoverTab = .monitor
  @State private var showWelcome = !UserDefaults.standard.bool(forKey: AppSettings.hasSeenWelcome)

  private var visibleTabs: [PopoverTab] {
    PopoverTab.allCases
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
    .onAppear {
      // B-4：面板每次显示时主动检测权限（事件驱动，零常驻）
      accessibilityService.refreshPermissionsNow()
    }
    .onReceive(NotificationCenter.default.publisher(for: PopoverTab.selectTabNotification)) { note in
      if let raw = note.userInfo?["tab"] as? Int, let tab = PopoverTab(rawValue: raw) {
        selectedTab = tab
      }
    }
    .frame(width: 360)
    .background(BlurView())
    .clipShape(RoundedRectangle(cornerRadius: 18))
    .overlay(
      RoundedRectangle(cornerRadius: 18)
        .stroke(Color.white.opacity(0.15), lineWidth: 0.5)
    )
    .preferredColorScheme(.dark)
  }

  // MARK: - Welcome（B-3）

  private var welcomeCard: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Text("快速了解")
          .font(.system(size: 12, weight: .semibold))
          .foregroundColor(.white.opacity(0.9))
        Spacer()
        Button("知道了") {
          UserDefaults.standard.set(true, forKey: AppSettings.hasSeenWelcome)
          withAnimation(.easeOut(duration: 0.15)) { showWelcome = false }
        }
        .buttonStyle(.plain)
        .font(.system(size: 11))
        .foregroundColor(Color(red: 0.4, green: 0.8, blue: 1))
      }
      welcomeRow(icon: "display", title: "外接屏息屏", detail: "一键只熄灭外接显示器，内建屏继续工作")
      welcomeRow(icon: "paperclip", title: "晾衣绳剪贴板", detail: "快捷键在屏幕顶部呼出，支持左右翻页、拖拽与悬浮")
      welcomeRow(icon: "camera.viewfinder", title: "截图与文字识别", detail: "框选标注、原位 OCR 文字划选复制与桌面悬浮贴图")
      welcomeRow(icon: "rectangle.lefthalf.inset.filled", title: "窗口吸附与滚轮", detail: "边缘隐藏窗口；独立反转外接鼠标滚轮并平滑惯性")
      welcomeRow(icon: "macwindow.on.rectangle", title: "调度中心与清理", detail: "悬停缩略图快捷关窗；清理模式锁定键盘防误触")
    }
    .padding(12)
    .background(
      RoundedRectangle(cornerRadius: 12)
        .fill(Color.white.opacity(0.06))
        .overlay(
          RoundedRectangle(cornerRadius: 12)
            .stroke(Color.white.opacity(0.1), lineWidth: 0.5)
        )
    )
  }

  private func welcomeRow(icon: String, title: String, detail: String) -> some View {
    HStack(alignment: .top, spacing: 8) {
      Image(systemName: icon)
        .font(.system(size: 12))
        .foregroundColor(Color(red: 0.4, green: 0.8, blue: 1).opacity(0.9))
        .frame(width: 16)
      VStack(alignment: .leading, spacing: 1) {
        Text(title)
          .font(.system(size: 11, weight: .medium))
          .foregroundColor(.white.opacity(0.88))
        Text(detail)
          .font(.system(size: 10))
          .foregroundColor(.white.opacity(0.5))
          .fixedSize(horizontal: false, vertical: true)
      }
    }
  }

  // MARK: - Header

  private var headerView: some View {
    HStack {
      Text("工具箱")
        .font(.system(size: 17, weight: .semibold))
        .foregroundColor(.white.opacity(0.92))
      Spacer()
    }
    .padding(.horizontal, 20)
    .padding(.top, 20)
    .padding(.bottom, 14)
  }

  // MARK: - Pill Tab Bar

  private var pillTabBar: some View {
    // 五个 tab 后总自然宽度超出面板可用宽度，SwiftUI 会对超宽 HStack 做不均匀压缩，
    // 胶囊被挤成近圆形且各段变形程度不一（2026-08-24 李工反馈「有的圆有的不圆」）。
    // 修复：所有段 frame(maxWidth:.infinity) 强制等宽均分——每段尺寸恒定一致，
    // 与文字长度无关；容器内边距 20→16、段间距 6→5 为最长四字标题留出余量。
    HStack(spacing: 4) {
      ForEach(visibleTabs, id: \.rawValue) { tab in
        pillTab(tab)
      }
    }
    .padding(.horizontal, 14)
  }

  private func pillTab(_ tab: PopoverTab) -> some View {
    Button(action: {
      // F4-1（李工 2026-08-25）：剔除 tab 切换动画——内容即时交换，
      // 消除每次切换的一次 0.18s 插值动画开销；控件自身反馈动画不受影响。
      selectedTab = tab
    }) {
      Text(tab.title)
        .font(.system(size: 12, weight: .medium))
        .lineLimit(1)
        .minimumScaleFactor(0.85)
        .foregroundColor(selectedTab == tab ? .white : .white.opacity(0.4))
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity)
        .background(
          Capsule()
            .fill(selectedTab == tab ? Color.white.opacity(0.15) : Color.white.opacity(0.06))
        )
        .overlay(
          Capsule()
            .stroke(Color.white.opacity(selectedTab == tab ? 0.12 : 0.06), lineWidth: 1)
        )
    }
    .buttonStyle(.plain)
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
    .padding(.horizontal, 16)
  }

  // MARK: - Footer Card

  private var footerCard: some View {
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
            .foregroundColor(.white)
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
        .background(Color.white.opacity(0.08))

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
            .font(.system(size: 11))
            .foregroundColor(.white)
        }
        .buttonStyle(.plain)

        Spacer()

        Button(action: { NSApp.terminate(nil) }) {
          Text("退出")
            .font(.system(size: 11))
            .foregroundColor(.white)
        }
        .buttonStyle(.plain)
      }
      .padding(.horizontal, 20)
      .padding(.vertical, 10)
    }
    .background(
      RoundedRectangle(cornerRadius: 14)
        .fill(Color.black.opacity(0.4))
        .overlay(
          RoundedRectangle(cornerRadius: 14)
            .stroke(Color.white.opacity(0.1), lineWidth: 0.5)
        )
    )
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
        .foregroundColor(.white)
      GlassToggle(isOn: isOn)
        .accessibilityLabel(label)
    }
  }
}

// MARK: - Glass Toggle

struct GlassToggle: View {
  @Binding var isOn: Bool

  var body: some View {
    Button(action: {
      withAnimation(.easeInOut(duration: 0.15)) {
        isOn.toggle()
      }
    }) {
      ZStack(alignment: isOn ? .trailing : .leading) {
        Capsule()
          .fill(isOn ? Color(red: 0.188, green: 0.82, blue: 0.345) : Color.white.opacity(0.1))
          .frame(width: 40, height: 22)

        Circle()
          .fill(isOn ? Color.white : Color.white.opacity(0.3))
          .frame(width: 18, height: 18)
          .padding(.horizontal, 2)
      }
    }
    .buttonStyle(.plain)
    .accessibilityValue(isOn ? "已开启" : "已关闭")
    .accessibilityAddTraits(.isToggle)
  }
}

// MARK: - Blur View (毛玻璃)

struct BlurView: NSViewRepresentable {
  func makeNSView(context: Context) -> NSVisualEffectView {
    let view = NSVisualEffectView()
    view.blendingMode = .behindWindow
    view.material = .hudWindow
    view.state = .active
    view.appearance = NSAppearance(named: .darkAqua)
    return view
  }

  func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

