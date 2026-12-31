// Copyright 2026 Toolbox. All rights reserved.
//
// CommonFeaturesSettingsView.swift
// 工具箱「常用」合并设置页：外接屏息屏 + 清理模式 + 窗口吸附
//
// 所有冗长文字说明统一收敛至每个功能旁的「?」悬停提示气泡，保持单列紧凑视图。

import FinderSync
import SwiftUI

struct CommonFeaturesSettingsView: View {

  @ObservedObject var controller: ExternalDisplaySleepController
  @ObservedObject var accessibilityService: AccessibilityService
  @ObservedObject var settingsService: SettingsService
  @State private var isFinderExtensionEnabled: Bool = FinderEnhancementCoordinator.latestExtensionStatus.isEnabled
  @State private var shadowedExtensionAppPath: String? = FinderEnhancementCoordinator.latestExtensionStatus.shadowedAppPath

  var body: some View {
    VStack(spacing: 10) {
      externalDisplayCard
      cleaningModeCard
      edgeDockCard
      finderEnhancementCard
    }
    .onAppear {
      controller.refreshNow()
      refreshFinderExtensionStatus()
    }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
      refreshFinderExtensionStatus()
    }
    .onReceive(NotificationCenter.default.publisher(for: FinderEnhancementCoordinator.extensionStatusDidChangeNotification)) { _ in
      syncFinderExtensionStateSnapshot()
    }
  }

  // MARK: - 1. 外接屏息屏（无需辅助功能权限）

  private var externalDisplayCard: some View {
    GlassCard {
      VStack(spacing: 8) {
        HStack(spacing: 6) {
          Text("外接显示器")
            .font(.system(size: 10, weight: .semibold))
            .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)

          HelpTooltipButton(
            title: "外接屏断开与息屏说明",
            tips: [
              "默认走软件断开：像拔掉 HDMI 一样断开信号，窗口自动回到内建屏、显示器自行待机",
              "开启「仅遮黑」可保留双屏桌面布局，仅用全黑窗口遮住并尝试发 DDC 息屏",
              "仅在内建屏为主显示器时允许操作，避免无屏幕可用",
              "退出工具箱或 Mac 休眠前会自动恢复连接，不会留下断屏或黑屏",
            ]
          )

          Spacer()

          Text(displayCapabilityText)
            .font(.system(size: 9, weight: .medium))
            .foregroundColor(displayCapabilityColor)
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(Capsule().fill(ToolboxGlassTheme.swiftUIPlainWellFill))
        }

        if let first = controller.displays.first {
          HStack(spacing: 8) {
            Image(systemName: "display")
              .font(.system(size: 12))
              .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
            Text(controller.displays.count > 1
              ? "\(first.name) 等 \(controller.displays.count) 台"
              : "\(first.name) · \(first.resolutionText)")
              .font(.system(size: 11))
              .foregroundColor(ToolboxGlassTheme.swiftUILabelPrimary)
              .lineLimit(1)
              .truncationMode(.middle)
            Spacer()
            Circle()
              .fill(controller.isSleeping ? ToolboxGlassTheme.swiftUIWarningOrange : ToolboxGlassTheme.swiftUISwitchGreen)
              .frame(width: 6, height: 6)
          }
        } else {
          HStack(spacing: 8) {
            Image(systemName: "display")
              .font(.system(size: 12))
              .foregroundColor(ToolboxGlassTheme.swiftUILabelMuted)
            Text("未连接外接显示器")
              .font(.system(size: 11))
              .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
            Spacer()
          }
        }

        HStack(spacing: 8) {
          Button(action: { controller.toggle() }) {
            HStack(spacing: 6) {
              Image(systemName: actionIconName)
                .font(.system(size: 12))
              Text(controller.menuTitle)
                .font(.system(size: 12, weight: .semibold))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
          }
          .buttonStyle(
            .toolboxGlass(
              controller.canToggle ? .tinted(actionColor) : .clear,
              cornerRadius: 9
            )
          )
          .disabled(!controller.canToggle)

          HStack(spacing: 5) {
            Text("仅遮黑")
              .font(.system(size: 11))
              .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
            GlassToggle(isOn: $controller.softwareOnly)
          }
        }

        if let msg = controller.lastMessage ?? (controller.hasExternalDisplay ? controller.blockedReason : nil) {
          Text(msg)
            .font(.system(size: 10))
            .foregroundColor(controller.lastMessage == nil
              ? ToolboxGlassTheme.swiftUILabelSecondary
              : ToolboxGlassTheme.swiftUIAccentBlue)
            .frame(maxWidth: .infinity, alignment: .leading)
            .lineLimit(2)
        }
      }
      .padding(.horizontal, 14)
      .padding(.vertical, 11)
    }
  }

  private var displayCapabilityText: String {
    if !controller.softwareOnly && controller.disconnectAvailable {
      return "可真断开"
    }
    return controller.hardwareAvailable ? "DDC 可用" : "仅遮黑"
  }

  private var displayCapabilityColor: Color {
    if (!controller.softwareOnly && controller.disconnectAvailable) || controller.hardwareAvailable {
      return ToolboxGlassTheme.swiftUISwitchGreenText
    }
    return ToolboxGlassTheme.swiftUILabelSecondary
  }

  private var actionIconName: String {
    if controller.isDisconnected { return "cable.connector" }
    if controller.isSleeping { return "sun.max.fill" }
    return controller.willUseDisconnect ? "cable.connector.slash" : "moon.fill"
  }

  private var actionColor: Color {
    controller.isSleeping
      ? ToolboxGlassTheme.swiftUISwitchGreen
      : ToolboxGlassTheme.swiftUIAccentBlue
  }

  // MARK: - 2. 清理模式

  private var cleaningModeCard: some View {
    GlassCard {
      HStack(spacing: 10) {
        Image(systemName: "lock.rectangle.on.rectangle")
          .font(.system(size: 13))
          .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
          .frame(width: 26, height: 26)
          .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(ToolboxGlassTheme.swiftUIPlainWellFill))

        VStack(alignment: .leading, spacing: 2) {
          HStack(spacing: 5) {
            Text("锁定键盘")
              .font(.system(size: 13))
              .foregroundColor(ToolboxGlassTheme.swiftUILabelPrimary)
            HelpTooltipButton(
              title: "清理模式说明",
              tips: [
                "开启后全键盘输入将被拦截，可放心擦拭屏幕与键盘",
                "同时按住 ⌘ 和 L 持续 3 秒即可解锁（屏幕有进度环提示）",
                "长按期间按到其他键会作废进度，须重按 ⌘L 重新计时",
                "鼠标与触控板不受影响；右键菜单栏图标也可强制解锁",
              ],
              warning: "若光标位于密码框等安全输入区域，系统会屏蔽拦截，请先点击其他窗口再开启。"
            )
          }
          Text(accessibilityService.allPermissionsGranted
            ? (settingsService.isCleaningModeActive ? "已锁定 · 长按 ⌘L 三秒解锁" : "擦拭键盘屏幕防误触")
            : "需先授予辅助功能与录屏权限")
            .font(.system(size: 10))
            .foregroundColor(
              settingsService.isCleaningModeActive
                ? ToolboxGlassTheme.swiftUISwitchGreenText
                : ToolboxGlassTheme.swiftUILabelSecondary
            )
        }

        Spacer()

        if accessibilityService.allPermissionsGranted {
          GlassToggle(isOn: $settingsService.isCleaningModeActive)
        } else {
          permissionGrantChip
        }
      }
      .padding(.horizontal, 14)
      .padding(.vertical, 10)
    }
  }

  // MARK: - 3. 窗口吸附

  private var isOrbMode: Bool {
    EdgeDockDisplayMode.from(settingsService.edgeDockDisplayMode) == .floatingOrb
  }

  private var edgeDockTips: [String] {
    if isOrbMode {
      return [
        "拖窗口到屏幕左右边缘吸附，收拢为桌面悬浮球（0 窗自动隐藏）",
        "悬浮球可拖至任意位置；拖到外侧边缘自动半贴边，鼠标靠近浮出",
        "点击悬浮球展开窗口气泡（或按住 fn 悬停展开），点气泡项呼出并锁定",
        "再次点击已呼出项立即吸回；点气泡右侧 × 或拖离边缘彻底解除吸附",
        "右键悬浮球可快速全部解除、切回细线或打开设置",
      ]
    }
    return [
      "拖窗口到屏幕左右边缘吸附，变为该窗专属彩色线条",
      "按住 fn 悬停线条即预览；松开 fn 或移开鼠标自动缩回",
      "单击线条呼出并锁定（线变灰）；再点灰线吸附回去",
      "双击灰线彻底解除；呼出后拖离边缘也彻底解除",
      "在 Dock / 调度中心点吸附应用，窗口自动呼出锁定",
    ]
  }

  private var edgeDockCard: some View {
    GlassCard {
      VStack(spacing: 0) {
        HStack(spacing: 10) {
          Image(systemName: "sidebar.left")
            .font(.system(size: 13))
            .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
            .frame(width: 26, height: 26)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(ToolboxGlassTheme.swiftUIPlainWellFill))

          VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 5) {
              Text("窗口吸附")
                .font(.system(size: 13))
                .foregroundColor(ToolboxGlassTheme.swiftUILabelPrimary)
              HelpTooltipButton(
                title: isOrbMode ? "窗口吸附（悬浮球）" : "窗口吸附说明",
                tips: edgeDockTips
              )
            }
            Text(accessibilityService.allPermissionsGranted
              ? "拖拽窗口到屏幕左右边缘吸附"
              : "需先授予辅助功能与录屏权限")
              .font(.system(size: 10))
              .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
          }

          Spacer()

          if accessibilityService.allPermissionsGranted {
            GlassToggle(isOn: $settingsService.enableEdgeDock)
          } else {
            permissionGrantChip
          }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)

        if accessibilityService.allPermissionsGranted && settingsService.enableEdgeDock {
          Divider()
            .background(ToolboxGlassTheme.swiftUISubtleDivider)
            .padding(.horizontal, 14)

          HStack(spacing: 10) {
            Image(systemName: isOrbMode ? "circle.circle" : "line.3.horizontal")
              .font(.system(size: 12))
              .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
              .frame(width: 26, height: 26)
              .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(ToolboxGlassTheme.swiftUIPlainWellFill))

            VStack(alignment: .leading, spacing: 1) {
              Text("收纳外观")
                .font(.system(size: 12))
                .foregroundColor(ToolboxGlassTheme.swiftUILabelPrimary)
              Text(isOrbMode ? "桌面悬浮球 + 气泡列表" : "贴边 1pt 彩色细线")
                .font(.system(size: 9.5))
                .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
            }

            Spacer()

            HStack(spacing: 3) {
              edgeDockModePill(title: "侧边细线", value: EdgeDockDisplayMode.lineStrip.rawValue)
              edgeDockModePill(title: "悬浮球", value: EdgeDockDisplayMode.floatingOrb.rawValue)
            }
            .padding(3)
            .background(
              RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(ToolboxGlassTheme.swiftUIPlainWellFill)
                .overlay(
                  RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(ToolboxGlassTheme.swiftUISubtleDivider, lineWidth: 0.5)
                )
            )
          }
          .padding(.horizontal, 14)
          .padding(.vertical, 8)
        }
      }
    }
  }

  private func edgeDockModePill(title: String, value: String) -> some View {
    let selected = settingsService.edgeDockDisplayMode == value
    return Button(action: {
      settingsService.edgeDockDisplayMode = value
    }) {
      Text(title)
        .font(.system(size: 11, weight: selected ? .semibold : .regular))
        .foregroundColor(selected ? ToolboxGlassTheme.swiftUIAccentBlue : ToolboxGlassTheme.swiftUILabelSecondary)
        .padding(.horizontal, 9)
        .padding(.vertical, 4.5)
        .background(
          RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(selected ? ToolboxGlassTheme.swiftUIAccentBlue.opacity(0.16) : Color.clear)
        )
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
  }

  // MARK: - 4. 访达增强

  private var finderEnhancementCard: some View {
    GlassCard {
      VStack(spacing: 0) {
        HStack(spacing: 10) {
          Image(systemName: "doc.badge.plus")
            .font(.system(size: 13))
            .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
            .frame(width: 26, height: 26)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(ToolboxGlassTheme.swiftUIPlainWellFill))

          VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 5) {
              Text("访达增强")
                .font(.system(size: 13))
                .foregroundColor(ToolboxGlassTheme.swiftUILabelPrimary)
              HelpTooltipButton(
                title: "访达增强说明",
                tips: [
                  "空白处或文件夹右键可新建 txt、md、json、Word、Excel、PPT 文件",
                  "选中文件或文件夹右键可「复制路径」，多选按行自动拼接",
                  "选中文件右键「剪切」，或直接按 ⌘X 剪切文件（重命名/搜索框内保留文本剪切）",
                  "在目标目录按 ⌘V 或右键「移动粘贴到此」即可直接移动文件",
                  "首次使用右键菜单需在「\(finderExtensionSettingsPathText)」中开启「工具箱」（部分系统归类在「文件提供程序」或「访达扩展」）",
                ]
              )
            }
            Text(finderEnhancementSubtitle)
              .font(.system(size: 10))
              .foregroundColor(finderEnhancementSubtitleColor)
              .lineLimit(1)
              .minimumScaleFactor(0.88)
          }

          Spacer()

          GlassToggle(isOn: $settingsService.enableFinderEnhancement)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)

        if settingsService.enableFinderEnhancement && (!isFinderExtensionEnabled || !accessibilityService.isAccessibilityTrusted || shadowedExtensionAppPath != nil) {
          Divider()
            .background(ToolboxGlassTheme.swiftUISubtleDivider)
            .padding(.horizontal, 14)

          HStack(spacing: 8) {
            if !isFinderExtensionEnabled || !accessibilityService.isAccessibilityTrusted {
              Image(systemName: "puzzlepiece.extension")
                .font(.system(size: 11))
                .foregroundColor(ToolboxGlassTheme.swiftUIWarningOrange)

              Text(!isFinderExtensionEnabled ? "右键扩展尚未开启" : "⌘X/⌘V 需辅助功能权限")
                .font(.system(size: 10))
                .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)

              Spacer()

              if !isFinderExtensionEnabled {
                Button(action: {
                  if let coord = FinderEnhancementCoordinator.shared {
                    coord.openExtensionSettings()
                  } else {
                    FIFinderSyncController.showExtensionManagementInterface()
                  }
                  DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    refreshFinderExtensionStatus()
                  }
                }) {
                  Text("去开启")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundColor(ToolboxGlassTheme.swiftUIAccentBlue)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                }
                .buttonStyle(.toolboxGlass(.clear))
              } else if !accessibilityService.isAccessibilityTrusted {
                permissionGrantChip
              }
            } else if let shadowedPath = shadowedExtensionAppPath {
              Image(systemName: "info.circle")
                .font(.system(size: 11))
                .foregroundColor(ToolboxGlassTheme.swiftUIAccentBlue)

              Text("当前右键由 \((shadowedPath as NSString).deletingLastPathComponent) 下的工具箱提供")
                .font(.system(size: 10))
                .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
                .lineLimit(1)
                .truncationMode(.middle)

              Spacer()
            }
          }
          .padding(.horizontal, 14)
          .padding(.vertical, 8)
        }
      }
    }
  }

  private var finderExtensionSettingsPathText: String {
    if #available(macOS 15.0, *) {
      return "系统设置 → 登录项与扩展"
    }
    return "系统设置 → 隐私与安全性 → 扩展 → 访达扩展"
  }

  private var finderEnhancementSubtitle: String {
    if !settingsService.enableFinderEnhancement {
      return "已关闭访达右键增强与 ⌘X/⌘V 移动"
    }
    return isFinderExtensionEnabled
      ? "右键新建/剪切/复制路径 · ⌘X/⌘V 已就绪"
      : "右键扩展待启用 · ⌘X/⌘V 移动可用"
  }

  private var finderEnhancementSubtitleColor: Color {
    if !settingsService.enableFinderEnhancement {
      return ToolboxGlassTheme.swiftUILabelSecondary
    }
    return isFinderExtensionEnabled
      ? ToolboxGlassTheme.swiftUISwitchGreenText
      : ToolboxGlassTheme.swiftUIWarningOrange
  }

  private func syncFinderExtensionStateSnapshot() {
    let status = FinderEnhancementCoordinator.latestExtensionStatus
    if isFinderExtensionEnabled != status.isEnabled {
      isFinderExtensionEnabled = status.isEnabled
    }
    if shadowedExtensionAppPath != status.shadowedAppPath {
      shadowedExtensionAppPath = status.shadowedAppPath
    }
  }

  private func refreshFinderExtensionStatus() {
    syncFinderExtensionStateSnapshot()
    FinderEnhancementCoordinator.shared?.refreshExtensionStatus()
  }

  // MARK: - 权限小按钮

  private var permissionGrantChip: some View {
    Button(action: {
      if !accessibilityService.isAccessibilityTrusted {
        accessibilityService.requestAccessibilityPermission()
      } else if !accessibilityService.isScreenRecordingGranted {
        accessibilityService.requestScreenRecordingPermission()
      }
    }) {
      Text(!accessibilityService.isAccessibilityTrusted ? "授辅助功能" : "授录屏权限")
        .font(.system(size: 10.5, weight: .medium))
        .foregroundColor(ToolboxGlassTheme.swiftUIAccentBlue)
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
    }
    .buttonStyle(.toolboxGlass(.clear))
  }
}
