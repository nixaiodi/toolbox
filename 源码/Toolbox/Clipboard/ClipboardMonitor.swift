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

  // MARK: - F12-C 自愈看门狗（2026-10-09：推送桥静默失效 → 永久漏记）

  /// 推送桥疑似失效（回调持续不来但 changeCount 在走）：宿主据此重装桥并验证
  var onBridgeSuspectDead: (() -> Void)?
  /// 看门狗间隔：O(1) changeCount 比较，空闲时零副作用
  private static let watchdogInterval: TimeInterval = 30
  private var watchdogTimer: Timer?
  /// 推送桥最后一次活着的时刻（主队列读写；watchdog 据此判"桥死"还是"没人复制"）
  private(set) var lastPushBeat: TimeInterval = 0

  // A1'（2026-10-09）：桥死 = 急救模式，不降级——临时轮询只补漏，重装成功即收口回推送
  /// 急救期临时轮询间隔（宽于降级轮询，仅为重装成功前的补漏）
  private static let rescuePollingInterval: TimeInterval = 2
  private var rescuePollingTimer: Timer?
  /// 重装后写入探测：连续软失败达此值才降级（正常 1 次重装即活）
  private static let maxSoftFailures = 3
  private(set) var softFailureCount = 0

  /// A2 自检挂载点：每次捕获节拍（captureOnce 触达内容后）宿主验证桥 IMP 在位
  var onCaptureBeat: (() -> Void)?

  var softFailureCountExceeded: Bool { softFailureCount >= Self.maxSoftFailures }

  func softFailureDetected() { softFailureCount += 1 }
  func softFailureReset() { softFailureCount = 0 }

  /// 距上次推送心跳的秒数（写入探测软失败判定用）
  func secondsSinceLastBeat() -> TimeInterval {
    CFAbsoluteTimeGetCurrent() - lastPushBeat
  }

  /// 剪贴板有未被捕获的变化（changeCount 已越过基线）：推送桥失效的直接信号。
  /// F12-E（2026-10-15）：自愈探测窗口内豁免——探测/恢复的 clearContents 会推
  /// changeCount 但基线不收口（补拍读到空板），hasUnseenChange 从此永真 →
  /// 看门狗每 30~60s 误判桥死 → 写探测 marker 死循环（真机日志 16:22~16:49 每分钟一条）。
  var hasUnseenChange: Bool {
    if inProbeWindow { return false }
    return pasteboard.changeCount != lastChangeCount
  }

  /// 自愈探测豁免窗口（探测开始置位，恢复收口后清除）
  private(set) var inProbeWindow = false
  func beginProbeWindow() {
    inProbeWindow = true
  }
  /// 结束探测窗口并主动补拍收口基线（把探测/恢复期间的 changeCount 增量吃掉）
  func endProbeWindowAndSettle() {
    inProbeWindow = false
    captureFromPush(force: true)
  }

  /// 推送桥心跳（PasteboardEventBridge 回调入口处打点；收到即桥活着 → 急救收口）
  /// F12-D（2026-10-12）：软失败归零移到此处——只有真心跳到达才算桥活。
  /// 旧实现 reinstallAndVerify 里 install 成功就归零，重装 17 次全成功、心跳一次没来，
  /// 计数永远 0↔1 打转，永远走不到「连续 3 次软失败 → 降级轮询」兜底。
  func markPushBeat() {
    lastPushBeat = CFAbsoluteTimeGetCurrent()
    if softFailureCount > 0 {
      softFailureCount = 0
      Logger.info("剪切板自愈：推送心跳恢复 → 软失败计数归零", module: "Clipboard")
    }
    if rescuePollingTimer != nil {
      stopRescuePolling()
      Logger.info("剪切板急救收口：推送桥心跳恢复 → 回推送主路径", module: "Clipboard")
    }
  }

  /// 急救期临时轮询启停（重装成功前的补漏窗口）
  func startRescuePolling() {
    guard rescuePollingTimer == nil else { return }
    let timer = Timer.scheduledTimer(withTimeInterval: Self.rescuePollingInterval, repeats: true) { [weak self] _ in
      guard let self, self.isRunning else { return }
      self.captureOnce(source: "急救轮询")
    }
    timer.tolerance = 0.5
    rescuePollingTimer = timer
    Logger.info("剪切板急救：2s 临时轮询补漏（重装成功后自动收口）", module: "Clipboard")
  }

  func stopRescuePolling() {
    rescuePollingTimer?.invalidate()
    rescuePollingTimer = nil
  }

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
    lastPushBeat = CFAbsoluteTimeGetCurrent()
    // F12-E：启动时清理历史自愈探测痕迹（旧逻辑只在写新探测前删上一条，
    // 面板里永远挂着最新一条 verify 记录）
    store.deleteVerificationRecords()
    startWatchdog()
    Logger.info("剪切板捕获启动（F-12 推送主路径；无全局键盘监听）", module: "Clipboard")
  }

  // MARK: - 看门狗（F12-C：30s 一次 O(1) 检查；推送失效自愈入口）

  private func startWatchdog() {
    guard watchdogTimer == nil else { return }
    let timer = Timer.scheduledTimer(withTimeInterval: Self.watchdogInterval, repeats: true) { [weak self] _ in
      guard let self, self.isRunning else { return }
      self.checkBridgeHealth()
    }
    timer.tolerance = 5
    watchdogTimer = timer
  }

  /// 健康检查：changeCount 有变化但推送桥持续无心跳 = 桥静默失效 → 触发宿主自愈。
  /// 注意先补拍一次（漏掉的条目补录），再通知宿主重装。
  private func checkBridgeHealth() {
    guard hasUnseenChange else { return }
    let silentFor = CFAbsoluteTimeGetCurrent() - lastPushBeat
    guard silentFor > Self.watchdogInterval else { return }
    Logger.warning(
      String(format: "剪切板看门狗：推送桥 %.0fs 无心跳但 changeCount 在走 → 补拍并触发自愈", silentFor),
      module: "Clipboard")
    captureFromPush()   // 先补录漏掉的条目
    startRescuePolling()  // A1'：急救补漏窗口（重装成功后心跳收口）
    onBridgeSuspectDead?()
  }

  private func stopWatchdog() {
    watchdogTimer?.invalidate()
    watchdogTimer = nil
  }

  /// 停止（功能关闭/睡眠时调用，能耗归零路径）
  func stop() {
    captureGeneration += 1   // 作废未执行的快照检查
    isRunning = false
    disableFallbackPolling()
    stopRescuePolling()
    stopWatchdog()
    softFailureCount = 0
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
  func captureFromPush(force: Bool = false) {
    guard isRunning else { return }
    // 竞态根因（2026-09-21 实测修复）：daemon 在内容写入**前**先推 invalidate，
    // 此刻读 types=[]（空），旧实现却已推进 lastChangeCount → 后续全部漏掉。
    // 修复：推送先查一次；延迟补拍用 force（跳过 count 判断，靠内容哈希去重防重复），
    // 新一轮推送作废旧一轮补拍。
    captureGeneration += 1
    let generation = captureGeneration
    captureOnce(source: "推送", force: force)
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



  /// 单次检查：changeCount 变化才触碰剪贴板内容（O(1) 快路径）。
  /// force=true（推送补拍）：跳过 count 判断——daemon 先推后写的竞态下 count
  /// 已推进但内容为空，必须重读；重复内容靠 lastHash 去重，不会重复入库。
  private func captureOnce(source: String, force: Bool = false) {
    let count = pasteboard.changeCount
    if !force {
      guard count != lastChangeCount else { return }
    }
    Logger.debug("剪切板捕获触发（\(source)，changeCount=\(count)）", module: "Clipboard")
    let captured = captureCurrentPasteboard()
    // F12-C 基线防污染（2026-10-09，2026-10-10 修正 force 分支漏洞）：
    // 读到空/自标记内容时，无论 force 与否，都不推进基线——
    // 旧实现 force=true 无条件推进 count，daemon 先推后写竞态下补拍时内容还没写入，
    // force 补拍读到空却推进基线 → 后续所有变化都"看起来没变" → 永久漏记。
    // 只在真正触达内容（captured=true）时推进基线。
    if captured {
      lastChangeCount = count
    }
    // 保留期清理搭捕获节拍车（无独立定时器）
    store.enforceRetention(
      retentionDays: settingsService.clipboardRetentionDays,
      maxItems: settingsService.clipboardMaxItems
    )
    if captured {
      onCaptureBeat?()   // A2：捕获节拍顺手验证桥 IMP 在位
    }
  }

  // MARK: - 捕获

  /// 返回是否触达真实内容（非空、非自标记）。F12-C 基线防污染依据。
  @discardableResult
  private func captureCurrentPasteboard() -> Bool {
    let types = Set(pasteboard.types ?? [])

    // 防自捕获：自己写回的内容带内部标记，跳过。
    // 这是防回环机制而非内容过滤——只针对本工具箱写回的条目；
    // 用户复制的一切内容（含密码管理器打标 ConcealedType / 瞬态 / 自动生成类型）一律入库
    // （李工 2026-08-24 明确：纯本地软件全量记录，禁止按类型黑名单过滤）。
    if types.contains(NSPasteboard.PasteboardType(ClipboardConstants.internalMarkerType)) { return false }

    let sourceApp = NSWorkspace.shared.frontmostApplication?.bundleIdentifier

    // 图片优先（png/tiff；绝不读取 promised 类型——读取会永久挂起）
    if let imageType = pasteboard.availableType(from: [.png, .tiff]) {
      if let data = pasteboard.data(forType: imageType) {
        captureImage(data, sourceApp: sourceApp)
        return true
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
      guard hash != lastHash else { return true }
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
      return true
    }
    return false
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
