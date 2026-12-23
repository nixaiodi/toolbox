// Copyright 2026 Toolbox. All rights reserved.
//
// StatusBarMetricsController.swift
// 状态栏紧凑监控指标展示控制器（模板图等宽双行，适配深浅色菜单栏）

import AppKit
import Combine
import Foundation

/// 管理菜单栏上的独立监控读数项；当全部监控开关关闭或暂停时彻底隐藏（主线程访问）
final class StatusBarMetricsController: NSObject {

  private var statusItem: NSStatusItem?
  private let metricsService: SystemMetricsService
  private let settingsService: SettingsService
  private var cancellables = Set<AnyCancellable>()
  var onClicked: (() -> Void)?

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

  func tearDown() {
    cancellables.removeAll()
    removeStatusItem()
  }

  private func removeStatusItem() {
    if let item = statusItem {
      NSStatusBar.system.removeStatusItem(item)
      statusItem = nil
    }
  }

  private struct MetricSegment {
    let top: String
    let bottom: String
    let isSpeed: Bool
  }

  private func activeSegments() -> [MetricSegment] {
    guard !settingsService.isPaused else { return [] }
    var segments: [MetricSegment] = []
    if settingsService.showMonitorMemory {
      segments.append(MetricSegment(
        top: "\(metricsService.memory.roundedPercent)%",
        bottom: "MEM",
        isSpeed: false
      ))
    }
    if settingsService.showMonitorCPU {
      segments.append(MetricSegment(
        top: "\(Int(metricsService.cpuPercent.rounded()))%",
        bottom: "CPU",
        isSpeed: false
      ))
    }
    if settingsService.showMonitorDisk {
      segments.append(MetricSegment(
        top: "\(metricsService.disk.roundedPercent)%",
        bottom: "SSD",
        isSpeed: false
      ))
    }
    if settingsService.showMonitorNetSpeed {
      segments.append(MetricSegment(
        top: "↑\(SystemMetricsPolicy.formatCompactSpeed(metricsService.netSpeed.uploadBytesPerSec))",
        bottom: "↓\(SystemMetricsPolicy.formatCompactSpeed(metricsService.netSpeed.downloadBytesPerSec))",
        isSpeed: true
      ))
    }
    return segments
  }

  private func refreshDisplay() {
    let segments = activeSegments()
    guard !segments.isEmpty else {
      removeStatusItem()
      return
    }

    let item: NSStatusItem
    if let existing = statusItem {
      item = existing
    } else {
      item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
      if let button = item.button {
        button.action = #selector(handleClick)
        button.target = self
        button.imagePosition = .imageOnly
        button.toolTip = "点击打开工具箱系统监控"
      }
      statusItem = item
    }

    let image = renderImage(segments: segments)
    item.button?.image = image
    item.length = image.size.width + 6
  }

  @objc private func handleClick() {
    onClicked?()
  }

  /// 将各指标渲染为 22pt 高的等宽双行模板图（深浅色菜单栏自动变色）
  private func renderImage(segments: [MetricSegment]) -> NSImage {
    let barHeight: CGFloat = 22
    let separatorGap: CGFloat = 9
    let segWidths: [CGFloat] = segments.map { $0.isSpeed ? 52 : 31 }
    let totalWidth = segWidths.reduce(0, +) + CGFloat(max(0, segments.count - 1)) * separatorGap + 4

    let image = NSImage(size: NSSize(width: totalWidth, height: barHeight), flipped: false) { _ in
      let topColor = NSColor.black
      let bottomColor = NSColor.black.withAlphaComponent(0.75)
      let dividerColor = NSColor.black.withAlphaComponent(0.28)

      let metricTopFont = NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .semibold)
      let metricBottomFont = NSFont.systemFont(ofSize: 6.5, weight: .medium)
      let speedFont = NSFont.monospacedDigitSystemFont(ofSize: 8.2, weight: .medium)

      let centerStyle = NSMutableParagraphStyle()
      centerStyle.alignment = .center

      let rightStyle = NSMutableParagraphStyle()
      rightStyle.alignment = .right

      var x: CGFloat = 2
      for (index, seg) in segments.enumerated() {
        let w = segWidths[index]
        if seg.isSpeed {
          let topAttrs: [NSAttributedString.Key: Any] = [
            .font: speedFont,
            .foregroundColor: topColor,
            .paragraphStyle: rightStyle,
          ]
          let bottomAttrs: [NSAttributedString.Key: Any] = [
            .font: speedFont,
            .foregroundColor: bottomColor,
            .paragraphStyle: rightStyle,
          ]
          (seg.top as NSString).draw(
            in: NSRect(x: x, y: 10.5, width: w, height: 10.5),
            withAttributes: topAttrs
          )
          (seg.bottom as NSString).draw(
            in: NSRect(x: x, y: 1.5, width: w, height: 10.5),
            withAttributes: bottomAttrs
          )
        } else {
          let topAttrs: [NSAttributedString.Key: Any] = [
            .font: metricTopFont,
            .foregroundColor: topColor,
            .paragraphStyle: centerStyle,
          ]
          let bottomAttrs: [NSAttributedString.Key: Any] = [
            .font: metricBottomFont,
            .foregroundColor: bottomColor,
            .paragraphStyle: centerStyle,
          ]
          (seg.top as NSString).draw(
            in: NSRect(x: x, y: 9.5, width: w, height: 11.5),
            withAttributes: topAttrs
          )
          (seg.bottom as NSString).draw(
            in: NSRect(x: x, y: 1.5, width: w, height: 8.5),
            withAttributes: bottomAttrs
          )
        }

        x += w
        if index < segments.count - 1 {
          let divRect = NSRect(x: x + separatorGap / 2 - 0.35, y: 4.5, width: 0.7, height: 13)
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
}
