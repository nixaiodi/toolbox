// Copyright 2026 Toolbox. All rights reserved.
//
// ClipboardMonitor.swift
// 剪切板变化监听（F1 能耗核心）
//
// 平台事实（25 个开源项目调研结论，见 开源剪贴板项目调研/技术方案与能耗评估报告.md）：
// macOS 公开 API 没有剪贴板变更回调，轮询 NSPasteboard.changeCount 是唯一方案
// （Maccy 0.5s / Clipy 500ms / CopyQ 500ms+5s tolerance / tinycast 0.5s+tolerance 0.1）。
//
// 本模块的节能设计（2026-09-20 李工裁定升级：漏记不可接受，菜单/右键/按钮复制
// 必须入库 → F-12 pboard invalidation 推送主路径，Chromium 式 swizzle 见
// PasteboardEventBridge.swift）：
// - **主路径（推送）**：PasteboardEventBridge 的 swizzle 回调 → captureFromPush()，
//   覆盖一切粘贴板写入，零 Timer
// - **快路径（保留）**：⌘C/⌘X 按键后短窗口一次性检查（+150/+400/+900ms，命中即停），
//   键盘复制延迟更低；与推送双路去重靠 changeCount
// - **降级路径（仅 swizzle 探测失败时）**：0.5s 轮询 Timer（带 invalidate 与启停
//   条件，符合 R1"新增定时器必须有 invalidate 路径与启停条件"）
// - 空闲期零唤醒：主路径不复制完全静默；降级模式才有 0.5s 心跳
// - 保留期清理搭捕获节拍车：每次真实捕获时做一次廉价检查
// - 睡眠停表，唤醒后重新基线（防误读）

import AppKit

/// 剪切板捕获器（推送主路径 + ⌘C/⌘X 快路径 + 降级轮询兜底）
final class ClipboardMonitor {

  // MARK: - 回调

  /// 捕获到新条目（主队列回调）
  var onNewItem: ((ClipboardItem) -> Void)?

  // MARK: - 快照检查窗口（秒）：复制动作在按键后写入剪贴板，短窗多拍覆盖慢应用

  private static let captureDelays: [TimeInterval] = [0.15, 0.4, 0.9]
  /// 降级模式轮询间隔（仅 swizzle 探测失败时启用，健康态零 Timer）
  private static let fallbackPollingInterval: TimeInterval = 0.5

  // MARK: - Private Properties

  private let pasteboard = NSPasteboard.general
  private let store: ClipboardStore
  private let settingsService: SettingsService

  private var lastChangeCount: Int = 0
  /// 最近一次入库条目的内容哈希（仅主队列读写）
  private var lastHash: String?
  /// 最近一次入库图片的视觉指纹（拦截 TIFF→PNG 双写等视觉重复；nil 表示非图片或算不出）
  private var lastVisualHash: String?
  private(set) var isRunning = false
  /// 快照代次：新一轮 ⌘C 使旧一轮未执行的检查作废
  private var captureGeneration = 0
  /// 降级模式轮询 Timer（仅 swizzle 探测失败时存在；健康态为 nil，R1 合规）
  private var fallbackPollingTimer: Timer?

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
    Logger.info("剪切板捕获启动（F-12 推送主路径；无全局键盘监听）", module: "Clipboard")
  }

  /// 停止（功能关闭/睡眠时调用，能耗归零路径）
  func stop() {
    captureGeneration += 1   // 作废未执行的快照检查
    isRunning = false
    disableFallbackPolling()
    Logger.info("剪切板捕获停止", module: "Clipboard")
  }

  /// 睡眠时调用
  func suspend() {
    stop()
  }

  /// 唤醒时调用：重新基线（防止休眠期间的外部复制被当成新事件或漏掉基线）
  func resume() {
    start()
  }

  // MARK: - F-12 推送主路径（PasteboardEventBridge 回调）

  /// pboard invalidation 推送（主队列）：O(1) 检查 changeCount，变了才触碰内容。
  /// 与 ⌘C 快路径双路去重靠 lastChangeCount；isRunning 守卫对齐 stop 语义。
  func captureFromPush() {
    guard isRunning else { return }
    // 竞态根因（2026-09-21 实测修复）：daemon 在内容写入**前**先推 invalidate，
    // 此刻读 types=[]（空），旧实现却已推进 lastChangeCount → 后续全部漏掉。
    // 修复：推送先查一次；延迟补拍用 force（跳过 count 判断，靠内容哈希去重防重复），
    // 新一轮推送作废旧一轮补拍。
    captureGeneration += 1
    let generation = captureGeneration
    captureOnce(source: "推送")
    // 一次 0.2s 补拍（防 daemon 先推后写竞态）；不再 4 连——补拍的
    // pasteboard 读取会 re-dirty 再触发推送，连拍会放大成循环（G3 归因）。
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
      guard let self, self.isRunning, self.captureGeneration == generation else { return }
      self.captureOnce(source: "推送补拍", force: true)
    }
  }

  // MARK: - 降级模式（仅 swizzle 探测失败时，R1：带 invalidate 与启停条件）

  /// swizzle 探测失败 → 启用 0.5s 轮询兜底（公开 API 路径）
  func activateFallbackPolling() {
    guard fallbackPollingTimer == nil else { return }
    let timer = Timer.scheduledTimer(withTimeInterval: Self.fallbackPollingInterval, repeats: true) { [weak self] _ in
      guard let self, self.isRunning else { return }
      self.captureOnce(source: "降级轮询")
    }
    timer.tolerance = 0.1
    fallbackPollingTimer = timer
    Logger.warning("剪切板捕获：swizzle 探测失败 → 降级 0.5s 轮询（公开 API 路径）", module: "Clipboard")
  }

  /// 降级轮询收口（swizzle 重装成功 / 停止时）
  func disableFallbackPolling() {
    fallbackPollingTimer?.invalidate()
    fallbackPollingTimer = nil
  }

  /// swizzle 恢复可用（重探测成功）→ 停掉降级轮询回到主路径
  func deactivateFallbackPollingIfHealthy(bridgeHealthy: Bool) {
    if bridgeHealthy {
      disableFallbackPolling()
    }
  }

  // MARK: - ⌘C/⌘X 快路径（CopyKeyWatcher 回调，事件驱动唯一入口）

  /// ⌘C/⌘X 按键后短窗口内一次性检查（无重复轮询，命中即停）
  func captureAfterCopy() {
    guard isRunning else { return }
    captureGeneration += 1
    let generation = captureGeneration
    for delay in Self.captureDelays {
      DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
        guard let self, self.isRunning, self.captureGeneration == generation else { return }
        self.captureOnce(source: "⌘C快路径")
      }
    }
    // 立即先查一次（部分应用按键瞬间已写入）
    captureOnce(source: "⌘C快路径")
  }

  /// 单次检查：changeCount 变化才触碰剪贴板内容（O(1) 快路径）。
  /// force=true（推送补拍）：跳过 count 判断——daemon 先推后写的竞态下 count
  /// 已推进但内容为空，必须重读；重复内容靠 lastHash 去重，不会重复入库。
  private func captureOnce(source: String, force: Bool = false) {
    let count = pasteboard.changeCount
    if !force {
      guard count != lastChangeCount else { return }
    }
    lastChangeCount = count
    Logger.info("剪切板捕获触发（\(source)，changeCount=\(count)）", module: "Clipboard")
    captureCurrentPasteboard()
    // 保留期清理搭捕获节拍车（无独立定时器）
    store.enforceRetention(
      retentionDays: settingsService.clipboardRetentionDays,
      maxItems: settingsService.clipboardMaxItems
    )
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
}

/// ⌘C/⌘X 按键监听（事件驱动捕获触发）：键盘复制立即触发一次剪切板检查。
/// listen-only：只看 ⌘C/⌘X 不消费任何事件。
/// ⚠ 由 CopyKeyCmdGate 门控：仅 ⌘ 按下期间注册——打字母/数字/拼音零唤醒
/// （2026-09-21 能耗改造，用户裁定打字 0 功耗优先）。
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

/// ⌘ 门控（2026-09-21 能耗改造）：常驻只听 flagsChanged，
/// ⌘ 按下 → 注册 CopyKeyWatcher（keyDown）；⌘ 松开 → 摘除。
/// 效果：打字母/数字/拼音零唤醒（仅修饰键按下/松开各一次轻量唤醒）。
/// 可靠性：系统事件顺序保证 flagsChanged（⌘ down）先于 keyDown（C），
/// ⌘C 按键到达时 keyDown 监听已就位。⌘ 未松开期间按其它键属 ⌘ 组合操作，合理付费。
final class CopyKeyCmdGate: EventHandler {

  var eventMask: CGEventMask { 1 << CGEventType.flagsChanged.rawValue }
  var needsDefaultTap: Bool { false }   // listen-only：只看修饰键
  /// ⌘ 门控的 keyDown 监听（由本类注册/摘除）
  let keyWatcher = CopyKeyWatcher()
  private weak var tapManager: EventTapManager?
  private var isCommandDown = false

  func register(with manager: EventTapManager) {
    tapManager = manager
    manager.register(self)
    // 启动时 ⌘ 可能已被按住（极端态）：读一次当前修饰键状态兜底
    let flags = CGEventSource.flagsState(.combinedSessionState)
    if flags.contains(.maskCommand) {
      isCommandDown = true
      manager.register(keyWatcher)
    }
  }

  func unregister() {
    tapManager?.unregister(keyWatcher)
    tapManager?.unregister(self)
    isCommandDown = false
  }

  func handleEvent(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent) -> EventTapResult {
    guard type == .flagsChanged else { return .passthrough }
    let cmdDown = event.flags.contains(.maskCommand)
    guard cmdDown != isCommandDown else { return .passthrough }
    isCommandDown = cmdDown
    if cmdDown {
      tapManager?.register(keyWatcher)
    } else {
      tapManager?.unregister(keyWatcher)
    }
    return .passthrough
  }

  func tapDisabled() {
    // EventTapManager 统一重新使能 tap；门控状态由下一次 flagsChanged 自愈
  }
}
