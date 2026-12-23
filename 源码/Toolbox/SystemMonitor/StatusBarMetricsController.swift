// Copyright 2026 Toolbox. All rights reserved.
//
// StatusBarMetricsController.swift
// 工具箱菜单栏统一内容渲染器（单 NSStatusItem 合一）：
// - 未勾选任何监控项（或已暂停）时：显示工具箱原 ⌘ 方形 Logo
// - 勾选 1 项或多项监控时：隐藏原 Logo，直接显示所选指标，多项之间用「｜」分隔
// - 仅当本功能手动关闭/断开外接显示器时：在最右侧用「｜」追加「方案 A：经典斜杠」显示器断开图标
//   （正常物理拔掉拓展坞时 ExternalDisplaySleepController.isSleeping 为 false，不显示）

import AppKit
import Combine
import Foundation

/// 菜单栏统一渲染器（不再创建第二个 NSStatusItem，只输出高清模板图交由 MenuBarController 持有）
final class StatusBarMetricsController: NSObject {

  private let metricsService: SystemMetricsService
  private let settingsService: SettingsService
  private var cancellables = Set<AnyCancellable>()

  /// 当渲染图像或长度变化时回调（主线程）
  var onImageUpdated: ((NSImage, CGFloat) -> Void)?

  init(metricsService: SystemMetricsService, settingsService: SettingsService) {
    self.metricsService = metricsService
    self.settingsService = settingsService
    super.init()
    bindObservers()
  }

  private func bindObservers() {
    Publishers.CombineLatest4(
      settingsService.$showMonitorMemory,
      settingsService.$showMonitorCPU,
      settingsService.$showMonitorDisk,
      settingsService.$showMonitorNetSpeed
    )
    .receive(on: DispatchQueue.main)
    .sink { [weak self] _ in self?.refreshDisplay() }
    .store(in: &cancellables)

    settingsService.$isPaused
      .receive(on: DispatchQueue.main)
      .sink { [weak self] _ in self?.refreshDisplay() }
      .store(in: &cancellables)

    ExternalDisplaySleepController.shared.$sleepingMode
      .receive(on: DispatchQueue.main)
      .sink { [weak self] _ in self?.refreshDisplay() }
      .store(in: &cancellables)

    Publishers.CombineLatest4(
      metricsService.$memory,
      metricsService.$cpuPercent,
      metricsService.$disk,
      metricsService.$netSpeed
    )
    .receive(on: DispatchQueue.main)
    .sink { [weak self] _ in self?.refreshDisplay() }
    .store(in: &cancellables)

    refreshDisplay()
  }

  func refreshDisplay() {
    let metricSegments = activeMetricSegments()
    let showDisplayDisconnected = ExternalDisplaySleepController.shared.isSleeping

    // 既没开监控也没手动关外接屏：保持 22×22 恒定尺寸，与旧版完全一致（防止副屏 22pt 菜单栏裁切）
    if metricSegments.isEmpty && !showDisplayDisconnected {
      let logoImage = makeDefaultLogoImage()
      onImageUpdated?(logoImage, NSStatusItem.squareLength)
      return
    }

    var slots: [RenderSlot] = []
    if metricSegments.isEmpty {
      slots.append(.defaultLogo)
    } else {
      for seg in metricSegments {
        slots.append(.metric(seg))
      }
    }
    if showDisplayDisconnected {
      slots.append(.displayDisconnected)
    }

    let combined = renderCombinedImage(slots: slots)
    onImageUpdated?(combined, combined.size.width + 6)
  }

  func tearDown() {
    cancellables.removeAll()
  }

  // MARK: - Slot Model

  private struct MetricSegment {
    let top: String
    let bottom: String
    let topUnit: String
    let bottomUnit: String
    let isSpeed: Bool
  }

  private enum RenderSlot {
    case defaultLogo
    case metric(MetricSegment)
    case displayDisconnected

    var width: CGFloat {
      switch self {
      case .defaultLogo: return 18
      case .displayDisconnected: return 18
      case .metric(let seg): return seg.isSpeed ? 51 : 33
      }
    }
  }

  private func splitSpeed(_ bytesPerSec: Double) -> (value: String, unit: String) {
    let safe = max(0, bytesPerSec)
    let kb = 1024.0
    let mb = kb * 1024.0
    let gb = mb * 1024.0
    if safe >= gb {
      let g = safe / gb
      return (g >= 10 ? String(format: "%.0f", g) : String(format: "%.1f", g), "GB/s")
    } else if safe >= mb {
      let m = safe / mb
      return (m >= 10 ? String(format: "%.0f", m) : String(format: "%.1f", m), "MB/s")
    } else {
      let k = safe / kb
      if k < 0.1 { return ("0", "KB/s") }
      return (k >= 10 ? String(format: "%.0f", k) : String(format: "%.1f", k), "KB/s")
    }
  }

  private func activeMetricSegments() -> [MetricSegment] {
    guard !settingsService.isPaused else { return [] }
    var segments: [MetricSegment] = []
    if settingsService.showMonitorMemory {
      segments.append(MetricSegment(
        top: "\(metricsService.memory.roundedPercent)%",
        bottom: "MEM",
        topUnit: "",
        bottomUnit: "",
        isSpeed: false
      ))
    }
    if settingsService.showMonitorCPU {
      segments.append(MetricSegment(
        top: "\(Int(metricsService.cpuPercent.rounded()))%",
        bottom: "CPU",
        topUnit: "",
        bottomUnit: "",
        isSpeed: false
      ))
    }
    if settingsService.showMonitorDisk {
      segments.append(MetricSegment(
        top: "\(metricsService.disk.roundedPercent)%",
        bottom: "SSD",
        topUnit: "",
        bottomUnit: "",
        isSpeed: false
      ))
    }
    if settingsService.showMonitorNetSpeed {
      let up = splitSpeed(metricsService.netSpeed.uploadBytesPerSec)
      let down = splitSpeed(metricsService.netSpeed.downloadBytesPerSec)
      segments.append(MetricSegment(
        top: up.value,
        bottom: down.value,
        topUnit: up.unit,
        bottomUnit: down.unit,
        isSpeed: true
      ))
    }
    return segments
  }

  // MARK: - Vector Template Drawing

  /// 默认 18×18 工具箱 Logo 模板图
  private func makeDefaultLogoImage() -> NSImage {
    let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
      self.drawCommandSquareLogo(in: rect)
      return true
    }
    image.isTemplate = true
    return image
  }

  /// 将全部激活分段渲染为 22pt 高的高清模板图，中间用清晰「｜」竖线分隔
  private func renderCombinedImage(slots: [RenderSlot]) -> NSImage {
    let barHeight: CGFloat = 22
    let separatorGap: CGFloat = 9
    let contentWidth = slots.reduce(CGFloat(0)) { $0 + $1.width }
    let totalWidth = contentWidth + CGFloat(max(0, slots.count - 1)) * separatorGap + 4

    let image = NSImage(size: NSSize(width: totalWidth, height: barHeight), flipped: false) { _ in
      let primaryColor = NSColor.black
      let secondaryColor = NSColor.black.withAlphaComponent(0.92)
      let dividerColor = NSColor.black.withAlphaComponent(0.34)

      let metricTopFont = NSFont.monospacedDigitSystemFont(ofSize: 10.2, weight: .semibold)
      let metricBottomFont = NSFont.systemFont(ofSize: 7.0, weight: .semibold)
      let speedNumFont = NSFont.monospacedDigitSystemFont(ofSize: 9.2, weight: .semibold)
      let speedUnitFont = NSFont.systemFont(ofSize: 7.0, weight: .medium)

      let centerStyle = NSMutableParagraphStyle()
      centerStyle.alignment = .center

      let rightStyle = NSMutableParagraphStyle()
      rightStyle.alignment = .right

      var x: CGFloat = 2
      for (index, slot) in slots.enumerated() {
        let w = slot.width
        switch slot {
        case .defaultLogo:
          self.drawCommandSquareLogo(in: NSRect(x: x, y: (barHeight - 18) / 2, width: 18, height: 18))

        case .displayDisconnected:
          self.drawDisconnectedDisplaySlashIcon(in: NSRect(x: x, y: (barHeight - 18) / 2, width: 18, height: 18))

        case .metric(let seg):
          if seg.isSpeed {
            // 纯矢量细箭头（垂直严格对齐、饱满不发灰）
            self.drawArrowUp(at: NSPoint(x: x + 0.5, y: 12.6), color: primaryColor)
            self.drawArrowDown(at: NSPoint(x: x + 0.5, y: 2.9), color: primaryColor)

            let numAttrs: [NSAttributedString.Key: Any] = [
              .font: speedNumFont,
              .foregroundColor: primaryColor,
              .paragraphStyle: rightStyle,
            ]
            let unitAttrs: [NSAttributedString.Key: Any] = [
              .font: speedUnitFont,
              .foregroundColor: secondaryColor,
            ]
            let numWidth: CGFloat = 23
            let unitX: CGFloat = x + 6.5 + numWidth + 1.5
            let unitWidth: CGFloat = 19.5

            (seg.top as NSString).draw(
              in: NSRect(x: x + 6.5, y: 10.6, width: numWidth, height: 11),
              withAttributes: numAttrs
            )
            (seg.topUnit as NSString).draw(
              in: NSRect(x: unitX, y: 10.6, width: unitWidth, height: 9.8),
              withAttributes: unitAttrs
            )

            (seg.bottom as NSString).draw(
              in: NSRect(x: x + 6.5, y: 0.9, width: numWidth, height: 11),
              withAttributes: numAttrs
            )
            (seg.bottomUnit as NSString).draw(
              in: NSRect(x: unitX, y: 0.9, width: unitWidth, height: 9.8),
              withAttributes: unitAttrs
            )
          } else {
            let topAttrs: [NSAttributedString.Key: Any] = [
              .font: metricTopFont,
              .foregroundColor: primaryColor,
              .paragraphStyle: centerStyle,
            ]
            let bottomAttrs: [NSAttributedString.Key: Any] = [
              .font: metricBottomFont,
              .foregroundColor: secondaryColor,
              .paragraphStyle: centerStyle,
            ]
            (seg.top as NSString).draw(
              in: NSRect(x: x, y: 9.5, width: w, height: 12),
              withAttributes: topAttrs
            )
            (seg.bottom as NSString).draw(
              in: NSRect(x: x, y: 0.8, width: w, height: 9),
              withAttributes: bottomAttrs
            )
          }
        }

        x += w
        if index < slots.count - 1 {
          let divRect = NSRect(x: x + separatorGap / 2 - 0.45, y: 4.5, width: 0.9, height: 13)
          dividerColor.setFill()
          NSBezierPath(rect: divRect).fill()
          x += separatorGap
        }
      }
      return true
    }

    image.isTemplate = true
    return image
  }

  private func drawArrowUp(at origin: NSPoint, color: NSColor) {
    let p = NSBezierPath()
    p.lineWidth = 1.25
    p.lineCapStyle = .round
    p.lineJoinStyle = .round
    p.move(to: NSPoint(x: origin.x + 2.5, y: origin.y + 0.4))
    p.line(to: NSPoint(x: origin.x + 2.5, y: origin.y + 5.8))
    p.move(to: NSPoint(x: origin.x + 0.6, y: origin.y + 3.9))
    p.line(to: NSPoint(x: origin.x + 2.5, y: origin.y + 5.8))
    p.line(to: NSPoint(x: origin.x + 4.4, y: origin.y + 3.9))
    color.setStroke()
    p.stroke()
  }

  private func drawArrowDown(at origin: NSPoint, color: NSColor) {
    let p = NSBezierPath()
    p.lineWidth = 1.25
    p.lineCapStyle = .round
    p.lineJoinStyle = .round
    p.move(to: NSPoint(x: origin.x + 2.5, y: origin.y + 5.8))
    p.line(to: NSPoint(x: origin.x + 2.5, y: origin.y + 0.4))
    p.move(to: NSPoint(x: origin.x + 0.6, y: origin.y + 2.3))
    p.line(to: NSPoint(x: origin.x + 2.5, y: origin.y + 0.4))
    p.line(to: NSPoint(x: origin.x + 4.4, y: origin.y + 2.3))
    color.setStroke()
    p.stroke()
  }

  private func drawCommandSquareLogo(in rect: NSRect) {
    guard let symbol = NSImage(systemSymbolName: "command.square", accessibilityDescription: "工具箱")?
      .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 16, weight: .regular)) else {
      return
    }
    symbol.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1.0)
  }

  /// 方案 A：经典斜杠显示器断开图标（独立 18×18 图层镂空斜缝，保证模板渲染干净利落）
  private func drawDisconnectedDisplaySlashIcon(in rect: NSRect) {
    let icon = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
      guard let subCtx = NSGraphicsContext.current else { return false }
      let color = NSColor.black
      let lw: CGFloat = 1.35

      color.setStroke()
      let screenRect = NSRect(x: 1.5, y: 5.0, width: 15.0, height: 10.2)
      let screenPath = NSBezierPath(roundedRect: screenRect, xRadius: 2.0, yRadius: 2.0)
      screenPath.lineWidth = lw
      screenPath.stroke()

      let stand = NSBezierPath()
      stand.lineWidth = lw
      stand.lineCapStyle = .round
      stand.move(to: NSPoint(x: 9.0, y: 5.0))
      stand.line(to: NSPoint(x: 9.0, y: 2.6))
      stand.move(to: NSPoint(x: 5.6, y: 2.6))
      stand.line(to: NSPoint(x: 12.4, y: 2.6))
      stand.stroke()

      // 镂空斜杠两侧间隙，确保 18pt 下清晰不糊
      subCtx.cgContext.setBlendMode(.clear)
      let gap = NSBezierPath()
      gap.lineWidth = 3.1
      gap.lineCapStyle = .round
      gap.move(to: NSPoint(x: 2.3, y: 16.2))
      gap.line(to: NSPoint(x: 15.7, y: 3.2))
      gap.stroke()
      subCtx.cgContext.setBlendMode(.normal)

      // 45° 利落斜杠
      color.setStroke()
      let slash = NSBezierPath()
      slash.lineWidth = 1.45
      slash.lineCapStyle = .round
      slash.move(to: NSPoint(x: 2.7, y: 15.8))
      slash.line(to: NSPoint(x: 15.3, y: 3.6))
      slash.stroke()
      return true
    }
    icon.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1.0)
  }
}
