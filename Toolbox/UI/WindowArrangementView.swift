// Copyright 2026 Toolbox. All rights reserved.
//
// WindowArrangementView.swift
// 工具箱 窗口排列与吸附设置视图

import SwiftUI

/// 窗口排列与吸附设置视图
struct WindowArrangementView: View {

  @ObservedObject var settingsService: SettingsService

  var body: some View {
    VStack(spacing: 12) {
      glassCard {
        VStack(spacing: 0) {
          HStack {
            Text("窗口排列")
              .font(.system(size: 10, weight: .semibold))
              .foregroundColor(.white)
              .textCase(.uppercase)
            Spacer()
          }
          .padding(.horizontal, 16)
          .padding(.top, 12)
          .padding(.bottom, 8)

          settingRow(
            icon: "rectangle.split.2x1",
            label: "启用窗口排列",
            subtitle: "拖拽窗口到屏幕顶部排列",
            isOn: $settingsService.enableWindowArrangement
          )
        }
      }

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
        }
      }

      glassCard {
        VStack(spacing: 0) {
          HStack {
            Text("系统整合")
              .font(.system(size: 10, weight: .semibold))
              .foregroundColor(.white)
              .textCase(.uppercase)
            Spacer()
          }
          .padding(.horizontal, 16)
          .padding(.top, 12)
          .padding(.bottom, 8)

          settingRow(
            icon: "square.split.2x2",
            label: "接管系统原生分屏",
            subtitle: "关闭 macOS 原生分屏避免冲突；关闭后退出时自动还原",
            isOn: $settingsService.manageNativeTiling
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
}
