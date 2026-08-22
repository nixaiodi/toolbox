// Copyright 2026 Toolbox. All rights reserved.
//
// ClipboardMonitor.swift
// 剪切板变化监听（F1 能耗核心）
//
// 平台事实（25 个开源项目调研结论，见 开源剪贴板项目调研/技术方案与能耗评估报告.md）：
// macOS 公开 API 没有剪贴板变更回调，轮询 NSPasteboard.changeCount 是唯一方案
// （Maccy 0.5s / Clipy 500ms / CopyQ 500ms+5s tolerance / tinycast 0.5s+tolerance 0.1）。
//
// 本模块的节能设计（李工红线：能耗最优）：
// - 全模块唯一 Timer；功能关闭即 invalidate 归零（无任何残留）
// - 动态间隔：面板打开 0.3s → 常态 0.5s → 面板关闭且闲置 10 分钟后放宽 2s
// - timer.tolerance = 间隔 × 0.5，允许系统合并唤醒
// - 轮询回调 O(1)：changeCount 未变化立即返回，不触碰剪贴板内容
// - 清理/裁剪不另开定时器：搭轮询节拍车（约每分钟一次廉价检查）
// - 睡眠/用户切换停表，唤醒后重新基线（防误读）

import AppKit

/// 剪切板变化监听器
final class ClipboardMonitor {

  // MARK: - 回调

  /// 捕获到新条目（主队列回调）
  var onNewItem: ((ClipboardItem) -> Void)?

  // MARK: - 间隔常量（秒）

  /// 常态间隔（与 Maccy/tinycast/CopyQ 一致）
  private static let baseInterval: TimeInterval = 0.5
  /// 面板打开时的活跃间隔
  private static let activeInterval: TimeInterval = 0.3
  /// 闲置放宽间隔（面板关闭 + 连续无变化超过 idleThreshold）
  private static let idleInterval: TimeInterval = 2.0
  /// 进入闲置状态的阈值（秒）
  private static let idleThreshold: TimeInterval = 600
  /// tolerance 占间隔的比例（tinycast 0.1/0.5=0.2，CopyQ 更激进；取 0.5 兼顾响应）
  private static let toleranceRatio: Double = 0.5

  // MARK: - Private Properties

  private let pasteboard = NSPasteboard.general
  private let store: ClipboardStore
  private let settingsService: SettingsService

  private var timer: Timer?
  private var lastChangeCount: Int = 0
  private var lastHash: String?
  private var lastChangeAt: Date = Date()
  private var isPanelVisible = false
  private(set) var isRunning = false

  /// 清理节拍计数：每 tick+1，攒够约 60 秒才做一次廉价保留期检查
  private var housekeepingTickCounter = 0

  // MARK: - Initialization

  init(store: ClipboardStore, settingsService: SettingsService) {
    self.store = store
    self.settingsService = settingsService
    lastChangeCount = pasteboard.changeCount
  }

  // MARK: - 启停（功能开关 / 睡眠唤醒的唯一入口）

  func start() {
    guard !isRunning else { return }
    isRunning = true
    lastChangeCount = pasteboard.changeCount
    scheduleTimer()
    Logger.info("剪切板监听启动", module: "Clipboard")
  }

  /// 停止监听并销毁 Timer（功能关闭/睡眠时调用，能耗归零路径）
  func stop() {
    timer?.invalidate()
    timer = nil
    isRunning = false
    Logger.info("剪切板监听停止", module: "Clipboard")
  }

  /// 睡眠时调用：停表
  func suspend() {
    stop()
  }

  /// 唤醒时调用：重新基线后重启（防止休眠期间的外部复制被当成新事件或漏掉基线）
  func resume() {
    start()
  }

  /// 面板可见性变化（影响捕获间隔）
  func setPanelVisible(_ visible: Bool) {
    guard isPanelVisible != visible else { return }
    isPanelVisible = visible
    if isRunning {
      scheduleTimer()
    }
  }

  // MARK: - Timer 管理

  /// 按当前状态选择间隔并重建 Timer（仅在状态切换时重建，非每拍重建）
  private func scheduleTimer() {
    timer?.invalidate()

    let interval: TimeInterval
    if isPanelVisible {
      interval = Self.activeInterval
    } else if Date().timeIntervalSince(lastChangeAt) > Self.idleThreshold {
      interval = Self.idleInterval
    } else {
      interval = Self.baseInterval
    }

    let newTimer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
      self?.poll()
    }
    // 容差合并唤醒：节能关键（tinycast 0.1/0.5s、CopyQ 5s 同理）
    newTimer.tolerance = interval * Self.toleranceRatio
    RunLoop.main.add(newTimer, forMode: .common)
    timer = newTimer
  }

  // MARK: - 轮询

  private func poll() {
    let count = pasteboard.changeCount
    guard count != lastChangeCount else {
      runHousekeepingIfNeeded()
      return
    }
    lastChangeCount = count
    lastChangeAt = Date()

    // 闲置放宽状态下恢复活跃间隔
    if !isPanelVisible, timer?.timeInterval != Self.baseInterval {
      scheduleTimer()
    }

    captureCurrentPasteboard()
    runHousekeepingIfNeeded()
  }

  // MARK: - 捕获

  private func captureCurrentPasteboard() {
    let types = Set(pasteboard.types ?? [])

    // 防自捕获：自己写回的内容带内部标记，跳过
    if types.contains(NSPasteboard.PasteboardType(ClipboardConstants.internalMarkerType)) { return }

    // 敏感内容忽略（密码管理器打标 / 瞬态 / 自动生成），零权限成本
    if !types.isDisjoint(with: ClipboardConstants.ignoredTypeSet) { return }

    let sourceApp = NSWorkspace.shared.frontmostApplication?.bundleIdentifier

    // 图片优先（png/tiff；绝不读取 promised 类型——读取会永久挂起）
    if let imageType = pasteboard.availableType(from: [.png, .tiff]) {
      if let data = pasteboard.data(forType: imageType) {
        captureImage(data, sourceApp: sourceApp)
        return
      }
    }

    // 文本 / 链接
    if let text = pasteboard.string(forType: .string) {
      let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { return }
      guard trimmed.utf8.count <= ClipboardConstants.maxTextBytes else {
        Logger.debug("超长文本跳过入库 (\(trimmed.utf8.count) 字节)", module: "Clipboard")
        return
      }

      let category: ClipboardItem.Category = Self.isLink(trimmed) ? .link : .text
      let hash = ClipboardHashing.sha256Hex(Data(trimmed.utf8))
      guard hash != lastHash else { return }
      lastHash = hash

      let preview = String(trimmed.prefix(ClipboardConstants.previewLimit))
      store.insert(
        category: category,
        contentHash: hash,
        preview: preview,
        fullText: trimmed,
        imagePath: nil,
        byteSize: trimmed.utf8.count,
        sourceApp: sourceApp
      ) { [weak self] item in
        if let item, let self {
          self.onNewItem?(item)
        }
      }
    }
  }

  /// 图片捕获：哈希先行，重活（TIFF→PNG 转码）全部离开轮询路径（学 tinycast）
  private func captureImage(_ data: Data, sourceApp: String?) {
    guard data.count <= ClipboardConstants.maxImageBytes else {
      Logger.debug("超大图片跳过入库 (\(data.count) 字节)", module: "Clipboard")
      return
    }

    DispatchQueue.global(qos: .utility).async { [weak self] in
      guard let self else { return }
      let pngData = Self.normalizeToPNG(data)
      guard let pngData, !pngData.isEmpty else { return }

      let hash = ClipboardHashing.sha256Hex(pngData)
      DispatchQueue.main.async {
        guard hash != self.lastHash else { return }
        self.lastHash = hash
      }

      guard let path = self.store.saveImage(pngData, hash: hash) else { return }
      self.store.insert(
        category: .image,
        contentHash: hash,
        preview: "图片 \(pngData.count) 字节",
        fullText: nil,
        imagePath: path,
        byteSize: pngData.count,
        sourceApp: sourceApp
      ) { [weak self] item in
        if let item, let self {
          DispatchQueue.main.async {
            self.onNewItem?(item)
          }
        }
      }
    }
  }

  /// TIFF 统一转 PNG（已是 PNG 则原样返回）；转码在后台队列执行
  private static func normalizeToPNG(_ data: Data) -> Data? {
    if data.prefix(8) == Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) {
      return data
    }
    guard let rep = NSBitmapImageRep(data: data) else { return nil }
    return rep.representation(using: .png, properties: [:])
  }

  /// 链接判定：单行、可解析、http/https 协议
  static func isLink(_ text: String) -> Bool {
    guard !text.contains("\n"), !text.contains(" "), text.count <= 2048 else { return false }
    guard let url = URL(string: text), let scheme = url.scheme?.lowercased() else { return false }
    return scheme == "http" || scheme == "https"
  }

  // MARK: - 节拍车清理（无独立定时器）

  /// 约 60 秒触发一次保留期检查；tick 频率随轮询间隔自然放缓，空闲时清理也变懒
  private func runHousekeepingIfNeeded() {
    housekeepingTickCounter += 1
    let ticksPerMinute = Int(max(60.0 / (timer?.timeInterval ?? Self.baseInterval), 1.0))
    guard housekeepingTickCounter >= ticksPerMinute else { return }
    housekeepingTickCounter = 0
    store.enforceRetention(
      retentionDays: settingsService.clipboardRetentionDays,
      maxItems: settingsService.clipboardMaxItems
    )
  }
}
