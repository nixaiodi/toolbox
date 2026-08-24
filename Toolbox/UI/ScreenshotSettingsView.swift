// Copyright 2026 Toolbox. All rights reserved.
//
// ScreenshotSettingsView.swift
// 工具箱面板「截图」设置 tab（F3，原独立应用「轻截图」并入）
//
// 内容：功能开关 / 快捷截图入口 / 生效热键表 / 设置窗与数据目录入口。
// 样式与其他四个 tab 统一：黑色半透明磨砂卡片（glassCard）+ 白色胶囊按钮，
// 禁用强调色（2026-08-24 李工反馈蓝色系与整体视觉不统一）。
// 热键自定义与历史保留条数在完整设置窗（SettingsController）中——复用原界面零重写。

import SwiftUI

struct ScreenshotSettingsView: View {

  @ObservedObject var settingsService: SettingsService

  /// 生效热键表（进入本页时读取一次；改键走完整设置窗，返回后重新进入即刷新）
  @State private var combos: [HotkeyAction: HotkeyCombo] = [:]

  var body: some View {
    ScrollView(showsIndicators: false) {
      VStack(spacing: 12) {
        enableCard
        if settingsService.enableScreenshot {
          captureCard
          hotkeyCard
          entryCard
        }
      }
    }
    .onAppear { refresh() }
    .onReceive(settingsService.$enableScreenshot) { _ in refresh() }
  }

  // MARK: - 功能开关卡片

  private var enableCard: some View {
    glassCard("截图") {
      settingRow(
        icon: "camera.viewfinder",
        label: "启用截图",
        subtitle: "区域 / 全屏 / 上次区域 / 贴图"
      ) {
        GlassToggle(isOn: $settingsService.enableScreenshot)
      }
    }
  }

  // MARK: - 快捷入口卡片

  private var captureCard: some View {
    glassCard("快捷截图") {
      HStack(spacing: 8) {
        actionButton("区域", systemImage: "crop") { ScreenshotModule.active?.captureRegion() }
        actionButton("全屏", systemImage: "display") { ScreenshotModule.active?.captureFullScreen() }
        actionButton("上次区域", systemImage: "arrow.counterclockwise") { ScreenshotModule.active?.captureLastRegion() }
      }
      .padding(.horizontal, 16)
      .padding(.top, 4)
      .padding(.bottom, 12)
    }
  }

  // MARK: - 生效热键卡片

  private var hotkeyCard: some View {
    glassCard("快捷键") {
      VStack(spacing: 0) {
        ForEach(HotkeyAction.allCases, id: \.self) { action in
          HStack {
            Text(action.displayName)
              .font(.system(size: 12))
              .foregroundColor(.white.opacity(0.85))
            Spacer()
            Text(hotkeyText(for: action))
              .font(.system(size: 11, weight: .medium, design: .monospaced))
              .foregroundColor(.white.opacity(0.65))
          }
          .padding(.horizontal, 16)
          .padding(.vertical, 6)

          if action != HotkeyAction.allCases.last {
            Divider().background(Color.white.opacity(0.07))
          }
        }
      }
      .padding(.bottom, 4)
    }
  }

  // MARK: - 入口卡片

  private var entryCard: some View {
    glassCard("更多") {
      HStack(spacing: 8) {
        entryButton("热键与历史设置…") { ScreenshotModule.active?.showSettings() }
        entryButton("打开截图文件夹") { ScreenshotModule.active?.openSaveFolder() }
      }
      .padding(.horizontal, 16)
      .padding(.top, 4)
      .padding(.bottom, 12)

      if hasFallbackHotkeys {
        Text("部分默认快捷键被占用已自动回退，以「热键与历史设置」中为准")
          .font(.system(size: 9.5))
          .foregroundColor(.orange.opacity(0.85))
          .padding(.horizontal, 16)
          .padding(.bottom, 10)
      }
    }
  }

  // MARK: - Helpers

  private func refresh() {
    guard settingsService.enableScreenshot else { return }
    combos = ScreenshotModule.active?.effectiveCombos ?? [:]
  }

  private var hasFallbackHotkeys: Bool {
    ScreenshotModule.active?.fallbackHotkeys.contains(where: \.usedFallback) == true
  }

  private func hotkeyText(for action: HotkeyAction) -> String {
    guard let c = combos[action] else { return "未注册" }
    return "\(c.displayString)\(action.displayLetter)"
  }

  /// 快捷截图按钮：触发前先收起面板，避免暗幕覆盖层与弹层抢层级
  private func actionButton(_ title: String, systemImage: String, action: @escaping () -> Void) -> some View {
    Button(action: {
      NSApp.sendAction(#selector(NSPopover.performClose(_:)), to: nil, from: nil)
      action()
    }) {
      VStack(spacing: 4) {
        Image(systemName: systemImage)
          .font(.system(size: 14))
        Text(title)
          .font(.system(size: 11, weight: .medium))
      }
      .foregroundColor(.white)
      .frame(maxWidth: .infinity)
      .padding(.vertical, 9)
      .background(
        RoundedRectangle(cornerRadius: 9)
          .fill(Color.white.opacity(0.08))
          .overlay(
            RoundedRectangle(cornerRadius: 9)
              .stroke(Color.white.opacity(0.1), lineWidth: 0.5)
          )
      )
    }
    .buttonStyle(.plain)
  }

  private func entryButton(_ title: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Text(title)
        .font(.system(size: 11, weight: .medium))
        .foregroundColor(.white)
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(Capsule().fill(Color.white.opacity(0.12)))
    }
    .buttonStyle(.plain)
  }

  // MARK: - 卡片容器（与 ClipboardSettingsView 同款样式语言）

  private func glassCard<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
    VStack(spacing: 0) {
      HStack {
        Text(title)
          .font(.system(size: 10, weight: .semibold))
          .foregroundColor(.white)
          .textCase(.uppercase)
        Spacer()
      }
      .padding(.horizontal, 16)
      .padding(.top, 12)
      .padding(.bottom, 6)

      content()
    }
    .background(
      RoundedRectangle(cornerRadius: 14)
        .fill(Color.black.opacity(0.4))
        .overlay(
          RoundedRectangle(cornerRadius: 14)
            .stroke(Color.white.opacity(0.1), lineWidth: 0.5)
        )
    )
  }

  private func rowIcon(_ name: String) -> some View {
    Image(systemName: name)
      .font(.system(size: 13))
      .foregroundColor(.white.opacity(0.5))
      .frame(width: 28, height: 28)
      .background(RoundedRectangle(cornerRadius: 7).fill(Color.white.opacity(0.08)))
  }

  private func settingRow<Trailing: View>(
    icon: String,
    label: String,
    subtitle: String,
    @ViewBuilder trailing: () -> Trailing
  ) -> some View {
    HStack {
      HStack(spacing: 10) {
        rowIcon(icon)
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
      trailing()
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 12)
  }
}
