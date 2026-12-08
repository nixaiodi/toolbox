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
          HStack(spacing: 5) {
            Text("快捷键功能")
              .font(.system(size: 10, weight: .semibold))
              .foregroundColor(.white)
              .textCase(.uppercase)
            HelpTooltipButton(
              title: "调度中心快捷操作说明",
              tips: [
                "在调度中心悬停缩略图时，可直接用 ⌘Q 退出应用或 ⌘W 关闭该窗口",
                "左键点击缩略图左上角 × 也可快捷关窗（严格防误匹配保护）",
              ]
            )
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

      glassCard {
        VStack(spacing: 0) {
          HStack(spacing: 5) {
            Text("关窗动效（实验）")
              .font(.system(size: 10, weight: .semibold))
              .foregroundColor(.white)
            HelpTooltipButton(
              title: "关窗 Metal 特效说明",
              tips: [
                "在调度中心点击 × 或按 ⌘W / ⌘Q 关窗时按需抓帧播放 Metal 消散动画",
                "无常驻渲染开销，自动遵循系统「减弱动态效果」设置",
              ]
            )
            Spacer()
            Button("预览效果") {
              MCExitEffectCoordinator.shared.previewEffect()
            }
            .buttonStyle(.plain)
            .font(.system(size: 10, weight: .medium))
            .foregroundColor(Color(red: 0.4, green: 0.8, blue: 1))
          }
          .padding(.horizontal, 16)
          .padding(.top, 12)
          .padding(.bottom, 8)

          HStack {
            Text("关窗/退出特效")
              .font(.system(size: 13))
              .foregroundColor(.white)
            Spacer()
            GlassToggle(isOn: $settingsService.enableMCCloseEffect)
          }
          .padding(.horizontal, 16)
          .padding(.vertical, 10)

          if settingsService.enableMCCloseEffect {
            Divider()
              .background(Color.white.opacity(0.08))
              .padding(.horizontal, 16)

            HStack {
              Text("特效样式")
                .font(.system(size: 12))
                .foregroundColor(.white.opacity(0.85))
              Spacer()
              Picker("", selection: $settingsService.mcCloseEffectID) {
                Text("随机轮播").tag(MCExitEffectPolicy.randomEffectID)
                ForEach(MCExitEffectLibrary.builtInCatalog, id: \.id) { item in
                  Text(item.zhName).tag(item.id)
                }
              }
              .labelsHidden()
              .pickerStyle(.menu)
              .frame(maxWidth: 130)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)

            Divider()
              .background(Color.white.opacity(0.08))
              .padding(.horizontal, 16)

            HStack(spacing: 6) {
              Text("动效速度")
                .font(.system(size: 12))
                .foregroundColor(.white.opacity(0.85))
              Spacer()
              ForEach(MCExitEffectPolicy.speedPresets, id: \.value) { preset in
                let selected = abs(settingsService.mcCloseEffectSpeed - preset.value) < 0.05
                Button(preset.label) {
                  settingsService.mcCloseEffectSpeed = preset.value
                }
                .buttonStyle(.plain)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundColor(selected ? .white : .white.opacity(0.55))
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(
                  RoundedRectangle(cornerRadius: 6)
                    .fill(selected ? Color.white.opacity(0.18) : Color.white.opacity(0.06))
                )
              }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
          }
        }
      }
    }
    .onAppear {
      MCExitEffectCoordinator.shared.prepareIfNeeded()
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
