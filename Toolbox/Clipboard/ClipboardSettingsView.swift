// Copyright 2026 Toolbox. All rights reserved.
//
// ClipboardSettingsView.swift
// 工具箱面板「剪切板」设置 tab（F1）
//
// 内容：功能开关 / 呼出快捷键录制 / 定时清理档位 / 条数上限 / 立即清空。
// 录制器使用本地事件监视器，仅录制期间存在（空闲零开销）。

import SwiftUI
import AppKit
import Carbon.HIToolbox

/// 剪切板设置视图
struct ClipboardSettingsView: View {

  @ObservedObject var settingsService: SettingsService
  @State private var isRecording = false
  @State private var recordHint: String?
  @State private var clearFeedback = false
  @State private var keyMonitor: Any?

  // 存储迁移状态
  @State private var isMigrating = false
  @State private var migrationMessage: String?
  @State private var migrationFailed = false

  var body: some View {
    ScrollView(showsIndicators: false) {
      VStack(spacing: 12) {
        enableCard
        hotkeyCard
        cleanupCard
        storageCard
        energyNote
      }
    }
    .onDisappear { stopRecording() }
  }

  // MARK: - 功能开关卡片

  private var enableCard: some View {
    glassCard("剪切板") {
      settingRow(
        icon: "doc.on.doc.fill",
        label: "启用剪切板历史",
        subtitle: "自动记录复制的文本、图片与链接"
      ) {
        GlassToggle(isOn: $settingsService.enableClipboardHistory)
      }
    }
  }

  // MARK: - 快捷键卡片

  private var hotkeyCard: some View {
    glassCard("呼出快捷键") {
      HStack {
        HStack(spacing: 10) {
          rowIcon("keyboard")
          VStack(alignment: .leading, spacing: 2) {
            Text(isRecording ? "请按下新的组合键…" : currentHotkeyText)
              .font(.system(size: 13))
              .foregroundColor(.white)
            Text(subtitleText)
              .font(.system(size: 10))
              .foregroundColor(recordHintColor)
          }
        }
        Spacer()
        Button(action: toggleRecording) {
          Text(isRecording ? "取消" : "修改")
            .font(.system(size: 11, weight: .medium))
            .foregroundColor(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(
              Capsule().fill(
                isRecording ? Color.red.opacity(0.55) : Color.white.opacity(0.12)
              )
            )
        }
        .buttonStyle(.plain)
      }
      .padding(.horizontal, 16)
      .padding(.vertical, 12)
    }
  }

  private var currentHotkeyText: String {
    ClipboardHotkeyManager.describe(
      keyCode: settingsService.clipboardHotkeyCode,
      modifiers: settingsService.clipboardHotkeyModifiers
    )
  }

  private var subtitleText: String {
    if let hint = recordHint { return hint }
    return isRecording ? "Esc 取消；需包含 ⌘/⌥/⌃" : "呼出剪切板面板"
  }

  private var recordHintColor: Color {
    recordHint != nil ? Color.orange.opacity(0.9) : .white.opacity(0.6)
  }

  // MARK: - 清理卡片

  private var cleanupCard: some View {
    glassCard("历史管理") {
      VStack(spacing: 0) {
        pickerRow(
          icon: "clock.arrow.circlepath",
          label: "定时清理",
          selection: $settingsService.clipboardRetentionDays
        ) {
          Text("不清理").tag(0)
          Text("保留 1 天").tag(1)
          Text("保留 7 天").tag(7)
          Text("保留 30 天").tag(30)
        }

        Divider().background(Color.white.opacity(0.07))

        pickerRow(
          icon: "list.bullet",
          label: "条数上限",
          selection: $settingsService.clipboardMaxItems
        ) {
          Text("100 条").tag(100)
          Text("200 条").tag(200)
          Text("500 条").tag(500)
        }

        Divider().background(Color.white.opacity(0.07))

        HStack {
          HStack(spacing: 10) {
            rowIcon("trash")
            VStack(alignment: .leading, spacing: 2) {
              Text(clearFeedback ? "已清空全部历史" : "立即清空")
                .font(.system(size: 13))
                .foregroundColor(clearFeedback ? Color.orange.opacity(0.95) : .white)
              Text("删除全部历史记录与图片")
                .font(.system(size: 10))
                .foregroundColor(.white.opacity(0.6))
            }
          }
          Spacer()
          Button(action: clearAll) {
            Text("清空")
              .font(.system(size: 11, weight: .medium))
              .foregroundColor(Color.red.opacity(0.95))
              .padding(.horizontal, 14)
              .padding(.vertical, 5)
              .background(Capsule().fill(Color.white.opacity(0.1)))
          }
          .buttonStyle(.plain)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
      }
    }
  }

  // MARK: - 存储位置卡片

  private var storageCard: some View {
    glassCard("存储位置") {
      VStack(spacing: 0) {
        HStack(alignment: .top, spacing: 10) {
          rowIcon("folder")
          VStack(alignment: .leading, spacing: 3) {
            Text(currentDisplayPath)
              .font(.system(size: 9.5, design: .monospaced))
              .foregroundColor(.white.opacity(0.75))
              .lineLimit(2)
              .truncationMode(.middle)
              .help(currentDisplayPath)
            Text(storageStatusText)
              .font(.system(size: 9))
              .foregroundColor(storageStatusColor)
          }
          Spacer()
          VStack(spacing: 4) {
            Button(action: chooseStorageDirectory) {
              Text(isMigrating ? "迁移中…" : "选择…")
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Capsule().fill(Color.white.opacity(0.12)))
            }
            .buttonStyle(.plain)
            .disabled(isMigrating)

            if isCustomPathActive {
              Button(action: resetStorageToDefault) {
                Text("恢复默认")
                  .font(.system(size: 10))
                  .foregroundColor(.white.opacity(0.7))
                  .padding(.horizontal, 10)
                  .padding(.vertical, 3)
                  .background(Capsule().fill(Color.white.opacity(0.06)))
              }
              .buttonStyle(.plain)
              .disabled(isMigrating)
            }
          }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)

        if let message = migrationMessage {
          Divider().background(Color.white.opacity(0.07))
          Text(message)
            .font(.system(size: 9.5))
            .foregroundColor(migrationFailed ? Color.red.opacity(0.9) : Color(red: 0.5, green: 0.85, blue: 0.55).opacity(0.9))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
        }
      }
    }
  }

  private var currentDisplayPath: String {
    ToolboxStorage.root.path
  }

  private var isCustomPathActive: Bool {
    !settingsService.toolboxStorageRoot.isEmpty
  }

  private var storageStatusText: String {
    if let message = migrationMessage, migrationFailed { return message }
    if ToolboxStorage.rootLooksCloudSynced {
      return "数据目录疑似云同步路径（剪贴板可能含密码，上云有泄露风险）"
    }
    return isCustomPathActive ? "自定义数据目录" : "默认数据目录（剪贴板与截图数据存放于此）"
  }

  private var storageStatusColor: Color {
    // 保留 migrationMessage != nil 判定：语义与上方 storageStatusText 一致
    // （只有"有迁移消息且失败"才标红），去掉未使用的绑定即可。
    if migrationMessage != nil, migrationFailed { return Color.red.opacity(0.9) }
    if ToolboxStorage.rootLooksCloudSynced { return Color.orange.opacity(0.95) }
    return .white.opacity(0.5)
  }

  private func chooseStorageDirectory() {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.canCreateDirectories = true
    panel.allowsMultipleSelection = false
    panel.prompt = "选择"
    panel.message = "选择工具箱数据目录：剪切板历史、图片与截图文件将统一存放于此（自动迁移现有数据）"
    panel.directoryURL = URL(fileURLWithPath: currentDisplayPath)
    panel.begin { response in
      guard response == .OK, let url = panel.url else { return }
      // A-5：全量记录含密码，云同步目录会把库同步上云；选中后二次确认
      if ToolboxStorage.looksLikeCloudSynced(url) {
        let alert = NSAlert()
        alert.messageText = "该目录疑似位于云同步盘"
        alert.informativeText = "剪贴板历史会全量记录复制内容（含密码）。若此目录会同步到 iCloud/Dropbox/OneDrive 等，敏感数据可能上云。仍要使用该目录吗？"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "换一个目录")
        alert.addButton(withTitle: "仍要使用")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
          chooseStorageDirectory()
        } else {
          runMigration(to: url)
        }
        return
      }
      runMigration(to: url)
    }
  }

  private func resetStorageToDefault() {
    runMigration(to: ToolboxStorage.defaultRoot)
  }

  private func runMigration(to url: URL) {
    guard !isMigrating else { return }
    isMigrating = true
    migrationMessage = nil
    migrationFailed = false

    ClipboardCoordinator.shared?.changeStorageDirectory(to: url) { error in
      isMigrating = false
      if let error {
        migrationFailed = true
        migrationMessage = "迁移失败：\(error)"
      } else {
        migrationMessage = "已迁移至新位置，剪切板与截图数据完好"
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
          if migrationMessage == "已迁移至新位置，剪切板与截图数据完好" {
            migrationMessage = nil
          }
        }
      }
    }
  }

  // MARK: - 能耗说明

  private var energyNote: some View {
    HStack(spacing: 8) {
      Image(systemName: "leaf.fill")
        .font(.system(size: 11))
        .foregroundColor(Color(red: 0.5, green: 0.85, blue: 0.55).opacity(0.8))
      Text("事件驱动节能设计：闲置自动降频、合盖即停表、关闭功能零开销")
        .font(.system(size: 10))
        .foregroundColor(.white.opacity(0.45))
      Spacer()
    }
    .padding(.horizontal, 4)
  }

  // MARK: - Actions

  private func toggleRecording() {
    if isRecording {
      stopRecording()
    } else {
      startRecording()
    }
  }

  private func startRecording() {
    isRecording = true
    recordHint = nil
    keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
      guard isRecording else { return event }

      // Esc 取消录制
      if event.keyCode == 53 {
        stopRecording()
        return nil
      }

      let modifiers = ClipboardHotkeyManager.carbonModifiers(from: event.modifierFlags)
      let hasRequiredModifier = modifiers & (Int(controlKey) | Int(optionKey) | Int(cmdKey)) != 0
      guard hasRequiredModifier else {
        recordHint = "组合键需包含 ⌘ / ⌥ / ⌃ 至少一个修饰键"
        return nil
      }

      settingsService.clipboardHotkeyCode = Int(event.keyCode)
      settingsService.clipboardHotkeyModifiers = modifiers
      stopRecording()
      return nil
    }
  }

  private func stopRecording() {
    isRecording = false
    recordHint = nil
    if let monitor = keyMonitor {
      NSEvent.removeMonitor(monitor)
      keyMonitor = nil
    }
  }

  private func clearAll() {
    clearFeedback = true
    ClipboardCoordinator.shared?.clearAllHistory()
    DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
      clearFeedback = false
    }
  }

  // MARK: - 样式组件（对齐现有 glassCard / settingRow 风格）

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

  private func pickerRow<Selection: Hashable, Content: View>(
    icon: String,
    label: String,
    selection: Binding<Selection>,
    @ViewBuilder content: () -> Content
  ) -> some View {
    HStack {
      HStack(spacing: 10) {
        rowIcon(icon)
        Text(label)
          .font(.system(size: 13))
          .foregroundColor(.white)
      }
      Spacer()
      Picker("", selection: selection) {
        content()
      }
      .pickerStyle(.menu)
      .frame(width: 110)
      .colorMultiply(.white)
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 10)
  }
}
