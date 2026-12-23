// Copyright 2026 Toolbox. All rights reserved.
//
// StatusBarMetricsController.swift
// 工具箱菜单栏统一内容渲染器（单 NSStatusItem 合一 + 渲染签名去重 + 静态字体缓存）：
// - 未勾选任何监控项（或已暂停）时：显示工具箱原 ⌘ 方形 Logo
// - 勾选 1 项或多项监控时：隐藏原 Logo，直接显示所选指标，多项之间用「｜」分隔
// - 仅当本功能手动关闭/断开外接显示器时：在最右侧用「｜」追加「方案 A：经典斜杠」显示器断开图标

import AppKit
import Combine
import Foundation

/// 菜单栏统一渲染器（不再创建第二个 NSStatusItem，只输出高清模板图交由 MenuBarController 持有）
final class StatusBarMetricsController: NSObject {

  private let metricsService: SystemMetricsService
  private let settingsService: SettingsService
  private var cancellables = Set<AnyCancellable>()
  private var lastRenderedKey: String?

  /// 静态缓存字体、段落样式、默认图标与断开图标，消除重复对象分配
  private static let primaryColor = NSColor.black
  private static let secondaryColor = NSColor.black.withAlphaComponent(0.92)
  private static let dividerColor = NSColor.black.withAlphaComponent(0.34)

  private static let metricTopAttrs: [NSAttributedString.Key: Any] = {
    let style = NSMutableParagraphStyle()
    style.alignment = .center
    return [
      .font: NSFont.monospacedDigitSystemFont(ofSize: 10.2, weight: .semibold),
      .foregroundColor: primaryColor,
      .paragraphStyle: style,
    ]
  }()

  private static let metricBottomAttrs: [NSAttributedString.Key: Any] = {
    let style = NSMutableParagraphStyle()
    style.alignment = .center
    return [
      .font: NSFont.systemFont(ofSize: 7.0, weight: .semibold),
      .foregroundColor: secondaryColor,
      .paragraphStyle: style,
    ]
  }()

  private static let speedNumAttrs: [NSAttributedString.Key: Any] = {
    let style = NSMutableParagraphStyle()
    style.alignment = .right
    return [
      .font: NSFont.monospacedDigitSystemFont(ofSize: 9.2, weight: .semibold),
      .foregroundColor: primaryColor,
      .paragraphStyle: style,
    ]
  }()

  private static let speedUnitAttrs: [NSAttributedString.Key: Any] = [
    .font: NSFont.systemFont(ofSize: 7.0, weight: .medium),
    .foregroundColor: secondaryColor,
  ]

  private static let cachedDefaultLogo: NSImage = {
    let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
      guard let symbol = NSImage(systemSymbolName: "command.square", accessibilityDescription: "工具箱")?
        .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 16, weight: .regular)) else {
        return false
      }
      symbol.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1.0)
      return true
    }
    image.isTemplate = true
    return image
  }()

  /// 方案 A：经典斜杠显示器断开图标（静态缓存，只绘制一次）
  private static let cachedDisconnectedIcon: NSImage = {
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

      subCtx.cgContext.setBlendMode(.clear)
      let gap = NSBezierPath()
      gap.lineWidth = 3.1
      gap.lineCapStyle = .round
      gap.move(to: NSPoint(x: 2.3, y: 16.2))
      gap.line(to: NSPoint(x: 15.7, y: 3.2))
      gap.stroke()
      subCtx.cgContext.setBlendMode(.normal)

      color.setStroke()
      let slash = NSBezierPath()
      slash.lineWidth = 1.45
      slash.lineCapStyle = .round
      slash.move(to: NSPoint(x: 2.7, y: 15.8))
      slash.line(to: NSPoint(x: 15.3, y: 3.6))
      slash.stroke()
      return true
    }
    icon.isTemplate = true
    return icon
  }()

  /// 当渲染图像或长度变化时回调（主线程）
  var onImageUpdated: ((NSImage, CGFloat) -> Void)?

  init(metricsService: SystemMetricsService, settingsService: SettingsService) {
    self.metricsService = metricsService
    self.settingsService = settingsService
    super.init()
    bindObservers()
  }

  /// 生成用于去重判定的网速展示键（与渲染口径完全一致）
  static func speedDisplayKey(upload: Double, download: Double) -> String {
    let up = splitSpeed(upload)
    let down = splitSpeed(download)
    return "\(up.value)\(up.unit)/\(down.value)\(down.unit)"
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

    settingsService.$showMonitorTemperature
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

    // 仅订阅合并后的单流回调，告别 CombineLatest4 逐属性 4 连重绘
    metricsService.onStatusBarMetricsUpdated = { [weak self] in
      self?.refreshDisplay()
    }

    refreshDisplay()
  }

  func refreshDisplay() {
    let metricSegments = activeMetricSegments()
    let showDisplayDisconnected = ExternalDisplaySleepController.shared.isSleeping

    // 渲染内容签名去重：文字与状态完全没变时直接跳过，0 绘图、0 WindowServer 合成
    let key = makeRenderKey(segments: metricSegments, disconnected: showDisplayDisconnected)
    guard key != lastRenderedKey else { return }
    lastRenderedKey = key

    if metricSegments.isEmpty && !showDisplayDisconnected {
      onImageUpdated?(Self.cachedDefaultLogo, NSStatusItem.squareLength)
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
    metricsService.onStatusBarMetricsUpdated = nil
    lastRenderedKey = nil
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
      case .metric(let seg):
        if seg.isSpeed { return 51 }
        return seg.bottom == "TEMP" ? 36 : 33
      }
    }
  }

  private func makeRenderKey(segments: [MetricSegment], disconnected: Bool) -> String {
    if segments.isEmpty {
      return disconnected ? "logo|d:1" : "logo|d:0"
    }
    let body = segments.map { seg in
      seg.isSpeed ? "s:\(seg.top)\(seg.topUnit)/\(seg.bottom)\(seg.bottomUnit)" : "\(seg.bottom):\(seg.top)"
    }.joined(separator: "|")
    return "\(body)|d:\(disconnected ? 1 : 0)"
  }

  static func splitSpeed(_ bytesPerSec: Double) -> (value: String, unit: String) {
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
        top: "\(metricsService.latestMemory.roundedPercent)%",
        bottom: "MEM",
        topUnit: "",
        bottomUnit: "",
        isSpeed: false
      ))
    }
    if settingsService.showMonitorCPU {
      segments.append(MetricSegment(
        top: "\(Int(metricsService.latestCPUPercent.rounded()))%",
        bottom: "CPU",
        topUnit: "",
        bottomUnit: "",
        isSpeed: false
      ))
    }
    if settingsService.showMonitorDisk {
      segments.append(MetricSegment(
        top: "\(metricsService.latestDisk.roundedPercent)%",
        bottom: "SSD",
        topUnit: "",
        bottomUnit: "",
        isSpeed: false
      ))
    }
    if settingsService.showMonitorNetSpeed {
      let up = Self.splitSpeed(metricsService.latestNetSpeed.uploadBytesPerSec)
      let down = Self.splitSpeed(metricsService.latestNetSpeed.downloadBytesPerSec)
      segments.append(MetricSegment(
        top: up.value,
        bottom: down.value,
        topUnit: up.unit,
        bottomUnit: down.unit,
        isSpeed: true
      ))
    }
    if settingsService.showMonitorTemperature && SystemTemperatureReader.isAvailable {
      let tempText = metricsService.latestTemperatureCelsius.map { "\(Int($0.rounded()))°C" } ?? "--°C"
      segments.append(MetricSegment(
        top: tempText,
        bottom: "TEMP",
        topUnit: "",
        bottomUnit: "",
        isSpeed: false
      ))
    }
    return segments
  }

  // MARK: - Vector Template Drawing

  private func renderCombinedImage(slots: [RenderSlot]) -> NSImage {
    let barHeight: CGFloat = 22
    let separatorGap: CGFloat = 9
    let contentWidth = slots.reduce(CGFloat(0)) { $0 + $1.width }
    let totalWidth = contentWidth + CGFloat(max(0, slots.count - 1)) * separatorGap + 4

    let image = NSImage(size: NSSize(width: totalWidth, height: barHeight), flipped: false) { _ in
      var x: CGFloat = 2
      for (index, slot) in slots.enumerated() {
        let w = slot.width
        switch slot {
        case .defaultLogo:
          Self.cachedDefaultLogo.draw(in: NSRect(x: x, y: (barHeight - 18) / 2, width: 18, height: 18))

        case .displayDisconnected:
          Self.cachedDisconnectedIcon.draw(in: NSRect(x: x, y: (barHeight - 18) / 2, width: 18, height: 18))

        case .metric(let seg):
          if seg.isSpeed {
            self.drawArrowUp(at: NSPoint(x: x + 0.5, y: 12.6), color: Self.primaryColor)
            self.drawArrowDown(at: NSPoint(x: x + 0.5, y: 2.9), color: Self.primaryColor)

            let numWidth: CGFloat = 23
            let unitX: CGFloat = x + 6.5 + numWidth + 1.5
            let unitWidth: CGFloat = 19.5

            (seg.top as NSString).draw(
              in: NSRect(x: x + 6.5, y: 10.6, width: numWidth, height: 11),
              withAttributes: Self.speedNumAttrs
            )
            (seg.topUnit as NSString).draw(
              in: NSRect(x: unitX, y: 10.6, width: unitWidth, height: 9.8),
              withAttributes: Self.speedUnitAttrs
            )

            (seg.bottom as NSString).draw(
              in: NSRect(x: x + 6.5, y: 0.9, width: numWidth, height: 11),
              withAttributes: Self.speedNumAttrs
            )
            (seg.bottomUnit as NSString).draw(
              in: NSRect(x: unitX, y: 0.9, width: unitWidth, height: 9.8),
              withAttributes: Self.speedUnitAttrs
            )
          } else {
            (seg.top as NSString).draw(
              in: NSRect(x: x, y: 9.5, width: w, height: 12),
              withAttributes: Self.metricTopAttrs
            )
            (seg.bottom as NSString).draw(
              in: NSRect(x: x, y: 0.8, width: w, height: 9),
              withAttributes: Self.metricBottomAttrs
            )
          }
        }

        x += w
        if index < slots.count - 1 {
          let divRect = NSRect(x: x + separatorGap / 2 - 0.45, y: 4.5, width: 0.9, height: 13)
          Self.dividerColor.setFill()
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
}
