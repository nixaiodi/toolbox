// Copyright 2026 Toolbox. All rights reserved.
//
// ScreenshotSettingsView.swift
// 工具箱面板「截图」设置 tab（F3，原独立应用「轻截图」设置并入）
//
// 内容：功能开关 / 快捷截图入口 / 热键一排四项（点格即录，F4-2 紧凑布局）/ 历史保留档位 / 数据目录。
// 录制采用剪切板页同款模式：本地事件监视器仅录制期间存在（空闲零开销），
// 替代独立版的自绘 NSWindow 设置窗（2026-08-24 该窗栈存在闪退面且风格不统一，已整体移除）。

import SwiftUI
import AppKit
import Carbon.HIToolbox

struct ScreenshotSettingsView: View {

  @ObservedObject var settingsService: SettingsService

  /// 生效热键表（持久化覆盖优先于启动注册表）
  @State private var combos: [HotkeyAction: HotkeyCombo] = [:]
  /// 当前处于录制态的动作（nil = 未在录制）
  @State private var recordingAction: HotkeyAction?
  @State private var recordHint: String?
  @State private var keyMonitor: Any?

  /// 历史保留条数（本地状态镜像 HistoryStore.customKeep）
  @State private var historyKeep: Int = HistoryStore.customKeep

  var body: some View {
    ScrollView(showsIndicators: false) {
      VStack(spacing: 12) {
        enableCard
        if settingsService.enableScreenshot {
          captureCard
          hotkeyCard
          historyCard
          dataCard
        }
      }
    }
    .onAppear { refresh() }
    .onDisappear { stopRecording() }
    // 两参数闭包：macOS 14 起单参数 onChange(of:perform:) 已废弃（2026-09-09 P2-3）
    .onChange(of: settingsService.enableScreenshot) { _, _ in refresh() }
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

  // MARK: - 热键卡片（一排四项，点格即录——F4-2 紧凑布局，李工 2026-08-25）
  // 原为 4 行纵向列表（约 190pt），压缩为单行等宽单元格（约 80pt）；
  // 点击单元格进入该动作录制态，复用既有行内录制监视器（空闲零开销不变）。

  private var hotkeyCard: some View {
    glassCard("快捷键") {
      VStack(spacing: 8) {
        HStack(spacing: 6) {
          ForEach(HotkeyAction.allCases, id: \.self) { action in
            hotkeyCell(action)
          }
        }
        if recordingAction != nil {
          Text(recordHint ?? "正在录制「\(recordingAction?.displayName ?? "")」…新组合键需含 ⌘ / ⌥ / ⌃，或直接按 F1–F12 单键；Esc 取消")
            .font(.system(size: 10))
            .foregroundColor(recordHint != nil ? Color.orange.opacity(0.9) : .white.opacity(0.55))
            .frame(maxWidth: .infinity, alignment: .leading)
        }
      }
      .padding(.horizontal, 12)
      .padding(.top, 2)
      .padding(.bottom, 10)
    }
  }

  /// 单个热键单元格：上=动作名，下=当前组合键；点击进入录制态
  private func hotkeyCell(_ action: HotkeyAction) -> some View {
    let isRecording = recordingAction == action
    return Button(action: { toggleRecording(action) }) {
      VStack(spacing: 3) {
        Text(isRecording ? "请按键…" : action.displayName)
          .font(.system(size: 10))
          .lineLimit(1)
          .minimumScaleFactor(0.8)
          .foregroundColor(.white.opacity(isRecording ? 1 : 0.7))
        Text(isRecording ? "Esc 取消" : comboText(for: action))
          .font(.system(size: 12, weight: .semibold))
          .lineLimit(1)
          .minimumScaleFactor(0.7)
          .foregroundColor(isRecording ? Color.red.opacity(0.95) : .white)
      }
      .frame(maxWidth: .infinity)
      .padding(.vertical, 8)
      .background(
        RoundedRectangle(cornerRadius: 9)
          .fill(isRecording ? Color.red.opacity(0.18) : Color.white.opacity(0.08))
          .overlay(
            RoundedRectangle(cornerRadius: 9)
              .stroke(Color.white.opacity(isRecording ? 0.28 : 0.1), lineWidth: 0.5)
          )
      )
    }
    .buttonStyle(.plain)
  }

  private func comboText(for action: HotkeyAction) -> String {
    guard let c = combos[action] else { return "未注册" }
    return c.displayFull   // 实际键名（如 ⌥F1），不再用动作固定字母
  }

  // MARK: - 历史保留卡片

  private var historyCard: some View {
    glassCard("历史记录") {
      HStack {
        HStack(spacing: 10) {
          rowIcon("clock.arrow.circlepath")
          VStack(alignment: .leading, spacing: 2) {
            Text("保留条数")
              .font(.system(size: 13))
              .foregroundColor(.white)
            Text("超出自动清理最旧记录")
              .font(.system(size: 10))
              .foregroundColor(.white.opacity(0.6))
          }
        }
        Spacer()
        Picker("", selection: $historyKeep) {
          ForEach([10, 20, 30, 40, 50, 60, 70, 80, 90, 100], id: \.self) { n in
            Text("\(n) 条").tag(n)
          }
        }
        .labelsHidden()
        .frame(width: 108)
        .pickerStyle(.menu)
      }
      .padding(.horizontal, 16)
      .padding(.vertical, 12)
    }
    // 两参数闭包：macOS 14 起单参数 onChange(of:perform:) 已废弃（2026-09-09 P2-3）
    .onChange(of: historyKeep) { _, newValue in
      HistoryStore.customKeep = max(10, min(100, newValue))
      HistoryStore.prune()
    }
  }

  // MARK: - 数据目录卡片
  // F4-4（李工 2026-08-25）：历史库已并入统一数据目录（剪切板存储位置派生），
  // 删除「历史数据目录」行；仅保留动态路径的「截图保存目录」入口。

  private var dataCard: some View {
    glassCard("数据") {
      VStack(spacing: 0) {
        dataRow(
          icon: "folder",
          label: "截图保存目录",
          subtitle: SaveFolder.displayPath
        ) {
          ScreenshotModule.active?.openSaveFolder()
        }
      }
      .padding(.bottom, 4)
    }
  }

  private func dataRow(icon: String, label: String, subtitle: String,
                       action: @escaping () -> Void) -> some View {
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
            .lineLimit(1)
            .truncationMode(.middle)
        }
      }
      Spacer()
      Button(action: action) {
        Text("打开")
          .font(.system(size: 11, weight: .medium))
          .foregroundColor(.white)
          .padding(.horizontal, 12)
          .padding(.vertical, 5)
          .background(Capsule().fill(Color.white.opacity(0.12)))
      }
      .buttonStyle(.plain)
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 9)
  }

  // MARK: - 录制生命周期（与 ClipboardSettingsView 同款：监视器仅录制期间存在）

  private func toggleRecording(_ action: HotkeyAction) {
    if recordingAction == action {
      stopRecording()
    } else {
      stopRecording()          // 换行动作：先收掉上一行录制态
      startRecording(action)
    }
  }

  private func startRecording(_ action: HotkeyAction) {
    recordingAction = action
    recordHint = nil
    keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
      guard recordingAction != nil else { return event }

      // Esc 取消录制
      if event.keyCode == 53 {
        stopRecording()
        return nil
      }

      let modifiers = carbonModifiers(from: event.modifierFlags)
      let hasRequiredModifier = modifiers & (Int(controlKey) | Int(optionKey) | Int(cmdKey)) != 0
      if !hasRequiredModifier {
        // 单键白名单（2026-09-03）：无修饰键仅放行 F1–F12——功能键区不会劫持打字；
        // 字母/数字等单键注册为全局热键会令系统任何输入场景触发截图，仍要求加修饰键。
        let candidate = HotkeyCombo(keyCode: UInt32(event.keyCode), modifiers: UInt32(modifiers))
        guard candidate.isAllowedSingleKey else {
          recordHint = "需含 ⌘ / ⌥ / ⌃ 修饰键；单键仅支持 F1–F12"
          return nil
        }
      }

      let combo = HotkeyCombo(keyCode: UInt32(event.keyCode), modifiers: UInt32(modifiers))
      let target = recordingAction ?? .region
      if ScreenshotModule.active?.applyCombo(target, combo: combo) == true {
        refresh()
      }
      stopRecording()
      return nil
    }
  }

  private func stopRecording() {
    recordingAction = nil
    recordHint = nil
    if let monitor = keyMonitor {
      NSEvent.removeMonitor(monitor)
      keyMonitor = nil
    }
  }

  /// NSEvent 修饰键掩码 → Carbon 掩码（与剪贴板录制器同一规则）
  private func carbonModifiers(from flags: NSEvent.ModifierFlags) -> Int {
    var carbon = 0
    if flags.contains(.control) { carbon |= Int(controlKey) }
    if flags.contains(.option)  { carbon |= Int(optionKey) }
    if flags.contains(.shift)   { carbon |= Int(shiftKey) }
    if flags.contains(.command) { carbon |= Int(cmdKey) }
    return carbon
  }

  private func refresh() {
    guard settingsService.enableScreenshot else { return }
    combos = ScreenshotModule.active?.effectiveCombos ?? [:]
  }

  // MARK: - 卡片容器（与其他 tab 同款样式语言）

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
}
