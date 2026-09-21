// Copyright 2026 Toolbox. All rights reserved.
//
// FeatureToggleView.swift
// 工具箱 功能开关子视图

import SwiftUI

/// 功能开关子视图
struct FeatureToggleView: View {

  @ObservedObject var settingsService: SettingsService

  var body: some View {
    VStack(spacing: 12) {
      glassCard {
        VStack(spacing: 0) {
          HStack {
            Text("快捷键功能")
              .font(.system(size: 10, weight: .semibold))
              .foregroundColor(.white)
              .textCase(.uppercase)
            Spacer()
          }
          .padding(.horizontal, 16)
          .padding(.top, 12)
          .padding(.bottom, 8)

          settingRow(
            shortcut: "⌘Q",
            label: "退出应用",
            isOn: $settingsService.enableCmdQ
          )

          Divider()
            .background(Color.white.opacity(0.08))
            .padding(.horizontal, 16)

          settingRow(
            shortcut: "⌘W",
            label: "关闭窗口",
            isOn: $settingsService.enableCmdW
          )
        }
      }
    }
  }

  // MARK: - Glass Card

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

  // MARK: - Setting Row

  private func settingRow(shortcut: String, label: String, isOn: Binding<Bool>) -> some View {
    HStack {
      HStack(spacing: 8) {
        Text(shortcut)
          .font(.system(size: 10, weight: .medium, design: .monospaced))
          .foregroundColor(.white)
          .padding(.horizontal, 7)
          .padding(.vertical, 3)
          .background(
            RoundedRectangle(cornerRadius: 4)
              .fill(Color.white.opacity(0.15))
          )
        Text(label)
          .font(.system(size: 13))
          .foregroundColor(.white)
      }

      Spacer()

      GlassToggle(isOn: isOn)
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 12)
  }
}
