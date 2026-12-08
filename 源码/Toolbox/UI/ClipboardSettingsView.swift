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

  /// 由后续 ClipboardCoordinator 注入打开目录与清空回调（未挂载时回退目录直开）
  static var onOpenFolder: (() -> Void)?
  static var onClearHistory: (() -> Void)?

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
    .onDisappear { stopRecording() }
    .onChange(of: settingsService.enableClipboard) { _, enabled in
      if !enabled { stopRecording() }
    }
  }

  // MARK: - 总开关

  private var enableCard: some View {
    glassCard {
      HStack(spacing: 10) {
        Image(systemName: "paperclip")
          .font(.system(size: 13))
          .foregroundColor(.white.opacity(0.6))
          .frame(width: 26, height: 26)
          .background(RoundedRectangle(cornerRadius: 7).fill(Color.white.opacity(0.08)))

        VStack(alignment: .leading, spacing: 2) {
          HStack(spacing: 5) {
            Text("启用剪贴板")
              .font(.system(size: 13))
              .foregroundColor(.white)
            HelpTooltipButton(
              title: "晾衣绳剪贴板说明",
              tips: [
                "按快捷键在屏幕顶部拉出晾衣绳，默认每次加载最近 50 条，滑至尽头可按 50 条加载更多",
                "触控板双指左右滑或鼠标上下滚轮均可左右翻看历史；单击卡片复制并自动收起",
                "拖拽可发送图片/文件；右键可 Pin 钉住到绳结左侧、摘下悬浮或删除（⌘Z 可撤销）",
                "自动跳过密码框、密码管理器隐私数据与跨设备通用剪贴板；关闭即零驻留",
              ]
            )
          }
          Text(settingsService.enableClipboard ? "低功耗感知 · 快捷键呼出" : "已关闭（后台零驻留）")
            .font(.system(size: 10))
            .foregroundColor(.white.opacity(0.55))
        }

        Spacer()

        GlassToggle(isOn: $settingsService.enableClipboard)
      }
      .padding(.horizontal, 14)
      .padding(.vertical, 11)
    }
  }

  // MARK: - 快捷键

  private var hotkeyCard: some View {
    glassCard {
      VStack(spacing: 7) {
        HStack {
          Text("呼出快捷键")
            .font(.system(size: 12))
            .foregroundColor(.white.opacity(0.88))

          Spacer()

          Button(action: { toggleRecording() }) {
            Text(isRecordingHotkey ? "请按键…" : currentCombo.displayFull)
              .font(.system(size: 12, weight: .semibold))
              .foregroundColor(isRecordingHotkey ? Color.red.opacity(0.95) : .white)
              .padding(.horizontal, 12)
              .padding(.vertical, 5)
              .background(
                RoundedRectangle(cornerRadius: 8)
                  .fill(isRecordingHotkey ? Color.red.opacity(0.18) : Color.white.opacity(0.1))
                  .overlay(
                    RoundedRectangle(cornerRadius: 8)
                      .stroke(Color.white.opacity(isRecordingHotkey ? 0.3 : 0.12), lineWidth: 0.5)
                  )
              )
          }
          .buttonStyle(.plain)

          Button("默认") {
            stopRecording()
            settingsService.clipboardHotkeyKeyCode = 9
            settingsService.clipboardHotkeyModifiers = Int(HotkeyCombo.option)
          }
          .buttonStyle(.plain)
          .font(.system(size: 10, weight: .medium))
          .foregroundColor(.white.opacity(0.7))
          .padding(.horizontal, 8)
          .padding(.vertical, 4)
          .background(Capsule().fill(Color.white.opacity(0.08)))
        }

        if isRecordingHotkey || recordHint != nil {
          Text(recordHint ?? "需含 ⌘ / ⌥ / ⌃ 修饰键，或 F1–F12 单键；Esc 取消")
            .font(.system(size: 10))
            .foregroundColor(recordHint != nil ? Color.orange.opacity(0.9) : .white.opacity(0.55))
            .frame(maxWidth: .infinity, alignment: .leading)
        }
      }
      .padding(.horizontal, 14)
      .padding(.vertical, 10)
    }
  }

  private var currentCombo: HotkeyCombo {
    HotkeyCombo(
      keyCode: UInt32(settingsService.clipboardHotkeyKeyCode),
      modifiers: UInt32(settingsService.clipboardHotkeyModifiers)
    )
  }

  // MARK: - 收录类型 & 容量

  private var typesAndLimitCard: some View {
    glassCard {
      VStack(spacing: 9) {
        HStack {
          Text("收录内容")
            .font(.system(size: 11))
            .foregroundColor(.white.opacity(0.8))
          Spacer()
          HStack(spacing: 5) {
            kindPill("文本", isOn: $settingsService.enableClipboardText)
            kindPill("链接", isOn: $settingsService.enableClipboardLinks)
            kindPill("图片", isOn: $settingsService.enableClipboardImages)
          }
        }

        Divider().background(Color.white.opacity(0.08))

        HStack {
          Text("保留上限")
            .font(.system(size: 11))
            .foregroundColor(.white.opacity(0.8))
          Spacer()
          HStack(spacing: 5) {
            ForEach(Self.capacityChoices, id: \.self) { count in
              let selected = settingsService.clipboardMaxItems == count
              Button("\(count) 条") {
                settingsService.clipboardMaxItems = count
              }
              .buttonStyle(.plain)
              .font(.system(size: 10.5, weight: selected ? .semibold : .regular))
              .foregroundColor(selected ? .white : .white.opacity(0.55))
              .padding(.horizontal, 8)
              .padding(.vertical, 4)
              .background(
                RoundedRectangle(cornerRadius: 6)
                  .fill(selected ? Color.white.opacity(0.18) : Color.white.opacity(0.06))
              )
            }
          }
        }
      }
      .padding(.horizontal, 14)
      .padding(.vertical, 10)
    }
  }

  private func kindPill(_ title: String, isOn: Binding<Bool>) -> some View {
    Button(action: { isOn.wrappedValue.toggle() }) {
      Text(title)
        .font(.system(size: 10.5, weight: isOn.wrappedValue ? .semibold : .regular))
        .foregroundColor(isOn.wrappedValue ? .white : .white.opacity(0.45))
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
          RoundedRectangle(cornerRadius: 6)
            .fill(isOn.wrappedValue ? Color(red: 0.188, green: 0.82, blue: 0.345).opacity(0.32) : Color.white.opacity(0.06))
            .overlay(
              RoundedRectangle(cornerRadius: 6)
                .stroke(Color.white.opacity(isOn.wrappedValue ? 0.25 : 0.08), lineWidth: 0.5)
            )
        )
    }
    .buttonStyle(.plain)
  }

  // MARK: - 数据操作

  private var actionsCard: some View {
    glassCard {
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
            .foregroundColor(.white.opacity(0.85))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Capsule().fill(Color.white.opacity(0.1)))
        }
        .buttonStyle(.plain)

        Spacer()

        Button(action: {
          Self.onClearHistory?()
        }) {
          Label("清空记录", systemImage: "trash")
            .font(.system(size: 11, weight: .medium))
            .foregroundColor(Color.red.opacity(0.9))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Capsule().fill(Color.red.opacity(0.14)))
        }
        .buttonStyle(.plain)
      }
      .padding(.horizontal, 14)
      .padding(.vertical, 9)
    }
  }

  // MARK: - 快捷键录制（仅录制期挂本地监视器，空闲零开销）

  private func toggleRecording() {
    if isRecordingHotkey {
      stopRecording()
    } else {
      startRecording()
    }
  }

  private func startRecording() {
    stopRecording()
    isRecordingHotkey = true
    recordHint = nil
    keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { event in
      guard isRecordingHotkey else { return event }
      let code = UInt32(event.keyCode)
      if code == UInt32(kVK_Escape) {
        stopRecording()
        return nil
      }
      let mods = carbonModifiers(from: event.modifierFlags)
      let hasPrimaryModifier = (mods & (HotkeyCombo.command | HotkeyCombo.option | HotkeyCombo.control)) != 0
      let candidate = HotkeyCombo(keyCode: code, modifiers: mods)
      guard hasPrimaryModifier || candidate.isAllowedSingleKey else {
        recordHint = "需含 ⌘ / ⌥ / ⌃ 修饰键，或按 F1–F12 单键"
        return nil
      }
      // 避免与截图已配置的组合撞车
      let screenshotUsed = HotkeyStore.loadAll().values.contains(candidate)
      if screenshotUsed {
        recordHint = "该组合已被截图功能使用，请换一个"
        return nil
      }
      settingsService.clipboardHotkeyKeyCode = Int(candidate.keyCode)
      settingsService.clipboardHotkeyModifiers = Int(candidate.modifiers)
      stopRecording()
      return nil
    }
  }

  private func stopRecording() {
    isRecordingHotkey = false
    recordHint = nil
    if let monitor = keyMonitor {
      NSEvent.removeMonitor(monitor)
      keyMonitor = nil
    }
  }

  private func carbonModifiers(from flags: NSEvent.ModifierFlags) -> UInt32 {
    var m: UInt32 = 0
    if flags.contains(.command) { m |= HotkeyCombo.command }
    if flags.contains(.option) { m |= HotkeyCombo.option }
    if flags.contains(.control) { m |= HotkeyCombo.control }
    if flags.contains(.shift) { m |= HotkeyCombo.shift }
    return m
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
}
