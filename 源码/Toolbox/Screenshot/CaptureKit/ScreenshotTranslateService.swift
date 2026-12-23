// Copyright 2026 Toolbox. All rights reserved.
//
// ScreenshotTranslateService.swift
// 基于 macOS 原生 Translation.framework 的纯本地离线英译中服务（含零拷贝原图背景取色）

import AppKit
import CoreGraphics
import Foundation
import SwiftUI
#if canImport(Translation)
import Translation
#endif

enum ScreenshotTranslateResult {
  case success([ScreenshotTranslatedBlock])
  case empty
  case needsLanguageDownload([ScreenshotTranslateBlock])
  case unsupportedOS
  case failed(String)
}

enum ScreenshotTranslateService {

  private static let warmupLock = NSLock()
  private static var hasWarmedUp = false
  private static var isWarmingUp = false
  private static var logHandler: (@Sendable (String) -> Void)?

  /// 由宿主注入日志回调（CaptureKit 保持无外部 Logger 依赖）
  static func setLogHandler(_ handler: (@Sendable (String) -> Void)?) {
    warmupLock.lock()
    logHandler = handler
    warmupLock.unlock()
  }

  private static func emitLog(_ message: String) {
    warmupLock.lock()
    let handler = logHandler
    warmupLock.unlock()
    handler?(message)
  }

  /// 轻量进程内 LRU 译文缓存（最多 64 条纯文本，零常驻线程/定时器；微调框选重翻近乎 0 ms）
  private static let cache = TranslationTextCache(capacity: 64)

  /// 方案 A：首次进入截图会话时按需低优先级唤醒系统 translationd 守护进程（本进程零额外常驻内存）
  static func warmupIfNeeded() {
    #if canImport(Translation)
    guard #available(macOS 26.0, *) else { return }
    warmupLock.lock()
    if hasWarmedUp || isWarmingUp {
      warmupLock.unlock()
      return
    }
    isWarmingUp = true
    warmupLock.unlock()

    Task.detached(priority: .utility) {
      let start = CFAbsoluteTimeGetCurrent()
      let sourceLang = Locale.Language(identifier: "en")
      let targetLang = Locale.Language(identifier: "zh-Hans")
      let status = await LanguageAvailability().status(from: sourceLang, to: targetLang)
      if status == .installed {
        let session = TranslationSession(installedSource: sourceLang, target: targetLang)
        _ = try? await session.translate("Hi")
      }
      let elapsedMs = Int((CFAbsoluteTimeGetCurrent() - start) * 1000)
      finishWarmup(statusDescription: "\(status)", elapsedMs: elapsedMs)
    }
    #endif
  }

  private static func finishWarmup(statusDescription: String, elapsedMs: Int) {
    warmupLock.lock()
    hasWarmedUp = true
    isWarmingUp = false
    warmupLock.unlock()
    emitLog("翻译引擎预热完成(status=\(statusDescription)): \(elapsedMs) ms")
  }

  /// 执行图像英文识别 + 原图背景采样 + 本地英译中（保留兼容入口）
  static func translate(
    image: CGImage?,
    existingOCRLines: [ScreenshotOCRLine]? = nil
  ) async -> ScreenshotTranslateResult {
    await translateStreaming(
      image: image,
      existingOCRLines: existingOCRLines,
      onPartialUpdate: nil
    )
  }

  /// 流式英译中：macOS 26+ 使用 `session.translate(batch:)` 首段 ~40ms 即可上屏，并带分段耗时日志
  static func translateStreaming(
    image: CGImage?,
    existingOCRLines: [ScreenshotOCRLine]? = nil,
    onPartialUpdate: (@Sendable ([ScreenshotTranslatedBlock], Int, Int) -> Void)? = nil
  ) async -> ScreenshotTranslateResult {
    let totalStart = CFAbsoluteTimeGetCurrent()

    // 若后台正在预热 Vision OCR，直接等待复用避免双倍冷启动；同时并行探测语言包状态
    async let availTask = checkLanguageAvailability()

    let warmupWaitStart = CFAbsoluteTimeGetCurrent()
    await ScreenshotOCRService.waitIfWarmingUp()
    let warmupWaitMs = Int((CFAbsoluteTimeGetCurrent() - warmupWaitStart) * 1000)

    if Task.isCancelled { return .empty }

    let ocrStart = CFAbsoluteTimeGetCurrent()
    let lines: [ScreenshotOCRLine]
    if let existingOCRLines, !existingOCRLines.isEmpty {
      lines = existingOCRLines
    } else if let image {
      // 翻译链路仅需行框，跳过逐字符 boundingBox(for:) 省 15–100 ms
      lines = ScreenshotOCRService.recognizeLines(in: image, includeCharBoxes: false)
    } else {
      return .empty
    }
    let ocrMs = Int((CFAbsoluteTimeGetCurrent() - ocrStart) * 1000)

    if Task.isCancelled { return .empty }

    var blocks = ScreenshotTranslatePolicy.buildBlocks(from: lines)
    guard !blocks.isEmpty else {
      emitLog(
        "截图翻译无英文: warmupWait=\(warmupWaitMs)ms ocr=\(ocrMs)ms lines=\(lines.count) reusedOCR=\(existingOCRLines != nil)"
      )
      return .empty
    }

    let sampleStart = CFAbsoluteTimeGetCurrent()
    if let image {
      blocks = enrichBlocksWithBackgroundStyles(blocks, image: image)
    }
    let sampleMs = Int((CFAbsoluteTimeGetCurrent() - sampleStart) * 1000)

    let (availStatus, availMs) = await availTask
    if Task.isCancelled { return .empty }

    return await translateBlocks(
      blocks,
      availabilityStatus: availStatus,
      metrics: TranslateMetrics(
        totalStart: totalStart,
        warmupWaitMs: warmupWaitMs,
        ocrMs: ocrMs,
        sampleMs: sampleMs,
        availMs: availMs,
        reusedOCR: existingOCRLines != nil
      ),
      onPartialUpdate: onPartialUpdate
    )
  }

  private struct TranslateMetrics {
    let totalStart: CFAbsoluteTime
    let warmupWaitMs: Int
    let ocrMs: Int
    let sampleMs: Int
    let availMs: Int
    let reusedOCR: Bool
  }

  private enum AvailabilityCheck {
    case installed
    case supported
    case unsupported
    case unavailable
    case unsupportedOS
  }

  private static func checkLanguageAvailability() async -> (AvailabilityCheck, Int) {
    let start = CFAbsoluteTimeGetCurrent()
    #if canImport(Translation)
    guard #available(macOS 15.0, *) else {
      return (.unsupportedOS, 0)
    }
    let sourceLang = Locale.Language(identifier: "en")
    let targetLang = Locale.Language(identifier: "zh-Hans")
    let status = await LanguageAvailability().status(from: sourceLang, to: targetLang)
    let ms = Int((CFAbsoluteTimeGetCurrent() - start) * 1000)
    switch status {
    case .installed: return (.installed, ms)
    case .supported: return (.supported, ms)
    case .unsupported: return (.unsupported, ms)
    @unknown default: return (.unavailable, ms)
    }
    #else
    return (.unsupportedOS, 0)
    #endif
  }

  /// 直接对选区 CGImage 边框采样背景色（零整图拷贝），为每个子行和整块填充视觉融合色
  private static func enrichBlocksWithBackgroundStyles(
    _ blocks: [ScreenshotTranslateBlock],
    image: CGImage
  ) -> [ScreenshotTranslateBlock] {
    let sampler = FastCGImageSampler(image: image)
    return blocks.map { block in
      let enrichedAnchors = block.lineAnchors.map { anchor in
        let coords = ScreenshotTranslatePolicy.borderSampleCoordinates(
          normBox: anchor.boundingBox,
          imageWidth: image.width,
          imageHeight: image.height
        )
        let samples = coords.compactMap { sampler.sampleRGB(x: $0.x, y: $0.y) }
        let style = ScreenshotTranslatePolicy.dominantBackgroundStyle(samples: samples)
        return ScreenshotTranslateLineAnchor(
          text: anchor.text,
          boundingBox: anchor.boundingBox,
          style: style
        )
      }
      return ScreenshotTranslateBlock(
        id: block.id,
        sourceText: block.sourceText,
        boundingBox: block.boundingBox,
        lineCount: block.lineCount,
        lineHeight: block.lineHeight,
        lineAnchors: enrichedAnchors
      )
    }
  }

  /// 对已聚合好的英文段落块执行本地英译中（支持 LRU 缓存命中 + 流式渐进回传）
  static func translateBlocks(_ blocks: [ScreenshotTranslateBlock]) async -> ScreenshotTranslateResult {
    let (availStatus, availMs) = await checkLanguageAvailability()
    return await translateBlocks(
      blocks,
      availabilityStatus: availStatus,
      metrics: TranslateMetrics(
        totalStart: CFAbsoluteTimeGetCurrent(),
        warmupWaitMs: 0,
        ocrMs: 0,
        sampleMs: 0,
        availMs: availMs,
        reusedOCR: true
      ),
      onPartialUpdate: nil
    )
  }

  private static func translateBlocks(
    _ blocks: [ScreenshotTranslateBlock],
    availabilityStatus: AvailabilityCheck,
    metrics: TranslateMetrics,
    onPartialUpdate: (@Sendable ([ScreenshotTranslatedBlock], Int, Int) -> Void)?
  ) async -> ScreenshotTranslateResult {
    guard !blocks.isEmpty else { return .empty }

    #if canImport(Translation)
    guard #available(macOS 15.0, *) else {
      return .unsupportedOS
    }

    switch availabilityStatus {
    case .unsupportedOS:
      return .unsupportedOS
    case .unsupported:
      return .failed("当前系统暂不支持英译中离线翻译")
    case .supported:
      return .needsLanguageDownload(blocks)
    case .unavailable:
      return .failed("无法确认本地翻译语言包状态")
    case .installed:
      break
    }

    // 先查轻量进程内 LRU 缓存，微调框选重翻近乎 0 ms
    var translatedMap: [String: String] = [:]
    translatedMap.reserveCapacity(blocks.count)
    var missingBlocks: [ScreenshotTranslateBlock] = []
    var cacheHits = 0
    for block in blocks {
      if let cached = cache.get(block.sourceText) {
        translatedMap[block.id] = cached
        cacheHits += 1
      } else {
        missingBlocks.append(block)
      }
    }

    func makeTranslatedList() -> [ScreenshotTranslatedBlock] {
      blocks.compactMap { block in
        guard let text = translatedMap[block.id] else { return nil }
        return ScreenshotTranslatedBlock(
          id: block.id,
          sourceText: block.sourceText,
          translatedText: text,
          boundingBox: block.boundingBox,
          lineCount: block.lineCount,
          lineHeight: block.lineHeight,
          lineAnchors: block.lineAnchors,
          blockStyle: block.lineAnchors.first?.style
        )
      }
    }

    // 若全部命中缓存，直接一步返回
    if missingBlocks.isEmpty {
      let out = makeTranslatedList()
      let totalMs = Int((CFAbsoluteTimeGetCurrent() - metrics.totalStart) * 1000)
      emitLog(
        "截图翻译完成(全缓存): total=\(totalMs)ms warmupWait=\(metrics.warmupWaitMs)ms ocr=\(metrics.ocrMs)ms sample=\(metrics.sampleMs)ms avail=\(metrics.availMs)ms blocks=\(blocks.count) cache=\(cacheHits) reusedOCR=\(metrics.reusedOCR)"
      )
      return .success(out)
    }

    // 有缓存命中时先推第一批已译内容上屏
    if !translatedMap.isEmpty, let onPartialUpdate {
      onPartialUpdate(makeTranslatedList(), translatedMap.count, blocks.count)
    }

    let sourceLang = Locale.Language(identifier: "en")
    let targetLang = Locale.Language(identifier: "zh-Hans")
    let inferStart = CFAbsoluteTimeGetCurrent()
    var firstChunkMs: Int?

    do {
      if #available(macOS 26.0, *) {
        let session = TranslationSession(installedSource: sourceLang, target: targetLang)
        let blockById = Dictionary(uniqueKeysWithValues: missingBlocks.map { ($0.id, $0) })
        let requests = missingBlocks.map {
          TranslationSession.Request(sourceText: $0.sourceText, clientIdentifier: $0.id)
        }
        // 流式返回：首段 ~40ms 即可渲染上屏，不等待全部段落完成
        for try await resp in session.translate(batch: requests) {
          if Task.isCancelled { return .empty }
          guard let id = resp.clientIdentifier else { continue }
          translatedMap[id] = resp.targetText
          if let srcBlock = blockById[id] {
            cache.set(srcBlock.sourceText, value: resp.targetText)
          }
          if firstChunkMs == nil {
            firstChunkMs = Int((CFAbsoluteTimeGetCurrent() - inferStart) * 1000)
          }
          if let onPartialUpdate {
            onPartialUpdate(makeTranslatedList(), translatedMap.count, blocks.count)
          }
        }
      } else {
        let pairs = try await TranslationTaskBridge.translate(
          texts: missingBlocks.map { ($0.id, $0.sourceText) },
          source: sourceLang,
          target: targetLang
        )
        let blockById = Dictionary(uniqueKeysWithValues: missingBlocks.map { ($0.id, $0) })
        for (id, text) in pairs {
          translatedMap[id] = text
          if let srcBlock = blockById[id] {
            cache.set(srcBlock.sourceText, value: text)
          }
        }
        firstChunkMs = Int((CFAbsoluteTimeGetCurrent() - inferStart) * 1000)
      }

      if Task.isCancelled { return .empty }

      let inferMs = Int((CFAbsoluteTimeGetCurrent() - inferStart) * 1000)
      let totalMs = Int((CFAbsoluteTimeGetCurrent() - metrics.totalStart) * 1000)
      emitLog(
        "截图翻译完成: total=\(totalMs)ms warmupWait=\(metrics.warmupWaitMs)ms ocr=\(metrics.ocrMs)ms sample=\(metrics.sampleMs)ms avail=\(metrics.availMs)ms first=\(firstChunkMs ?? inferMs)ms infer=\(inferMs)ms blocks=\(blocks.count) cache=\(cacheHits) reusedOCR=\(metrics.reusedOCR)"
      )

      let out = blocks.map { block in
        ScreenshotTranslatedBlock(
          id: block.id,
          sourceText: block.sourceText,
          translatedText: translatedMap[block.id] ?? block.sourceText,
          boundingBox: block.boundingBox,
          lineCount: block.lineCount,
          lineHeight: block.lineHeight,
          lineAnchors: block.lineAnchors,
          blockStyle: block.lineAnchors.first?.style
        )
      }
      return .success(out)
    } catch let error as TranslationError {
      if #available(macOS 26.0, *), TranslationError.notInstalled ~= error {
        return .needsLanguageDownload(blocks)
      }
      return .failed("翻译失败：\(error.localizedDescription)")
    } catch is CancellationError {
      return .empty
    } catch {
      return .failed("翻译失败：\(error.localizedDescription)")
    }
    #else
    return .unsupportedOS
    #endif
  }

  /// 在普通窗口层级拉起系统离线语言包下载弹窗（仅用户主动触发下载时创建，结束立即释放）
  @MainActor
  static func presentSystemLanguageDownload(onFinished: @escaping @MainActor (Bool) -> Void) {
    #if canImport(Translation)
    guard #available(macOS 15.0, *) else {
      onFinished(false)
      return
    }
    TranslationDownloadWindowHost.present(onFinished: onFinished)
    #else
    onFinished(false)
    #endif
  }
}

/// 线程安全轻量 LRU 纯文本译文缓存（上限 64 条，零后台驻留）
private final class TranslationTextCache: @unchecked Sendable {
  private let capacity: Int
  private let lock = NSLock()
  private var storage: [String: String] = [:]
  private var order: [String] = []

  init(capacity: Int) {
    self.capacity = max(1, capacity)
  }

  func get(_ key: String) -> String? {
    lock.lock()
    defer { lock.unlock() }
    guard let value = storage[key] else { return nil }
    if let idx = order.firstIndex(of: key) {
      order.remove(at: idx)
      order.append(key)
    }
    return value
  }

  func set(_ key: String, value: String) {
    guard !key.isEmpty, !value.isEmpty else { return }
    lock.lock()
    defer { lock.unlock() }
    if storage[key] != nil {
      storage[key] = value
      if let idx = order.firstIndex(of: key) {
        order.remove(at: idx)
        order.append(key)
      }
      return
    }
    if order.count >= capacity, let oldest = order.first {
      order.removeFirst()
      storage.removeValue(forKey: oldest)
    }
    storage[key] = value
    order.append(key)
  }
}

/// 零拷贝 CGImage 像素采样器（直接读取已有 CFData 字节指针，不分配整图内存）
private struct FastCGImageSampler {
  private let width: Int
  private let height: Int
  private let bytesPerRow: Int
  private let bytesPerPixel: Int
  private let isLittleEndianBGRA: Bool
  private let data: CFData?
  private let ptr: UnsafePointer<UInt8>?

  init(image: CGImage) {
    self.width = image.width
    self.height = image.height
    self.bytesPerRow = image.bytesPerRow
    self.bytesPerPixel = image.bitsPerPixel / 8
    let info = image.bitmapInfo
    let alpha = image.alphaInfo
    let is32Little = info.contains(.byteOrder32Little)
    self.isLittleEndianBGRA = is32Little
      && (alpha == .premultipliedFirst || alpha == .first || alpha == .noneSkipFirst)

    if image.bitsPerComponent == 8, (bytesPerPixel == 4 || bytesPerPixel == 3),
       let d = image.dataProvider?.data {
      self.data = d
      self.ptr = CFDataGetBytePtr(d)
    } else {
      self.data = nil
      self.ptr = nil
    }
  }

  func sampleRGB(x: Int, y: Int) -> ScreenshotTranslateRGB? {
    guard let ptr, x >= 0, x < width, y >= 0, y < height else { return nil }
    let offset = y * bytesPerRow + x * bytesPerPixel
    let rByte: UInt8
    let gByte: UInt8
    let bByte: UInt8
    if isLittleEndianBGRA && bytesPerPixel == 4 {
      bByte = ptr[offset]
      gByte = ptr[offset + 1]
      rByte = ptr[offset + 2]
    } else {
      rByte = ptr[offset]
      gByte = ptr[offset + 1]
      bByte = ptr[offset + 2]
    }
    return ScreenshotTranslateRGB(
      r: CGFloat(rByte) / 255.0,
      g: CGFloat(gByte) / 255.0,
      b: CGFloat(bByte) / 255.0
    )
  }
}

#if canImport(Translation)
@available(macOS 15.0, *)
private enum TranslationTaskBridge {
  @MainActor
  private final class HostBox {
    var window: NSWindow?
    var finished = false
  }

  static func translate(
    texts: [(id: String, text: String)],
    source: Locale.Language,
    target: Locale.Language
  ) async throws -> [(id: String, text: String)] {
    try await withCheckedThrowingContinuation { continuation in
      Task { @MainActor in
        let box = HostBox()
        let config = TranslationSession.Configuration(source: source, target: target)
        let hostView = BridgeTranslationView(configuration: config) { session in
          guard !box.finished else { return }
          do {
            let requests = texts.map {
              TranslationSession.Request(sourceText: $0.text, clientIdentifier: $0.id)
            }
            let responses = try await session.translations(from: requests)
            let mapped: [(id: String, text: String)] = responses.compactMap { resp in
              guard let id = resp.clientIdentifier else { return nil }
              return (id: id, text: resp.targetText)
            }
            box.finished = true
            box.window?.close()
            box.window = nil
            continuation.resume(returning: mapped)
          } catch {
            box.finished = true
            box.window?.close()
            box.window = nil
            continuation.resume(throwing: error)
          }
        }
        let win = NSWindow(
          contentRect: NSRect(x: -10000, y: -10000, width: 2, height: 2),
          styleMask: [.borderless],
          backing: .buffered,
          defer: false
        )
        win.isReleasedWhenClosed = false
        win.alphaValue = 0.01
        win.contentView = NSHostingView(rootView: hostView)
        box.window = win
        win.orderBack(nil)
      }
    }
  }

  private struct BridgeTranslationView: View {
    let configuration: TranslationSession.Configuration
    let action: (TranslationSession) async -> Void

    var body: some View {
      Color.clear
        .frame(width: 2, height: 2)
        .translationTask(configuration, action: action)
    }
  }
}

@available(macOS 15.0, *)
@MainActor
private enum TranslationDownloadWindowHost {
  private static var activeWindow: NSWindow?

  static func present(onFinished: @escaping @MainActor (Bool) -> Void) {
    activeWindow?.close()
    activeWindow = nil

    NSApp.activate(ignoringOtherApps: true)
    let config = TranslationSession.Configuration(
      source: Locale.Language(identifier: "en"),
      target: Locale.Language(identifier: "zh-Hans")
    )
    let win = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 340, height: 140),
      styleMask: [.titled, .closable],
      backing: .buffered,
      defer: false
    )
    win.title = "准备本地英译中语言包"
    win.isReleasedWhenClosed = false
    win.center()

    let view = DownloadTriggerView(configuration: config) { success in
      activeWindow?.close()
      activeWindow = nil
      onFinished(success)
    }
    win.contentView = NSHostingView(rootView: view)
    activeWindow = win
    win.makeKeyAndOrderFront(nil)
  }

  private struct DownloadTriggerView: View {
    let configuration: TranslationSession.Configuration
    let onComplete: @MainActor (Bool) -> Void

    var body: some View {
      VStack(spacing: 10) {
        Text("正在请求系统离线英译中语言包…")
          .font(.headline)
        Text("请在系统弹窗中确认下载，完成后即可离线使用截图翻译。")
          .font(.caption)
          .foregroundStyle(.secondary)
          .multilineTextAlignment(.center)
      }
      .padding(18)
      .frame(width: 340, height: 140)
      .translationTask(configuration) { session in
        do {
          try await session.prepareTranslation()
          await MainActor.run { onComplete(true) }
        } catch {
          await MainActor.run { onComplete(false) }
        }
      }
    }
  }
}
#endif
