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
      GlassCard {
        VStack(spacing: 0) {
          HStack(spacing: 5) {
            Text("快捷键功能")
              .font(.system(size: 10, weight: .semibold))
              .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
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
            .background(ToolboxGlassTheme.swiftUISubtleDivider)
            .padding(.horizontal, 16)

          settingRow(
            shortcut: "⌘W",
            label: "关闭窗口",
            isOn: $settingsService.enableCmdW
          )
        }
      }

      GlassCard {
        VStack(spacing: 0) {
          HStack(spacing: 5) {
            Text("关窗动效（实验）")
              .font(.system(size: 10, weight: .semibold))
              .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
            HelpTooltipButton(
              title: "关窗 Metal 特效说明",
              tips: [
                "在调度中心点击 × 或按 ⌘W / ⌘Q 关窗时按需抓帧播放 Metal 消散动画",
                "无常驻渲染开销，自动遵循系统「减弱动态效果」设置",
              ]
            )
            Spacer()
            Button {
              MCExitEffectCoordinator.shared.previewEffect()
            } label: {
              Text("预览效果")
                .font(.system(size: 10, weight: .medium))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
            }
            .buttonStyle(.toolboxGlass(.clear))
          }
          .padding(.horizontal, 16)
          .padding(.top, 12)
          .padding(.bottom, 8)

          HStack {
            Text("关窗/退出特效")
              .font(.system(size: 13))
              .foregroundColor(ToolboxGlassTheme.swiftUILabelPrimary)
            Spacer()
            GlassToggle(isOn: $settingsService.enableMCCloseEffect)
          }
          .padding(.horizontal, 16)
          .padding(.vertical, 10)

          if settingsService.enableMCCloseEffect {
            Divider()
              .background(ToolboxGlassTheme.swiftUISubtleDivider)
              .padding(.horizontal, 16)

            HStack {
              Text("特效样式")
                .font(.system(size: 12))
                .foregroundColor(ToolboxGlassTheme.swiftUILabelPrimary)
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
              .background(ToolboxGlassTheme.swiftUISubtleDivider)
              .padding(.horizontal, 16)

            HStack(spacing: 6) {
              Text("动效速度")
                .font(.system(size: 12))
                .foregroundColor(ToolboxGlassTheme.swiftUILabelPrimary)
              Spacer()
              ForEach(MCExitEffectPolicy.speedPresets, id: \.value) { preset in
                let selected = abs(settingsService.mcCloseEffectSpeed - preset.value) < 0.05
                Button(preset.label) {
                  settingsService.mcCloseEffectSpeed = preset.value
                }
                .buttonStyle(.plain)
                .font(.system(size: 10.5, weight: selected ? .semibold : .regular))
                .foregroundColor(selected ? ToolboxGlassTheme.swiftUIAccentBlue : ToolboxGlassTheme.swiftUILabelSecondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(
                  RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(selected ? ToolboxGlassTheme.swiftUIAccentBlue.opacity(0.16) : ToolboxGlassTheme.swiftUIPlainWellFill)
                    .overlay(
                      RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(
                          selected ? ToolboxGlassTheme.swiftUIAccentBlue.opacity(0.38) : ToolboxGlassTheme.swiftUISubtleDivider,
                          lineWidth: 0.5
                        )
                    )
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

  // MARK: - Setting Row

  private func settingRow(shortcut: String, label: String, isOn: Binding<Bool>) -> some View {
    HStack {
      HStack(spacing: 8) {
        Text(shortcut)
          .font(.system(size: 10, weight: .medium, design: .monospaced))
          .foregroundColor(ToolboxGlassTheme.swiftUILabelPrimary)
          .padding(.horizontal, 7)
          .padding(.vertical, 3)
          .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
              .fill(ToolboxGlassTheme.swiftUIPlainWellFill)
              .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                  .strokeBorder(ToolboxGlassTheme.swiftUISubtleDivider, lineWidth: 0.5)
              )
          )
        Text(label)
          .font(.system(size: 13))
          .foregroundColor(ToolboxGlassTheme.swiftUILabelPrimary)
      }

      Spacer()

      GlassToggle(isOn: isOn)
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 12)
  }
}
