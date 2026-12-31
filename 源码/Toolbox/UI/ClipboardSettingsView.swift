// Copyright 2026 Toolbox. All rights reserved.
//
// ClipboardSettingsView.swift
// 工具箱「剪贴板（晾衣绳）」设置页

import AppKit
import Carbon.HIToolbox
import SwiftUI

struct ClipboardSettingsView: View {

  @ObservedObject var settingsService: SettingsService

  @State private var isRecordingHotkey = false
  @State private var recordHint: String?
  @State private var keyMonitor: Any?
  @State private var recordingOwnerID = UUID()
  @State private var confirmingClear = false
  @State private var clearConfirmWork: DispatchWorkItem?

  /// 由后续 ClipboardCoordinator 注入打开目录、清空、与试注册回调
  static var onOpenFolder: (() -> Void)?
  static var onClearHistory: (() -> Void)?
  static var onApplyHotkey: ((HotkeyCombo) -> Bool)?

  private static let capacityChoices = [50, 100, 200]

  var body: some View {
    VStack(spacing: 10) {
      enableCard
      if settingsService.enableClipboard {
        hotkeyCard
        typesAndLimitCard
        actionsCard
      }
    }
    .onDisappear {
      stopRecording()
      resetClearConfirm()
    }
    .onReceive(NotificationCenter.default.publisher(for: HotkeyRecordingHelper.cancelRecordingNotification)) { _ in
      stopRecording()
    }
    .onChange(of: settingsService.enableClipboard) { _, enabled in
      if !enabled {
        stopRecording()
        resetClearConfirm()
      }
    }
  }

  // MARK: - 总开关

  private var enableCard: some View {
    GlassCard {
      HStack(spacing: 10) {
        Image(systemName: "paperclip")
          .font(.system(size: 13))
          .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
          .frame(width: 26, height: 26)
          .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(ToolboxGlassTheme.swiftUIPlainWellFill))

        VStack(alignment: .leading, spacing: 2) {
          HStack(spacing: 5) {
            Text("启用剪贴板")
              .font(.system(size: 13))
              .foregroundColor(ToolboxGlassTheme.swiftUILabelPrimary)
            HelpTooltipButton(
              title: "晾衣绳剪贴板说明",
              tips: [
                "按快捷键在屏幕顶部拉出晾衣绳，默认每次加载最近 50 条，滑至尽头可按 50 条加载更多",
                "触控板双指左右滑或鼠标上下滚轮均可左右翻看历史；单击卡片复制，双击直接粘贴到当前输入框，⌘点击打开链接/文件",
                "拖拽可发送图片/文本；右键可 Pin 钉住、摘下悬浮或删除（⌘Z 可撤销）",
                "自动跳过密码框/密码管理器、通用剪贴板；关闭即零驻留（无辅助功能权限时纯键盘唤醒不可用）",
                "若光标位于浏览器密码框且浏览器处于安全输入锁定态，系统会暂屏蔽全部全局快捷键；切至地址栏或其他应用即可自动恢复，也可右键菜单栏图标「打开剪贴板」",
              ]
            )
          }
          Text(statusSubtitle)
            .font(.system(size: 10))
            .foregroundColor(settingsService.isPaused && settingsService.enableClipboard
              ? ToolboxGlassTheme.swiftUIWarningOrange
              : ToolboxGlassTheme.swiftUILabelSecondary)
        }

        Spacer()

        GlassToggle(isOn: $settingsService.enableClipboard)
          .accessibilityLabel("启用剪贴板")
      }
      .padding(.horizontal, 14)
      .padding(.vertical, 11)
    }
  }

  private var statusSubtitle: String {
    if !settingsService.enableClipboard { return "已关闭（后台零驻留）" }
    if settingsService.isPaused { return "全局已暂停（后台停机）" }
    return "低功耗感知 · 快捷键呼出"
  }

  // MARK: - 快捷键

  private var hotkeyCard: some View {
    GlassCard {
      VStack(spacing: 7) {
        HStack {
          Text("呼出快捷键")
            .font(.system(size: 12))
            .foregroundColor(ToolboxGlassTheme.swiftUILabelPrimary)

          Spacer()

          Button(action: { toggleRecording() }) {
            Text(isRecordingHotkey ? "请按键…" : currentCombo.displayFull)
              .font(.system(size: 12, weight: .semibold))
              .foregroundColor(isRecordingHotkey ? ToolboxGlassTheme.swiftUIDangerRed : ToolboxGlassTheme.swiftUILabelPrimary)
              .padding(.horizontal, 12)
              .padding(.vertical, 5)
              .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                  .fill(isRecordingHotkey ? ToolboxGlassTheme.swiftUIDangerRed.opacity(0.16) : ToolboxGlassTheme.swiftUIPlainWellFill)
                  .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                      .strokeBorder(
                        isRecordingHotkey ? ToolboxGlassTheme.swiftUIDangerRed.opacity(0.38) : ToolboxGlassTheme.swiftUISubtleDivider,
                        lineWidth: 0.6
                      )
                  )
              )
          }
          .buttonStyle(.plain)

          Button {
            stopRecording()
            let defaultCombo = HotkeyCombo(keyCode: 9, modifiers: HotkeyCombo.option)
            if !applyClipboardHotkey(defaultCombo) {
              recordHint = "默认组合 ⌥V 已被其他功能或应用占用"
            }
          } label: {
            Text("默认")
              .font(.system(size: 10, weight: .medium))
              .padding(.horizontal, 8)
              .padding(.vertical, 4)
          }
          .buttonStyle(.toolboxGlass(.clear))
        }

        if isRecordingHotkey || recordHint != nil {
          Text(recordHint ?? "需含 ⌘ / ⌥ / ⌃ 修饰键，或 F1–F12 单键；Esc 取消")
            .font(.system(size: 10))
            .foregroundColor(recordHint != nil ? ToolboxGlassTheme.swiftUIWarningOrange : ToolboxGlassTheme.swiftUILabelSecondary)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
      }
      .padding(.horizontal, 14)
      .padding(.vertical, 10)
    }
  }

  private var currentCombo: HotkeyCombo {
    settingsService.clipboardHotkey
  }

  // MARK: - 收录类型 & 容量

  private var typesAndLimitCard: some View {
    GlassCard {
      VStack(spacing: 9) {
        HStack {
          Text("收录内容")
            .font(.system(size: 11))
            .foregroundColor(ToolboxGlassTheme.swiftUILabelPrimary)
          Spacer()
          HStack(spacing: 5) {
            kindPill("文本", isOn: $settingsService.enableClipboardText)
            kindPill("链接", isOn: $settingsService.enableClipboardLinks)
            kindPill("图片", isOn: $settingsService.enableClipboardImages)
          }
        }

        Divider().background(ToolboxGlassTheme.swiftUISubtleDivider)

        HStack {
          Text("保留上限")
            .font(.system(size: 11))
            .foregroundColor(ToolboxGlassTheme.swiftUILabelPrimary)
          Spacer()
          HStack(spacing: 5) {
            ForEach(Self.capacityChoices, id: \.self) { count in
              let selected = settingsService.clipboardMaxItems == count
              Button("\(count) 条") {
                settingsService.clipboardMaxItems = count
              }
              .buttonStyle(.plain)
              .font(.system(size: 10.5, weight: selected ? .semibold : .regular))
              .foregroundColor(selected ? ToolboxGlassTheme.swiftUIAccentBlueText : ToolboxGlassTheme.swiftUILabelSecondary)
              .padding(.horizontal, 8)
              .padding(.vertical, 4)
              .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                  .fill(selected ? ToolboxGlassTheme.swiftUIAccentBlue.opacity(0.20) : ToolboxGlassTheme.swiftUIPlainWellFill)
                  .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                      .strokeBorder(
                        selected ? ToolboxGlassTheme.swiftUIAccentBlueText.opacity(0.42) : ToolboxGlassTheme.swiftUISubtleDivider,
                        lineWidth: 0.65
                      )
                  )
              )
            }
          }
        }

        Divider().background(ToolboxGlassTheme.swiftUISubtleDivider)

        RetentionPeriodPickerSection(
          subtitle: settingsService.clipboardRetentionDays == .never
            ? "默认不自动清理"
            : "超过 \(settingsService.clipboardRetentionDays.displayName) 自动清理（含 Pin）",
          selection: $settingsService.clipboardRetentionDays
        )
      }
      .padding(.horizontal, 14)
      .padding(.vertical, 10)
    }
  }

  private func kindPill(_ title: String, isOn: Binding<Bool>) -> some View {
    Button(action: { isOn.wrappedValue.toggle() }) {
      Text(title)
        .font(.system(size: 10.5, weight: isOn.wrappedValue ? .semibold : .regular))
        .foregroundColor(isOn.wrappedValue ? ToolboxGlassTheme.swiftUISwitchGreenText : ToolboxGlassTheme.swiftUILabelSecondary)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
          RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(isOn.wrappedValue ? ToolboxGlassTheme.swiftUISwitchGreen.opacity(0.22) : ToolboxGlassTheme.swiftUIPlainWellFill)
            .overlay(
              RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(
                  isOn.wrappedValue ? ToolboxGlassTheme.swiftUISwitchGreenText.opacity(0.45) : ToolboxGlassTheme.swiftUISubtleDivider,
                  lineWidth: 0.65
                )
            )
        )
    }
    .buttonStyle(.plain)
  }

  // MARK: - 数据操作

  private var actionsCard: some View {
    GlassCard {
      HStack {
        Button(action: {
          if let open = Self.onOpenFolder {
            open()
          } else {
            let dir = ToolboxStorage.clipboardDirectory
            ToolboxStorage.ensureProtectedDirectory(dir)
            NSWorkspace.shared.open(dir)
          }
        }) {
          Label("数据目录", systemImage: "folder")
            .font(.system(size: 11, weight: .medium))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
        }
        .buttonStyle(.toolboxGlass(.clear))

        Spacer()

        Button(action: { handleClearButtonTap() }) {
          Label(confirmingClear ? "再次点击确认清空" : "清空记录", systemImage: confirmingClear ? "exclamationmark.triangle" : "trash")
            .font(.system(size: 11, weight: .medium))
            .foregroundColor(settingsService.isPaused ? ToolboxGlassTheme.swiftUILabelMuted : (confirmingClear ? .white : ToolboxGlassTheme.swiftUIDangerRed))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
        }
        .buttonStyle(
          .toolboxGlass(
            confirmingClear ? .tinted(ToolboxGlassTheme.swiftUIDangerRed) : .clear
          )
        )
        .disabled(settingsService.isPaused)
      }
      .padding(.horizontal, 14)
      .padding(.vertical, 9)
    }
  }

  private func handleClearButtonTap() {
    guard !settingsService.isPaused else { return }
    if !confirmingClear {
      confirmingClear = true
      clearConfirmWork?.cancel()
      let work = DispatchWorkItem { [self] in
        confirmingClear = false
      }
      clearConfirmWork = work
      DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: work)
      return
    }
    resetClearConfirm()
    Self.onClearHistory?()
  }

  private func resetClearConfirm() {
    clearConfirmWork?.cancel()
    clearConfirmWork = nil
    confirmingClear = false
  }

  // MARK: - 快捷键录制（仅录制期挂本地监视器，空闲零开销）

  private func toggleRecording() {
    if isRecordingHotkey {
      stopRecording()
    } else {
      startRecording()
    }
  }

  private func applyClipboardHotkey(_ candidate: HotkeyCombo) -> Bool {
    if let action = HotkeyRecordingHelper.conflictsWithScreenshot(candidate) {
      recordHint = "已被「截图 - \(action.displayName)」使用，请换一个"
      return false
    }
    if let reservedMsg = HotkeyRecordingHelper.conflictsWithSystemOrModuleReserved(candidate) {
      recordHint = reservedMsg
      return false
    }
    if let apply = Self.onApplyHotkey {
      if !apply(candidate) {
        recordHint = "该组合已被系统或其他软件占用，请换一个"
        return false
      }
      return true
    }
    settingsService.clipboardHotkey = candidate
    return true
  }

  private func startRecording() {
    stopRecording()
    isRecordingHotkey = true
    HotkeyRecordingHelper.beginRecording(owner: recordingOwnerID)
    recordHint = nil
    keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { event in
      guard isRecordingHotkey else { return event }
      let code = UInt32(event.keyCode)
      if code == UInt32(kVK_Escape) {
        stopRecording()
        return nil
      }
      let mods = HotkeyRecordingHelper.carbonModifiers(from: event.modifierFlags)
      let hasPrimaryModifier = (mods & (HotkeyCombo.command | HotkeyCombo.option | HotkeyCombo.control)) != 0
      let candidate = HotkeyCombo(keyCode: code, modifiers: mods)
      guard hasPrimaryModifier || candidate.isAllowedSingleKey else {
        recordHint = "需含 ⌘ / ⌥ / ⌃ 修饰键，或按 F1–F12 单键"
        return nil
      }
      if applyClipboardHotkey(candidate) {
        stopRecording()
      }
      return nil
    }
  }

  private func stopRecording() {
    isRecordingHotkey = false
    HotkeyRecordingHelper.endRecording(owner: recordingOwnerID)
    recordHint = nil
    if let monitor = keyMonitor {
      NSEvent.removeMonitor(monitor)
      keyMonitor = nil
    }
  }
}
