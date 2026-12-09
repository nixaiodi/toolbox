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

  /// 执行图像英文识别 + 原图背景采样 + 本地英译中（若传入现成 OCR 行，直接复用避免二次识别）
  static func translate(
    image: CGImage?,
    existingOCRLines: [ScreenshotOCRLine]? = nil
  ) async -> ScreenshotTranslateResult {
    let lines: [ScreenshotOCRLine]
    if let existingOCRLines, !existingOCRLines.isEmpty {
      lines = existingOCRLines
    } else if let image {
      lines = ScreenshotOCRService.recognizeLines(in: image)
    } else {
      return .empty
    }

    var blocks = ScreenshotTranslatePolicy.buildBlocks(from: lines)
    guard !blocks.isEmpty else {
      return .empty
    }

    if let image {
      blocks = enrichBlocksWithBackgroundStyles(blocks, image: image)
    }

    return await translateBlocks(blocks)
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

  /// 对已聚合好的英文段落块执行本地英译中
  static func translateBlocks(_ blocks: [ScreenshotTranslateBlock]) async -> ScreenshotTranslateResult {
    guard !blocks.isEmpty else { return .empty }

    #if canImport(Translation)
    guard #available(macOS 15.0, *) else {
      return .unsupportedOS
    }

    let sourceLang = Locale.Language(identifier: "en")
    let targetLang = Locale.Language(identifier: "zh-Hans")
    let availability = LanguageAvailability()
    let status = await availability.status(from: sourceLang, to: targetLang)

    switch status {
    case .unsupported:
      return .failed("当前系统暂不支持英译中离线翻译")
    case .supported:
      return .needsLanguageDownload(blocks)
    case .installed:
      break
    @unknown default:
      return .failed("无法确认本地翻译语言包状态")
    }

    do {
      let pairs = try await performTranslation(
        texts: blocks.map { ($0.id, $0.sourceText) },
        source: sourceLang,
        target: targetLang
      )
      var translatedMap: [String: String] = [:]
      translatedMap.reserveCapacity(pairs.count)
      for (id, text) in pairs {
        translatedMap[id] = text
      }
      let out = blocks.map { block in
        let blockStyle = block.lineAnchors.first?.style
        return ScreenshotTranslatedBlock(
          id: block.id,
          sourceText: block.sourceText,
          translatedText: translatedMap[block.id] ?? block.sourceText,
          boundingBox: block.boundingBox,
          lineCount: block.lineCount,
          lineHeight: block.lineHeight,
          lineAnchors: block.lineAnchors,
          blockStyle: blockStyle
        )
      }
      return .success(out)
    } catch let error as TranslationError {
      if #available(macOS 26.0, *), TranslationError.notInstalled ~= error {
        return .needsLanguageDownload(blocks)
      }
      return .failed("翻译失败：\(error.localizedDescription)")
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

  #if canImport(Translation)
  @available(macOS 15.0, *)
  private static func performTranslation(
    texts: [(id: String, text: String)],
    source: Locale.Language,
    target: Locale.Language
  ) async throws -> [(id: String, text: String)] {
    if #available(macOS 26.0, *) {
      let session = TranslationSession(installedSource: source, target: target)
      let requests = texts.map {
        TranslationSession.Request(sourceText: $0.text, clientIdentifier: $0.id)
      }
      let responses = try await session.translations(from: requests)
      return responses.compactMap { resp in
        guard let id = resp.clientIdentifier else { return nil }
        return (id: id, text: resp.targetText)
      }
    } else {
      return try await TranslationTaskBridge.translate(
        texts: texts,
        source: source,
        target: target
      )
    }
  }
  #endif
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
