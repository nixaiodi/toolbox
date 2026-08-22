// Copyright 2026 Toolbox. All rights reserved.
//
// CleaningModeView.swift
// 工具箱 清理模式设置页（F2）
//
// 开关开启即立即锁定键盘（运行时状态，不持久化）；
// 解锁唯一途径为长按 ⌘L 三秒；菜单栏右键可鼠标强制解锁。

import SwiftUI

/// 清理模式标签页
struct CleaningModeView: View {

  @ObservedObject var settingsService: SettingsService

  var body: some View {
    VStack(spacing: 12) {
      statusCard
      guideCard
      warningCard
    }
  }

  // MARK: - 状态卡片

  private var statusCard: some View {
    glassCard {
      HStack(spacing: 12) {
        Text("🧹")
          .font(.system(size: 26))

        VStack(alignment: .leading, spacing: 3) {
          Text("锁定键盘")
            .font(.system(size: 13, weight: .semibold))
            .foregroundColor(.white)
          Text(settingsService.isCleaningModeActive ? "键盘已锁定 · 长按 ⌘L 三秒解锁" : "未锁定")
            .font(.system(size: 11))
            .foregroundColor(
              settingsService.isCleaningModeActive
                ? Color(red: 0.188, green: 0.82, blue: 0.345)
                : Color.white.opacity(0.45)
            )
        }

        Spacer()

        GlassToggle(isOn: $settingsService.isCleaningModeActive)
      }
      .padding(.horizontal, 16)
      .padding(.vertical, 14)
    }
  }

  // MARK: - 说明卡片

  private var guideCard: some View {
    glassCard {
      VStack(alignment: .leading, spacing: 9) {
        sectionLabel("使用说明")

        guideRow(icon: "1", text: "开启后全键盘输入将被拦截，可放心擦拭屏幕与键盘")
        guideRow(icon: "2", text: "同时按住 ⌘ 和 L 持续 3 秒即可解锁（屏幕有进度环提示）")
        guideRow(icon: "3", text: "长按期间按到其他键会作废进度，须重按 ⌘L 重新计时")
        guideRow(icon: "4", text: "鼠标与触控板不受影响；右键菜单栏图标也可强制解锁")
      }
      .padding(.horizontal, 16)
      .padding(.vertical, 13)
    }
  }

  // MARK: - 安全提示卡片

  private var warningCard: some View {
    glassCard {
      HStack(alignment: .top, spacing: 10) {
        Text("⚠️")
          .font(.system(size: 13))

        Text("若光标位于密码框等安全输入区域，系统会屏蔽拦截，此时无法锁定也无法解锁。请先点击其他窗口再开启。")
          .font(.system(size: 11))
          .foregroundColor(Color(red: 1.0, green: 0.78, blue: 0.36))
          .fixedSize(horizontal: false, vertical: true)

        Spacer(minLength: 0)
      }
      .padding(.horizontal, 16)
      .padding(.vertical, 12)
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
