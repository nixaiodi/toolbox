// Copyright 2026 Toolbox. All rights reserved.
//
// EdgeDockSettingsView.swift
// 工具箱 窗口吸附设置视图

import SwiftUI

/// 窗口吸附设置视图（原「窗口排列」tab；排列功能已由 macOS 系统分屏承接）
struct EdgeDockSettingsView: View {

  @ObservedObject var settingsService: SettingsService

  var body: some View {
    VStack(spacing: 12) {
      glassCard {
        VStack(spacing: 0) {
          HStack {
            Text("窗口吸附")
              .font(.system(size: 10, weight: .semibold))
              .foregroundColor(.white)
              .textCase(.uppercase)
            Spacer()
          }
          .padding(.horizontal, 16)
          .padding(.top, 12)
          .padding(.bottom, 8)

          settingRow(
            icon: "sidebar.left",
            label: "启用窗口吸附",
            subtitle: "拖拽窗口到屏幕边缘吸附",
            isOn: $settingsService.enableEdgeDock
          )

          if settingsService.enableEdgeDock {
            Divider()
              .background(Color.white.opacity(0.08))
              .padding(.horizontal, 16)

            displayModeRow
          }
        }
      }

      guideCard
    }
  }

  private var isOrbMode: Bool {
    EdgeDockDisplayMode.from(settingsService.edgeDockDisplayMode) == .floatingOrb
  }

  private var displayModeRow: some View {
    HStack {
      HStack(spacing: 10) {
        Image(systemName: isOrbMode ? "circle.circle" : "line.3.horizontal")
          .font(.system(size: 13))
          .foregroundColor(.white.opacity(0.5))
          .frame(width: 28, height: 28)
          .background(
            RoundedRectangle(cornerRadius: 7)
              .fill(Color.white.opacity(0.08))
          )
        VStack(alignment: .leading, spacing: 2) {
          Text("收纳外观")
            .font(.system(size: 13))
            .foregroundColor(.white)
          Text(isOrbMode ? "桌面自由悬浮球 + 气泡列表" : "贴边 1pt 彩色细线")
            .font(.system(size: 10))
            .foregroundColor(.white.opacity(0.6))
        }
      }

      Spacer()

      HStack(spacing: 3) {
        modePill(title: "侧边细线", value: EdgeDockDisplayMode.lineStrip.rawValue)
        modePill(title: "悬浮球", value: EdgeDockDisplayMode.floatingOrb.rawValue)
      }
      .padding(3)
      .background(
        RoundedRectangle(cornerRadius: 8)
          .fill(Color.white.opacity(0.08))
      )
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 10)
  }

  private func modePill(title: String, value: String) -> some View {
    let selected = settingsService.edgeDockDisplayMode == value
    return Button(action: {
      settingsService.edgeDockDisplayMode = value
    }) {
      Text(title)
        .font(.system(size: 11, weight: selected ? .semibold : .regular))
        .foregroundColor(selected ? .white : .white.opacity(0.58))
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(
          RoundedRectangle(cornerRadius: 6)
            .fill(selected ? Color.white.opacity(0.18) : Color.clear)
        )
    }
    .buttonStyle(.plain)
  }

  // MARK: - 使用说明

  private var guideCard: some View {
    glassCard {
      VStack(alignment: .leading, spacing: 9) {
        sectionLabel("使用说明")

        if isOrbMode {
          guideRow(icon: "1", text: "拖窗口到屏幕左右边缘吸附，收拢为桌面悬浮球（0 窗自动隐藏）")
          guideRow(icon: "2", text: "悬浮球可拖至任意位置；拖到边缘自动半贴边，鼠标靠近浮出")
          guideRow(icon: "3", text: "点击悬浮球展开窗口气泡（或按住 fn 悬停展开），点气泡项呼出并锁定")
          guideRow(icon: "4", text: "再次点击已呼出项立即吸回；点气泡右侧 × 或拖离边缘彻底解除吸附")
          guideRow(icon: "5", text: "呼出后直接拖离边缘，或在 Dock / 调度中心点击也可呼出")
        } else {
          guideRow(icon: "1", text: "拖窗口到屏幕左右边缘吸附，变为该窗专属彩色线条")
          guideRow(icon: "2", text: "按住 fn 悬停线条即预览；松开 fn 或移开鼠标自动缩回")
          guideRow(icon: "3", text: "单击线条呼出并锁定（线变灰）；再点灰线吸附回去")
          guideRow(icon: "4", text: "双击灰线彻底解除；呼出后拖离边缘也彻底解除")
          guideRow(icon: "5", text: "在 Dock / 调度中心点吸附应用，窗口自动呼出锁定")
        }
      }
      .padding(.horizontal, 16)
      .padding(.vertical, 13)
    }
  }

  // MARK: - Builders

  private func glassCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
    content()
      .background(
        RoundedRectangle(cornerRadius: 14)
          .fill(Color.black.opacity(0.4))
          .overlay(
            RoundedRectangle(cornerRadius: 14)
              .stroke(Color.white.opacity(0.1), lineWidth: 0.5)
          )
      )
  }

  private func settingRow(icon: String, label: String, subtitle: String, isOn: Binding<Bool>) -> some View {
    HStack {
      HStack(spacing: 10) {
        Image(systemName: icon)
          .font(.system(size: 13))
          .foregroundColor(.white.opacity(0.5))
          .frame(width: 28, height: 28)
          .background(
            RoundedRectangle(cornerRadius: 7)
              .fill(Color.white.opacity(0.08))
          )
        VStack(alignment: .leading, spacing: 2) {
          Text(label)
            .font(.system(size: 13))
            .foregroundColor(.white)
          Text(subtitle)
            .font(.system(size: 10))
            .foregroundColor(.white.opacity(0.6))
        }
      }

      Spacer()

      GlassToggle(isOn: isOn)
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 12)
  }

  private func sectionLabel(_ text: String) -> some View {
    Text(text)
      .font(.system(size: 10, weight: .semibold))
      .foregroundColor(.white)
      .textCase(.uppercase)
  }

  private func guideRow(icon: String, text: String) -> some View {
    HStack(alignment: .top, spacing: 8) {
      Text(icon)
        .font(.system(size: 9, weight: .semibold))
        .foregroundColor(.white.opacity(0.7))
        .frame(width: 15, height: 15)
        .background(
          Circle().fill(Color.white.opacity(0.12))
        )
        .padding(.top, 2)

      Text(text)
        .font(.system(size: 11))
        .foregroundColor(.white.opacity(0.78))
        .fixedSize(horizontal: false, vertical: true)

      Spacer(minLength: 0)
    }
  }
}
