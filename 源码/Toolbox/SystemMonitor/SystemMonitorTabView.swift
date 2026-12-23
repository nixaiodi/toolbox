// Copyright 2026 Toolbox. All rights reserved.
//
// SystemMonitorTabView.swift
// 工具箱「监控」Tab 页：状态栏稳妥指标开关 + 悬停可关闭运行中进程列表 + 独立卸载器入口

import SwiftUI

struct SystemMonitorTabView: View {

  @ObservedObject var metricsService: SystemMetricsService
  @ObservedObject var settingsService: SettingsService

  @State private var hoveredAppID: String?
  @State private var hoveredInfoAppID: String?

  private var maxMemoryBytes: UInt64 {
    max(1, metricsService.runningApps.first?.memoryBytes ?? 1)
  }

  private var memoryAccentColor: Color {
    let pct = metricsService.memory.roundedPercent
    if pct >= 85 { return Color(red: 1.0, green: 0.38, blue: 0.35) }
    if pct >= 65 { return Color(red: 1.0, green: 0.68, blue: 0.22) }
    return Color(red: 0.188, green: 0.82, blue: 0.345)
  }

  var body: some View {
    VStack(spacing: 10) {
      statusBarSwitchCard
      runningAppsCard
      toolsEntryCard
    }
    .onAppear {
      metricsService.setMonitorTabSelected(true)
    }
    .onDisappear {
      metricsService.setMonitorTabSelected(false)
      hoveredAppID = nil
      hoveredInfoAppID = nil
    }
  }

  // MARK: - 1. 状态栏监控指标开关

  private var statusBarSwitchCard: some View {
    GlassCard {
      VStack(spacing: 8) {
        HStack(spacing: 6) {
          Text("状态栏显示")
            .font(.system(size: 11, weight: .semibold))
            .foregroundColor(.white)

          HelpTooltipButton(
            title: "状态栏监控说明",
            tips: [
              "未勾选任何指标时，菜单栏显示工具箱原 Logo",
              "勾选任意指标后将直接替换原 Logo；多选之间用「｜」分隔",
              "温度仅支持 Apple Silicon（M 芯片），读取芯片最高温，每 10s 低频采样",
              "取消勾选全部指标或锁屏/休眠时立即停表释放资源，做到零驻留",
            ]
          )

          Spacer()

          Text(activeCountText)
            .font(.system(size: 9.5, weight: .medium))
            .foregroundColor(.white.opacity(0.55))
        }

        HStack(spacing: 5) {
          metricChip(
            title: "内存",
            value: "\(metricsService.memory.roundedPercent)%",
            isOn: $settingsService.showMonitorMemory
          )
          metricChip(
            title: "CPU",
            value: "\(Int(metricsService.cpuPercent.rounded()))%",
            isOn: $settingsService.showMonitorCPU
          )
          metricChip(
            title: "磁盘",
            value: "\(metricsService.disk.roundedPercent)%",
            isOn: $settingsService.showMonitorDisk
          )
          metricChip(
            title: "网速",
            value: SystemMetricsPolicy.formatCompactSpeed(metricsService.netSpeed.downloadBytesPerSec),
            isOn: $settingsService.showMonitorNetSpeed
          )
          if SystemTemperatureReader.isAvailable {
            metricChip(
              title: "温度",
              value: metricsService.temperatureCelsius.map { "\(Int($0.rounded()))°C" } ?? "--°C",
              isOn: $settingsService.showMonitorTemperature
            )
          }
        }
      }
      .padding(.horizontal, 12)
      .padding(.vertical, 10)
    }
  }

  private var activeCountText: String {
    let count = [
      settingsService.showMonitorMemory,
      settingsService.showMonitorCPU,
      settingsService.showMonitorDisk,
      settingsService.showMonitorNetSpeed,
      settingsService.showMonitorTemperature && SystemTemperatureReader.isAvailable,
    ].filter { $0 }.count
    return count == 0 ? "已停用 · 0 驻留" : "已显示 \(count) 项"
  }

  private func metricChip(title: String, value: String, isOn: Binding<Bool>) -> some View {
    Button(action: {
      isOn.wrappedValue.toggle()
    }) {
      VStack(spacing: 2) {
        Text(title)
          .font(.system(size: 11, weight: isOn.wrappedValue ? .semibold : .regular))
          .foregroundColor(isOn.wrappedValue ? .white : .white.opacity(0.55))
        Text(isOn.wrappedValue ? value : "关闭")
          .font(.system(size: 9.5).monospacedDigit())
          .foregroundColor(isOn.wrappedValue ? Color(red: 0.4, green: 0.85, blue: 1.0) : .white.opacity(0.32))
          .lineLimit(1)
          .minimumScaleFactor(0.75)
      }
      .frame(maxWidth: .infinity)
      .padding(.vertical, 6)
      .background(
        RoundedRectangle(cornerRadius: 8)
          .fill(isOn.wrappedValue ? Color(red: 0.22, green: 0.52, blue: 0.92).opacity(0.28) : Color.white.opacity(0.05))
      )
      .overlay(
        RoundedRectangle(cornerRadius: 8)
          .stroke(isOn.wrappedValue ? Color(red: 0.4, green: 0.78, blue: 1.0).opacity(0.5) : Color.white.opacity(0.08), lineWidth: 0.8)
      )
    }
    .buttonStyle(.plain)
  }

  // MARK: - 2. 运行中进程列表（对齐用户截图交互）

  private var runningAppsCard: some View {
    GlassCard {
      VStack(spacing: 0) {
        HStack(spacing: 7) {
          Image(systemName: "memorychip")
            .font(.system(size: 12))
            .foregroundColor(.white.opacity(0.78))

          Text("内存占用")
            .font(.system(size: 12, weight: .semibold))
            .foregroundColor(.white.opacity(0.92))

          Text("\(metricsService.memory.roundedPercent)%")
            .font(.system(size: 13, weight: .bold).monospacedDigit())
            .foregroundColor(memoryAccentColor)

          Spacer()

          Text(SystemMetricsPolicy.formatBytes(metricsService.memory.usedBytes))
            .font(.system(size: 10).monospacedDigit())
            .foregroundColor(.white.opacity(0.45))

          Button(action: {
            metricsService.refreshNow(includeProcesses: true)
          }) {
            Image(systemName: "arrow.clockwise")
              .font(.system(size: 10.5, weight: .medium))
              .foregroundColor(.white.opacity(0.65))
              .frame(width: 22, height: 22)
              .background(Circle().fill(Color.white.opacity(0.08)))
          }
          .buttonStyle(.plain)
          .help("立即刷新进程列表")
        }
        .padding(.horizontal, 12)
        .padding(.top, 10)
        .padding(.bottom, 8)

        Divider()
          .background(Color.white.opacity(0.08))
          .padding(.horizontal, 12)

        if metricsService.runningApps.isEmpty {
          VStack(spacing: 6) {
            ProgressView()
              .scaleEffect(0.7)
            Text("正在读取运行中的应用…")
              .font(.system(size: 11))
              .foregroundColor(.white.opacity(0.48))
          }
          .frame(maxWidth: .infinity)
          .frame(height: 220)
        } else {
          ScrollView(.vertical, showsIndicators: true) {
            LazyVStack(spacing: 3) {
              ForEach(metricsService.runningApps) { app in
                processRow(app)
              }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
          }
          .frame(height: 204)
        }
      }
    }
  }

  private func processRow(_ app: RunningAppItem) -> some View {
    let isHovered = hoveredAppID == app.id
    let ratio = min(1.0, max(0.06, Double(app.memoryBytes) / Double(maxMemoryBytes)))

    return ZStack(alignment: .leading) {
      // 底层内存占比条（还原参考截图层次感）
      GeometryReader { geo in
        RoundedRectangle(cornerRadius: 7)
          .fill(Color.white.opacity(isHovered ? 0.11 : 0.06))
          .frame(width: max(36, geo.size.width * ratio))
      }

      HStack(spacing: 8) {
        if let icon = app.icon {
          Image(nsImage: icon)
            .resizable()
            .interpolation(.high)
            .frame(width: 20, height: 20)
            .cornerRadius(4)
        } else {
          Image(systemName: "app.fill")
            .font(.system(size: 16))
            .foregroundColor(.white.opacity(0.5))
            .frame(width: 20, height: 20)
        }

        Text(app.name)
          .font(.system(size: 12))
          .foregroundColor(.white.opacity(0.92))
          .lineLimit(1)
          .truncationMode(.tail)

        Spacer(minLength: 6)

        if isHovered {
          HStack(spacing: 6) {
            Button(action: {
              let force = NSEvent.modifierFlags.contains(.option)
              metricsService.terminateApp(app, force: force)
            }) {
              Text("关闭")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundColor(Color(red: 0.36, green: 0.74, blue: 1.0))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 5).fill(Color(red: 0.25, green: 0.55, blue: 0.95).opacity(0.18)))
            }
            .buttonStyle(.plain)

            Image(systemName: "info.circle")
              .font(.system(size: 12.5))
              .foregroundColor(Color(red: 0.36, green: 0.74, blue: 1.0).opacity(0.9))
              .onHover { hovering in
                hoveredInfoAppID = hovering ? app.id : nil
              }
              .popover(
                isPresented: Binding(
                  get: { hoveredInfoAppID == app.id },
                  set: { if !$0 && hoveredInfoAppID == app.id { hoveredInfoAppID = nil } }
                ),
                arrowEdge: .top
              ) {
                Text("关闭将直接退出程序，请先保存重要数据\n（按住 ⌥Option 点击可强制终止）")
                  .font(.system(size: 11))
                  .foregroundColor(.white)
                  .padding(.horizontal, 10)
                  .padding(.vertical, 7)
                  .background(Color(white: 0.14))
              }
          }
        } else {
          Text(SystemMetricsPolicy.formatBytes(app.memoryBytes))
            .font(.system(size: 11.5).monospacedDigit())
            .foregroundColor(.white.opacity(0.75))
        }
      }
      .padding(.horizontal, 8)
      .padding(.vertical, 5.5)
    }
    .frame(height: 32)
    .contentShape(Rectangle())
    .onHover { hovering in
      if hovering {
        hoveredAppID = app.id
      } else if hoveredAppID == app.id {
        hoveredAppID = nil
        if hoveredInfoAppID == app.id {
          hoveredInfoAppID = nil
        }
      }
    }
    .contextMenu {
      Button("关闭「\(app.name)」") {
        metricsService.terminateApp(app, force: false)
      }
      Button("强制结束「\(app.name)」") {
        metricsService.terminateApp(app, force: true)
      }
      Divider()
      Button("在访达中显示") {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: app.appBundlePath)])
      }
    }
  }

  // MARK: - 3. 工具入口（卸载软件 + 磁盘分析）

  private var toolsEntryCard: some View {
    GlassCard {
      VStack(spacing: 0) {
        Button(action: {
          AppUninstallerWindowController.shared.show()
        }) {
          HStack(spacing: 10) {
            Image(systemName: "trash.square.fill")
              .font(.system(size: 17))
              .foregroundColor(Color(red: 1.0, green: 0.45, blue: 0.42))
              .frame(width: 26, height: 26)
              .background(RoundedRectangle(cornerRadius: 7).fill(Color.white.opacity(0.08)))

            VStack(alignment: .leading, spacing: 1) {
              Text("卸载软件")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundColor(.white)
              Text("扫描关联文件夹，支持勾选、全选与彻底删除")
                .font(.system(size: 10))
                .foregroundColor(.white.opacity(0.55))
            }

            Spacer()

            Image(systemName: "chevron.right")
              .font(.system(size: 11, weight: .semibold))
              .foregroundColor(.white.opacity(0.45))
          }
          .padding(.horizontal, 12)
          .padding(.vertical, 9)
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)

        Divider()
          .background(Color.white.opacity(0.08))
          .padding(.horizontal, 12)

        Button(action: {
          DiskAnalyzerWindowController.shared.show()
        }) {
          HStack(spacing: 10) {
            Image(systemName: "internaldrive.fill")
              .font(.system(size: 15))
              .foregroundColor(Color(red: 0.36, green: 0.78, blue: 1.0))
              .frame(width: 26, height: 26)
              .background(RoundedRectangle(cornerRadius: 7).fill(Color.white.opacity(0.08)))

            VStack(alignment: .leading, spacing: 1) {
              Text("磁盘分析")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundColor(.white)
              Text("可视化扫描硬盘空间，定位占用最大的文件夹")
                .font(.system(size: 10))
                .foregroundColor(.white.opacity(0.55))
            }

            Spacer()

            Image(systemName: "chevron.right")
              .font(.system(size: 11, weight: .semibold))
              .foregroundColor(.white.opacity(0.45))
          }
          .padding(.horizontal, 12)
          .padding(.vertical, 9)
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
      }
    }
  }
}
