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
// - 动态间隔：面板打开 0.3s → 常态 0.5s → 面板关闭且闲置 5 分钟后放宽 4s
// - 事件驱动快路径：⌘C/⌘X 按键（CopyKeyWatcher，挂在统一事件 tap 上）立即触发一次
//   检查并回到活跃间隔——键盘复制零延迟入库，兜底轮询因此可以大幅放缓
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
  /// 闲置放宽间隔（面板关闭 + 连续无变化超过 idleThreshold；⌘C/⌘X 快路径兜底，可放宽）
  private static let idleInterval: TimeInterval = 4.0
  /// 进入闲置状态的阈值（秒）
  private static let idleThreshold: TimeInterval = 300
  /// tolerance 占间隔的比例（tinycast 0.1/0.5=0.2，CopyQ 更激进；取 0.5 兼顾响应）
  private static let toleranceRatio: Double = 0.5

  // MARK: - Private Properties

  private let pasteboard = NSPasteboard.general
  private let store: ClipboardStore
  private let settingsService: SettingsService

  private var timer: Timer?
  private var lastChangeCount: Int = 0
  /// 最近一次入库条目的内容哈希（仅主队列读写）
  private var lastHash: String?
  /// 最近一次入库图片的视觉指纹（拦截 TIFF→PNG 双写等视觉重复；nil 表示非图片或算不出）
  private var lastVisualHash: String?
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

  /// ⌘C/⌘X 按键触发（CopyKeyWatcher）：立即检查一次并回到活跃间隔。
  /// 事件驱动快路径——键盘复制零延迟入库；兜底轮询因此可放宽到 4s。
  func notePossibleCopy() {
    guard isRunning else { return }
    poll()
    if !isPanelVisible, timer != nil,
       timer?.timeInterval != Self.baseInterval, timer?.timeInterval != Self.activeInterval {
      scheduleTimer()   // 闲置档回到活跃档（仅状态切换时重建一次）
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
      // P0-11：闲置降频激活。此前降频判定只存在于 scheduleTimer，而它仅在 poll 到变化时
      // 被调用——持续无变化恰好提前 return，「闲置 10 分钟放宽至 2s」策略从未生效
      // （能耗审计报告·白捡清单 #2）。条件满足时重建一次，落到最宽档后不再重复重建。
      if !isPanelVisible,
         Date().timeIntervalSince(lastChangeAt) > Self.idleThreshold,
         timer?.timeInterval != Self.idleInterval {
        scheduleTimer()
      }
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

    // 防自捕获：自己写回的内容带内部标记，跳过。
    // 这是防回环机制而非内容过滤——只针对本工具箱写回的条目；
    // 用户复制的一切内容（含密码管理器打标 ConcealedType / 瞬态 / 自动生成类型）一律入库
    // （李工 2026-08-24 明确：纯本地软件全量记录，禁止按类型黑名单过滤）。
    if types.contains(NSPasteboard.PasteboardType(ClipboardConstants.internalMarkerType)) { return }

    let sourceApp = NSWorkspace.shared.frontmostApplication?.bundleIdentifier

    // 图片优先（png/tiff；绝不读取 promised 类型——读取会永久挂起）
    if let imageType = pasteboard.availableType(from: [.png, .tiff]) {
      if let data = pasteboard.data(forType: imageType) {
        captureImage(data, sourceApp: sourceApp)
        return
      }
    }

    // 文本 / 链接（任何内容一律入库，无大小上限——李工 2026-08-24 明确）
    if let text = pasteboard.string(forType: .string), !text.isEmpty {
      // Unicode NFC 归一化：同一可见文本的 NFD/NFC 字节形式不同，
      // 不归一会让「看起来一样」的内容以不同哈希重复入库（中文场景高发）。
      // 归一化仅统一编码形式，不删改任何字符；原文按原样记录。
      let normalized = text.precomposedStringWithCanonicalMapping

      let category: ClipboardItem.Category = Self.isLink(normalized) ? .link : .text
      let hash = ClipboardHashing.sha256Hex(Data(normalized.utf8))
      guard hash != lastHash else { return }
      lastHash = hash

      let preview = String(normalized.prefix(ClipboardConstants.previewLimit))
      store.insert(
        category: category,
        contentHash: hash,
        preview: preview,
        fullText: normalized,
        imagePath: nil,
        byteSize: normalized.utf8.count,
        sourceApp: sourceApp
      ) { [weak self] item in
        if let item, let self {
          self.onNewItem?(item)
        }
      }
    }
  }

  /// 图片捕获：后台转码算指纹，回主队列做去重裁决（lastHash 仅在主队列读写，无数据竞争）。
  /// 任何大小一律入库，无字节上限——李工 2026-08-24 明确。
  private func captureImage(_ data: Data, sourceApp: String?) {
    DispatchQueue.global(qos: .utility).async { [weak self] in
      guard let self else { return }
      let pngData = Self.normalizeToPNG(data)
      guard let pngData, !pngData.isEmpty else { return }

      let byteHash = ClipboardHashing.sha256Hex(pngData)
      // 视觉指纹（8×8 灰度均值阈值）：同一张图先写 TIFF 再更新 PNG 的双写场景字节不同，
      // 但视觉相同——用指纹拦截这类「看起来一样」的重复行
      let visualFingerprint = Self.visualFingerprint(pngData)

      DispatchQueue.main.async {
        if byteHash == self.lastHash { return }
        if let fingerprint = visualFingerprint, fingerprint == self.lastVisualHash {
          Logger.debug("图片视觉指纹命中最近条目，跳过重复入库", module: "Clipboard")
          return
        }
        self.lastHash = byteHash
        self.lastVisualHash = visualFingerprint

        guard let path = self.store.saveImage(pngData, hash: byteHash) else { return }
        self.store.insert(
          category: .image,
          contentHash: byteHash,
          preview: "图片 \(pngData.count) 字节",
          fullText: nil,
          imagePath: path,
          byteSize: pngData.count,
          sourceApp: sourceApp
        ) { item in
          // 所有权说明：外层 main.async 闭包已强持有 self（guard let self 的强局部），
          // 此处再标 weak 属冗余且与外层隐式强捕获冲突（SDK 26.5 下报警告）。
          // 强引用自外层闭包一直存活到回调执行，语义不变。
          if let item {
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

  /// 8×8 灰度视觉指纹（均值阈值 → 64 位十六进制）。仅用于相邻两次捕获的相似性判断。
  private static func visualFingerprint(_ pngData: Data) -> String? {
    guard let image = NSImage(data: pngData) else { return nil }
    let side = 8
    guard let rep = NSBitmapImageRep(
      bitmapDataPlanes: nil,
      pixelsWide: side,
      pixelsHigh: side,
      bitsPerSample: 8,
      samplesPerPixel: 4,
      hasAlpha: false,
      isPlanar: false,
      colorSpaceName: .deviceRGB,
      bytesPerRow: 0,
      bitsPerPixel: 0
    ) else { return nil }
    rep.size = NSSize(width: side, height: side)

    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    guard let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
    NSGraphicsContext.current = context
    image.draw(
      in: NSRect(x: 0, y: 0, width: side, height: side),
      from: NSRect(origin: .zero, size: image.size),
      operation: .copy,
      fraction: 1.0
    )
    context.flushGraphics()

    var grays: [Double] = []
    grays.reserveCapacity(side * side)
    for y in 0..<side {
      for x in 0..<side {
        guard let c = rep.colorAt(x: x, y: y) else { continue }
        grays.append(Double(c.redComponent) * 0.299 + Double(c.greenComponent) * 0.587 + Double(c.blueComponent) * 0.114)
      }
    }
    guard !grays.isEmpty else { return nil }
    let average = grays.reduce(0, +) / Double(grays.count)
    var bits = UInt64(0)
    for (index, gray) in grays.prefix(64).enumerated() where gray > average {
      bits |= (1 << UInt64(index))
    }
    return String(bits, radix: 16)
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

/// ⌘C/⌘X 按键监听（事件驱动捕获触发）：键盘复制立即触发一次剪切板检查。
/// 挂在统一 EventTap 上（键盘 keyDown 已在掩码内，不新增 tap、不新增唤醒源）；
/// 只看 ⌘C/⌘X 不消费任何事件；右键菜单/菜单栏复制由慢速兜底轮询覆盖。
final class CopyKeyWatcher: EventHandler {

  var eventMask: CGEventMask { 1 << CGEventType.keyDown.rawValue }
  var needsDefaultTap: Bool { false }   // listen-only：只看按键不消费
  /// 命中 ⌘C/⌘X（主队列回调）
  var onPossibleCopy: (() -> Void)?

  func handleEvent(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent) -> EventTapResult {
    guard type == .keyDown,
          event.flags.contains(.maskCommand),
          event.getIntegerValueField(.keyboardEventKeycode) == 8
              || event.getIntegerValueField(.keyboardEventKeycode) == 7 else {   // C / X
      return .passthrough
    }
    DispatchQueue.main.async { [weak self] in self?.onPossibleCopy?() }
    return .passthrough
  }

  func tapDisabled() {}
}
