// Copyright 2026 Toolbox. All rights reserved.
//
// SharedUIComponents.swift
// 工具箱 Popover 设置面板共享玻璃卡片与快捷键录制工具

import AppKit
import Carbon.HIToolbox
import SwiftUI

/// 统一的半透明磨砂设置卡片容器
struct GlassCard<Content: View>: View {
  let content: Content

  init(@ViewBuilder content: () -> Content) {
    self.content = content()
  }

  var body: some View {
    content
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

/// 快捷键录制与冲突校验公共工具
enum HotkeyRecordingHelper {

  /// 全局正在录制快捷键（仅在主线程读写）
  nonisolated(unsafe) static var isRecording = false

  /// NSEvent 修饰键掩码 → Carbon 修饰键掩码
  static func carbonModifiers(from flags: NSEvent.ModifierFlags) -> UInt32 {
    var m: UInt32 = 0
    if flags.contains(.control) { m |= HotkeyCombo.control }
    if flags.contains(.option) { m |= HotkeyCombo.option }
    if flags.contains(.shift) { m |= HotkeyCombo.shift }
    if flags.contains(.command) { m |= HotkeyCombo.command }
    return m
  }

  /// 获取当前剪贴板配置的热键组合
  static func currentClipboardCombo(settings: SettingsService? = nil) -> HotkeyCombo {
    if let settings {
      return settings.clipboardHotkey
    }
    let keyCode = UserDefaults.standard.object(forKey: AppSettings.clipboardHotkeyKeyCode) as? Int ?? 9
    let mods = UserDefaults.standard.object(forKey: AppSettings.clipboardHotkeyModifiers) as? Int ?? Int(HotkeyCombo.option)
    return HotkeyCombo(keyCode: UInt32(keyCode), modifiers: UInt32(mods))
  }

  /// 检查候选热键是否与截图当前生效或默认组合撞车
  @MainActor
  static func conflictsWithScreenshot(_ candidate: HotkeyCombo) -> HotkeyAction? {
    let overrides = HotkeyStore.loadAll()
    let activeCombos = ScreenshotModule.active?.effectiveCombos ?? [:]
    for action in HotkeyAction.allCases {
      let combo = activeCombos[action] ?? overrides[action] ?? action.fallbackCombos.first
      if combo == candidate {
        return action
      }
    }
    return nil
  }

  /// 检查候选热键是否与系统/模块内置固定快捷键撞车
  static func conflictsWithSystemOrModuleReserved(_ candidate: HotkeyCombo) -> String? {
    // 系统剪切/复制/粘贴/全选等高频文本快捷键不允许被全局劫持
    let dangerousCmdOnlyKeys: [UInt32: String] = [
      8: "⌘C", 9: "⌘V", 7: "⌘X", 0: "⌘A", 6: "⌘Z", 12: "⌘Q", 13: "⌘W", 49: "⌘Space"
    ]
    if candidate.modifiers == HotkeyCombo.command, let name = dangerousCmdOnlyKeys[candidate.keyCode] {
      return "不可使用系统/编辑快捷键 \(name)"
    }
    // 调度中心 F3 / ⌃↑ 门铃
    if (candidate.keyCode == 99 && candidate.modifiers == 0)
      || (candidate.keyCode == 126 && candidate.modifiers == HotkeyCombo.control) {
      return "该组合已被调度中心热键使用"
    }
    return nil
  }
}

/// 剪贴板与截图设置页共用的「定时清理周期」选择器
struct RetentionPeriodPickerSection: View {
  var title: String = "定时清理"
  let subtitle: String
  @Binding var selection: RetentionCleanupPeriod

  var body: some View {
    VStack(alignment: .leading, spacing: 7) {
      HStack(spacing: 6) {
        Text(title)
          .font(.system(size: 11))
          .foregroundColor(.white.opacity(0.82))
        Spacer()
        Text(subtitle)
          .font(.system(size: 10))
          .foregroundColor(selection == .never ? .white.opacity(0.45) : Color(red: 0.4, green: 0.8, blue: 1).opacity(0.85))
          .lineLimit(1)
          .truncationMode(.tail)
      }

      HStack(spacing: 4) {
        ForEach(RetentionCleanupPeriod.allCases, id: \.self) { period in
          let selected = selection == period
          Button(period.shortLabel) {
            selection = period
          }
          .buttonStyle(.plain)
          .font(.system(size: 10.5, weight: selected ? .semibold : .regular))
          .foregroundColor(selected ? .white : .white.opacity(0.55))
          .frame(maxWidth: .infinity)
          .padding(.vertical, 4.5)
          .background(
            RoundedRectangle(cornerRadius: 6)
              .fill(selected ? Color.white.opacity(0.18) : Color.white.opacity(0.06))
          )
        }
      }
    }
  }
}
