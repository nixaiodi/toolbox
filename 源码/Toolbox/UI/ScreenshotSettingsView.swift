// Copyright 2026 Toolbox. All rights reserved.
//
// ScreenshotSettingsView.swift
// 工具箱面板「截图」设置 tab（F3，原独立应用「轻截图」设置并入）
//
// 内容：功能开关 / 快捷截图入口 / 热键一排四项（点格即录，F4-2 紧凑布局）/ 历史保留档位 / 数据目录。
// 录制采用行内录制模式：本地事件监视器仅录制期间存在（空闲零开销），
// 替代独立版的自绘 NSWindow 设置窗（2026-08-24 该窗栈存在闪退面且风格不统一，已整体移除）。

import SwiftUI
import AppKit
import Carbon.HIToolbox

struct ScreenshotSettingsView: View {

  @ObservedObject var settingsService: SettingsService

  /// 生效热键表（持久化覆盖优先于启动注册表；首帧即读取避免「未注册 → 快捷键」闪烁）
  @State private var combos: [HotkeyAction: HotkeyCombo] = ScreenshotModule.active?.effectiveCombos ?? [:]
  /// 当前处于录制态的动作（nil = 未在录制）
  @State private var recordingAction: HotkeyAction?
  @State private var recordHint: String?
  @State private var keyMonitor: Any?
  @State private var recordingOwnerID = UUID()

  var body: some View {
    VStack(spacing: 10) {
      enableCard
      recordingCard
      if settingsService.enableScreenshot {
        hotkeyCard
        dataCard
      }
    }
    .onAppear { refresh() }
    .onDisappear { stopRecording() }
    .onReceive(NotificationCenter.default.publisher(for: HotkeyRecordingHelper.cancelRecordingNotification)) { _ in
      stopRecording()
    }
    // 两参数闭包：macOS 14 起单参数 onChange(of:perform:) 已废弃（2026-09-09 P2-3）
    // 异步到下一轮主循环，确保 ScreenshotModule 已完成 start() 并挂好 active 引用
    .onChange(of: settingsService.enableScreenshot) { _, _ in
      DispatchQueue.main.async { refresh() }
    }
  }

  // MARK: - 功能开关卡片

  private var enableCard: some View {
    glassCard("截图") {
      HStack {
        HStack(spacing: 10) {
          rowIcon("camera.viewfinder")
          VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 5) {
              Text("启用截图")
                .font(.system(size: 13))
                .foregroundColor(ToolboxGlassTheme.swiftUILabelPrimary)
              HelpTooltipButton(
                title: "截图与贴图说明",
                tips: [
                  "关闭后立即注销全部截图热键，零后台唤醒",
                  "支持区域框选、气泡/马赛克/文字标注与桌面悬浮贴图",
                  "点击区域截图中的复制，若开启剪贴板也会同步上绳",
                ]
              )
            }
            Text("区域 / 贴图")
              .font(.system(size: 10))
              .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
          }
        }

        Spacer()

        GlassToggle(isOn: $settingsService.enableScreenshot)
          .accessibilityLabel("启用截图")
      }
      .padding(.horizontal, 16)
      .padding(.vertical, 12)
    }
  }

  // MARK: - 录屏入口卡片（平时零驻留，点击才创建会话）

  private var recordingCard: some View {
    glassCard("录屏") {
      HStack {
        HStack(spacing: 10) {
          rowIcon("record.circle")
          VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 5) {
              Text("屏幕录制")
                .font(.system(size: 13))
                .foregroundColor(ToolboxGlassTheme.swiftUILabelPrimary)
              HelpTooltipButton(
                title: "屏幕录制说明",
                tips: [
                  "不打开录屏时零常驻流、零定时器、零内存占用",
                  "支持全屏 / 区域 / 单窗口录制与免驱动系统内录",
                  "默认 H.265 硬编 + MP4 + 60fps，保存至 ~/Movies/Toolbox",
                ]
              )
            }
            let codecName = (RecordingCodec(rawValue: settingsService.screenRecordCodec) ?? .hevc).shortName
            let formatName = (RecordingContainer(rawValue: settingsService.screenRecordContainer) ?? .mp4).displayName
            Text("\(codecName) · \(settingsService.screenRecordFPS)fps · \(formatName)")
              .font(.system(size: 10))
              .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
          }
        }

        Spacer()

        HStack(spacing: 6) {
          Button {
            ScreenRecordingCoordinator.openSettings(settings: settingsService)
          } label: {
            Text("设置")
              .font(.system(size: 11, weight: .medium))
              .padding(.horizontal, 10)
              .padding(.vertical, 5)
          }
          .buttonStyle(.toolboxGlass(.clear))

          Button {
            ScreenRecordingCoordinator.toggleFromMenuBar(settings: settingsService)
          } label: {
            Text(ScreenRecordingCoordinator.isActivelyRecording ? "停止" : "开始录屏")
              .font(.system(size: 11, weight: .semibold))
              .padding(.horizontal, 11)
              .padding(.vertical, 5)
          }
          .buttonStyle(.toolboxGlass(.tinted(ToolboxGlassTheme.swiftUIDangerRed)))
        }
      }
      .padding(.horizontal, 16)
      .padding(.vertical, 12)
    }
  }

  // F-3：「快捷截图」入口卡片已按用户裁定删除（用户只用快捷键截图，不点按钮）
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
        HStack {
          if recordingAction != nil {
            Text(recordHint ?? "正在录制「\(recordingAction?.displayName ?? "")」…新组合键需含 ⌘ / ⌥ / ⌃，或直接按 F1–F12 单键；Esc 取消")
              .font(.system(size: 10))
              .foregroundColor(recordHint != nil ? ToolboxGlassTheme.swiftUIWarningOrange : ToolboxGlassTheme.swiftUILabelSecondary)
          } else {
            Text("点击对应格即可录制；单键支持 F1–F12")
              .font(.system(size: 10))
              .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
          }
          Spacer()
          Button(action: {
            stopRecording()
            ScreenshotModule.active?.resetCombosToDefaults()
            refresh()
          }) {
            Text("恢复默认")
              .font(.system(size: 10, weight: .medium))
              .padding(.horizontal, 8)
              .padding(.vertical, 3)
          }
          .buttonStyle(.toolboxGlass(.clear))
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
          .foregroundColor(isRecording ? ToolboxGlassTheme.swiftUIDangerRed : ToolboxGlassTheme.swiftUILabelSecondary)
        Text(isRecording ? "Esc 取消" : comboText(for: action))
          .font(.system(size: 12, weight: .semibold))
          .lineLimit(1)
          .minimumScaleFactor(0.7)
          .foregroundColor(isRecording ? ToolboxGlassTheme.swiftUIDangerRed : ToolboxGlassTheme.swiftUILabelPrimary)
      }
      .frame(maxWidth: .infinity)
      .padding(.vertical, 8)
      .background(
        RoundedRectangle(cornerRadius: 9, style: .continuous)
          .fill(isRecording ? ToolboxGlassTheme.swiftUIDangerRed.opacity(0.14) : ToolboxGlassTheme.swiftUIPlainWellFill)
          .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
              .strokeBorder(
                isRecording ? ToolboxGlassTheme.swiftUIDangerRed.opacity(0.36) : ToolboxGlassTheme.swiftUISubtleDivider,
                lineWidth: 0.6
              )
          )
      )
    }
    .buttonStyle(.plain)
  }

  private func comboText(for action: HotkeyAction) -> String {
    guard let c = combos[action] else { return "未注册" }
    return c.displayFull   // 实际键名（如 ⌥F1），不再用动作固定字母
  }

  // F-4：「历史记录/保留条数」卡片已随截图历史归档功能整删
  // MARK: - 数据目录卡片
  // F4-4（李工 2026-08-25）：历史库已并入统一数据目录（数据根目录派生），
  // 删除「历史数据目录」行；仅保留动态路径的「截图保存目录」入口。

  private var dataCard: some View {
    glassCard("数据") {
      VStack(spacing: 0) {
        dataRow(
          icon: "folder",
          label: "贴图右键保存目录",
          subtitle: SaveFolder.displayPath
        ) {
          ScreenshotModule.active?.openSaveFolder()
        }

        Divider()
          .background(ToolboxGlassTheme.swiftUISubtleDivider)
          .padding(.horizontal, 16)

        RetentionPeriodPickerSection(
          subtitle: settingsService.screenshotRetentionDays == .never
            ? "默认不自动清理"
            : "超过 \(settingsService.screenshotRetentionDays.displayName) 自动清理保存目录",
          selection: $settingsService.screenshotRetentionDays
        )
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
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
            .foregroundColor(ToolboxGlassTheme.swiftUILabelPrimary)
          Text(subtitle)
            .font(.system(size: 10))
            .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
            .lineLimit(1)
            .truncationMode(.middle)
        }
      }
      Spacer()
      Button(action: action) {
        Text("打开")
          .font(.system(size: 11, weight: .medium))
          .padding(.horizontal, 12)
          .padding(.vertical, 5)
      }
      .buttonStyle(.toolboxGlass(.clear))
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 9)
  }

  // MARK: - 录制生命周期（监视器仅录制期间存在）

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
    HotkeyRecordingHelper.beginRecording(owner: recordingOwnerID)
    recordHint = nil
    keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
      guard recordingAction != nil else { return event }

      // Esc 取消录制
      if event.keyCode == 53 {
        stopRecording()
        return nil
      }

      let modifiers = HotkeyRecordingHelper.carbonModifiers(from: event.modifierFlags)
      let hasRequiredModifier = (modifiers & (HotkeyCombo.control | HotkeyCombo.option | HotkeyCombo.command)) != 0
      if !hasRequiredModifier {
        // 单键白名单（2026-09-03）：无修饰键仅放行 F1–F12——功能键区不会劫持打字；
        // 字母/数字等单键注册为全局热键会令系统任何输入场景触发截图，仍要求加修饰键。
        let candidate = HotkeyCombo(keyCode: UInt32(event.keyCode), modifiers: modifiers)
        guard candidate.isAllowedSingleKey else {
          recordHint = "需含 ⌘ / ⌥ / ⌃ 修饰键；单键仅支持 F1–F12"
          return nil
        }
      }

      let combo = HotkeyCombo(keyCode: UInt32(event.keyCode), modifiers: modifiers)
      guard let target = recordingAction else { return nil }
      if ScreenshotModule.active?.applyCombo(target, combo: combo) == true {
        refresh()
        stopRecording()
      } else {
        recordHint = "该组合已被占用（系统/其他模块或软件）"
      }
      return nil
    }
  }

  private func stopRecording() {
    recordingAction = nil
    HotkeyRecordingHelper.endRecording(owner: recordingOwnerID)
    recordHint = nil
    if let monitor = keyMonitor {
      NSEvent.removeMonitor(monitor)
      keyMonitor = nil
    }
  }

  private func refresh() {
    guard settingsService.enableScreenshot else { return }
    let latest = ScreenshotModule.active?.effectiveCombos ?? [:]
    if combos != latest {
      combos = latest
    }
  }

  // MARK: - 卡片容器（与其他 tab 同款样式语言）

  private func glassCard<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
    GlassCard {
      VStack(spacing: 0) {
        HStack {
          Text(title)
            .font(.system(size: 10, weight: .semibold))
            .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
            .textCase(.uppercase)
          Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 6)

        content()
      }
    }
  }

  private func rowIcon(_ name: String) -> some View {
    Image(systemName: name)
      .font(.system(size: 13))
      .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
      .frame(width: 28, height: 28)
      .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(ToolboxGlassTheme.swiftUIPlainWellFill))
  }
}
