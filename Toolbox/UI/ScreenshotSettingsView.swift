// Copyright 2026 Toolbox. All rights reserved.
//
// ScreenshotSettingsView.swift
// 工具箱 Popover「截图」标签页（F3，原独立应用「轻截图」设置项并入）
//
// 职责：功能开关 + 快捷截图入口 + 生效热键展示 + 完整设置窗/数据目录入口。
// 热键自定义与历史保留条数在完整设置窗（SettingsController）中——复用原界面零重写。

import SwiftUI

struct ScreenshotSettingsView: View {

  @ObservedObject var settingsService: SettingsService

  /// 生效热键表（进入本页时读取一次；改键走完整设置窗，返回后重新进入即刷新）
  @State private var combos: [HotkeyAction: HotkeyCombo] = [:]

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      // 功能开关
      HStack {
        Text("启用截图").font(.system(size: 13)).foregroundColor(.white)
        Spacer()
        GlassToggle(isOn: $settingsService.enableScreenshot)
      }
      .padding(.top, 2)

      if settingsService.enableScreenshot {
        // 快捷入口
        HStack(spacing: 8) {
          actionButton("区域截图") { ScreenshotModule.active?.captureRegion() }
          actionButton("全屏截图") { ScreenshotModule.active?.captureFullScreen() }
          actionButton("上次区域") { ScreenshotModule.active?.captureLastRegion() }
        }

        // 生效热键列表
        VStack(alignment: .leading, spacing: 6) {
          Text("快捷键").font(.system(size: 11, weight: .medium))
            .foregroundColor(.white.opacity(0.5))
          ForEach(HotkeyAction.allCases, id: \.self) { action in
            HStack {
              Text(action.displayName)
                .font(.system(size: 12))
                .foregroundColor(.white.opacity(0.85))
              Spacer()
              Text(hotkeyText(for: action))
                .font(.system(size: 12, design: .monospaced))
                .foregroundColor(.white.opacity(0.65))
            }
          }
          if hasFallback {
            Text("部分快捷键被占用已自动回退，点「更多设置」查看生效组合")
              .font(.system(size: 10))
              .foregroundColor(.orange.opacity(0.85))
          }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.05)))

        // 更多设置 / 数据目录
        HStack(spacing: 14) {
          linkButton("更多设置…") { ScreenshotModule.active?.showSettings() }
          linkButton("打开截图文件夹") { ScreenshotModule.active?.openSaveFolder() }
          Spacer()
        }
      } else {
        Text("截图功能已关闭，菜单栏右键与全局快捷键均不可用")
          .font(.system(size: 11))
          .foregroundColor(.white.opacity(0.45))
      }

      Spacer(minLength: 0)
    }
    .onAppear { refresh() }
    .onReceive(settingsService.$enableScreenshot) { _ in refresh() }
  }

  // MARK: - Helpers

  private func refresh() {
    guard settingsService.enableScreenshot else { return }
    combos = ScreenshotModule.active?.effectiveCombos ?? [:]
  }

  private var hasFallback: Bool {
    ScreenshotModule.active?.fallbackHotkeys.contains(where: \.usedFallback) == true
  }

  private func hotkeyText(for action: HotkeyAction) -> String {
    guard let c = combos[action] else { return "未注册" }
    return "\(c.displayString)\(action.displayLetter)"
  }

  private func actionButton(_ title: String, action: @escaping () -> Void) -> some View {
    Button(action: {
      // 面板是 transient 弹层：触发截图会话前先收起，避免暗幕覆盖层与弹层抢层级
      NSApp.sendAction(#selector(NSPopover.performClose(_:)), to: nil, from: nil)
      action()
    }) {
      Text(title)
        .font(.system(size: 12, weight: .medium))
        .foregroundColor(.white)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 7)
        .background(Capsule().fill(Color.accentColor.opacity(0.28)))
        .overlay(Capsule().stroke(Color.accentColor.opacity(0.5), lineWidth: 1))
    }
    .buttonStyle(.plain)
  }

  private func linkButton(_ title: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Text(title)
        .font(.system(size: 11))
        .foregroundColor(.blue.opacity(0.9))
    }
    .buttonStyle(.plain)
  }
}
