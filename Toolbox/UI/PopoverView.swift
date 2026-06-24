// Copyright 2026 Toolbox. All rights reserved.
//
// PopoverView.swift
// 工具箱 下拉面板主视图

import SwiftUI

/// Popover 选中标签
enum PopoverTab: Int, CaseIterable {
  case volumeControl = 0
  case missionControl = 1
  case windowArrangement = 2

  var title: String {
    switch self {
    case .volumeControl: return "音量控制"
    case .missionControl: return "调度中心"
    case .windowArrangement: return "窗口排列"
    }
  }
}

/// 下拉面板主视图
struct PopoverView: View {

  @ObservedObject var accessibilityService: AccessibilityService
  @ObservedObject var settingsService: SettingsService
  @ObservedObject var audioVolumeService: AudioVolumeService

  @State private var selectedTab: PopoverTab = .missionControl

  /// macOS 14.2+ 才支持逐应用音量控制（ProcessTap API）
  private var supportsVolumeControl: Bool {
    ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(majorVersion: 14, minorVersion: 2, patchVersion: 0))
  }

  private var visibleTabs: [PopoverTab] {
    supportsVolumeControl ? PopoverTab.allCases : PopoverTab.allCases.filter { $0 != .volumeControl }
  }

  var body: some View {
    VStack(spacing: 0) {
      headerView

      if accessibilityService.allPermissionsGranted {
        pillTabBar
          .padding(.top, 2)

        contentArea
          .padding(.top, 16)

        footerCard
          .padding(.top, 12)
      } else {
        PermissionGuideView(accessibilityService: accessibilityService)
          .padding(.top, 8)
          .padding(.horizontal, 16)
          .padding(.bottom, 14)
      }
    }
    .frame(width: 340)
    .background(BlurView())
    .clipShape(RoundedRectangle(cornerRadius: 18))
    .overlay(
      RoundedRectangle(cornerRadius: 18)
        .stroke(Color.white.opacity(0.15), lineWidth: 0.5)
    )
    .shadow(color: .black.opacity(0.25), radius: 20, y: 8)
    .preferredColorScheme(.dark)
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
    HStack(spacing: 6) {
      ForEach(visibleTabs, id: \.rawValue) { tab in
        pillTab(tab)
      }
    }
    .padding(.horizontal, 20)
  }

  private func pillTab(_ tab: PopoverTab) -> some View {
    Button(action: {
      withAnimation(.spring(response: 0.35, dampingFraction: 0.7)) {
        selectedTab = tab
      }
    }) {
      Text(tab.title)
        .font(.system(size: 12, weight: .medium))
        .foregroundColor(selectedTab == tab ? .white : .white.opacity(0.4))
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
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
      case .volumeControl:
        VolumeControlView(audioService: audioVolumeService)
      case .missionControl:
        FeatureToggleView(settingsService: settingsService)
      case .windowArrangement:
        WindowArrangementView(settingsService: settingsService)
      }
    }
    .padding(.horizontal, 16)
  }

  // MARK: - Footer Card

  private var footerCard: some View {
    VStack(spacing: 0) {
      HStack(spacing: 20) {
        settingToggle(label: "暂停", isOn: $settingsService.isPaused)
        settingToggle(label: "自启", isOn: $settingsService.autoLaunch)
      }
      .padding(.horizontal, 20)
      .padding(.vertical, 14)

      Divider()
        .background(Color.white.opacity(0.08))

      HStack(spacing: 20) {
        settingToggle(label: "翻转滚轮", isOn: $settingsService.enableScrollWheelFlip)
      }
      .padding(.horizontal, 20)
      .padding(.vertical, 12)

      Divider()
        .background(Color.white.opacity(0.08))

      HStack {
        Button(action: {
          NSApp.activate(ignoringOtherApps: true)
          let version = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.9.3"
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
    HStack(spacing: 8) {
      Text(label)
        .font(.system(size: 12))
        .foregroundColor(.white)
      GlassToggle(isOn: isOn)
    }
  }
}

// MARK: - Glass Toggle

struct GlassToggle: View {
  @Binding var isOn: Bool

  var body: some View {
    Button(action: {
      withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) {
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
          .shadow(color: isOn ? Color(red: 0.188, green: 0.82, blue: 0.345).opacity(0.4) : .clear, radius: 4)
      }
    }
    .buttonStyle(.plain)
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
