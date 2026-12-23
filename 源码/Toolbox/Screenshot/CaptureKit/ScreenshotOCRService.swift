// Copyright 2026 Toolbox. All rights reserved.
//
// ScreenshotOCRService.swift
// 基于 macOS 原生 Vision.framework 的离线按需 OCR 服务（支持单次按需预热与可选逐字符坐标）

import CoreGraphics
import Foundation
import Vision

enum ScreenshotOCRService {

  private static let stateLock = NSLock()
  private static var hasWarmedUp = false
  private static var isWarmingUpFlag = false
  private static var warmupWaiters: [CheckedContinuation<Void, Never>] = []
  private static var logHandler: (@Sendable (String) -> Void)?

  /// 由宿主注入日志回调（CaptureKit 保持无外部 Logger 依赖）
  static func setLogHandler(_ handler: (@Sendable (String) -> Void)?) {
    stateLock.lock()
    logHandler = handler
    stateLock.unlock()
  }

  private static func emitLog(_ message: String) {
    stateLock.lock()
    let handler = logHandler
    stateLock.unlock()
    handler?(message)
  }

  /// 当前是否正在执行首次 OCR 引擎冷启动预热（供 UI 展示友好文案）
  static var isWarmingUp: Bool {
    stateLock.lock()
    defer { stateLock.unlock() }
    return isWarmingUpFlag
  }

  /// 是否已完成过一次 OCR 引擎预热或真实识别
  static var isWarmedUp: Bool {
    stateLock.lock()
    defer { stateLock.unlock() }
    return hasWarmedUp
  }

  /// 方案 A：仅在用户首次进入截图会话时按需在后台低优先级预热 1 次（每进程仅执行一次，平时零驻留）
  static func warmupIfNeeded() {
    stateLock.lock()
    if hasWarmedUp || isWarmingUpFlag {
      stateLock.unlock()
      return
    }
    isWarmingUpFlag = true
    stateLock.unlock()

    Task.detached(priority: .utility) {
      let start = CFAbsoluteTimeGetCurrent()
      if let blank = makeTinyWarmupImage() {
        let request = makeBaseRequest()
        let handler = VNImageRequestHandler(cgImage: blank, options: [:])
        try? handler.perform([request])
      }
      let elapsedMs = Int((CFAbsoluteTimeGetCurrent() - start) * 1000)
      finishWarmup(elapsedMs: elapsedMs, source: "warmup")
    }
  }

  /// 若后台首次预热尚未结束，挂起等待其完成（避免并发启动第二个 Vision 冷启动抢占 ANE）
  static func waitIfWarmingUp() async {
    let shouldWait: Bool = {
      stateLock.lock()
      defer { stateLock.unlock() }
      return isWarmingUpFlag
    }()
    guard shouldWait else { return }

    await withCheckedContinuation { continuation in
      stateLock.lock()
      if !isWarmingUpFlag {
        stateLock.unlock()
        continuation.resume()
        return
      }
      warmupWaiters.append(continuation)
      stateLock.unlock()
    }
  }

  private static func finishWarmup(elapsedMs: Int, source: String) {
    stateLock.lock()
    hasWarmedUp = true
    isWarmingUpFlag = false
    let waiters = warmupWaiters
    warmupWaiters.removeAll()
    stateLock.unlock()

    emitLog("OCR 引擎预热完成(\(source)): \(elapsedMs) ms")
    for waiter in waiters {
      waiter.resume()
    }
  }

  private static func markWarmedUpAfterRealRun() {
    stateLock.lock()
    let shouldLog = !hasWarmedUp
    hasWarmedUp = true
    stateLock.unlock()
    if shouldLog {
      emitLog("OCR 引擎随首次识别完成热身")
    }
  }

  private static func makeBaseRequest() -> VNRecognizeTextRequest {
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.usesLanguageCorrection = true
    request.automaticallyDetectsLanguage = false
    request.recognitionLanguages = ScreenshotOCRPolicy.recognitionLanguages
    return request
  }

  private static func makeTinyWarmupImage() -> CGImage? {
    let size = 64
    guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
          let ctx = CGContext(
            data: nil,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
          ) else {
      return nil
    }
    ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: size, height: size))
    return ctx.makeImage()
  }

  /// 对给定图像执行一次性本地高精度文字识别，并返回按阅读顺序排列的行
  /// - Parameter includeCharBoxes: 翻译链路仅需行框，传 `false` 可跳过逐字符 `boundingBox(for:)` 计算
  static func recognizeLines(in image: CGImage, includeCharBoxes: Bool = true) -> [ScreenshotOCRLine] {
    // 1x 屏或超小选区（高/宽不足 100px）自动做 2x 双三次上采样，大幅提升低分屏小字识别率
    let preparedImage = upscaleIfTiny(image)
    let request = makeBaseRequest()
    if min(preparedImage.width, preparedImage.height) < 160 {
      request.minimumTextHeight = 0.015
    }

    let handler = VNImageRequestHandler(cgImage: preparedImage, options: [:])
    do {
      try handler.perform([request])
    } catch {
      emitLog("截图 OCR 识别失败: \(error.localizedDescription)")
      return []
    }
    markWarmedUpAfterRealRun()

    var rawLines: [ScreenshotOCRLine] = []
    for obs in request.results ?? [] {
      guard let cand = obs.topCandidates(1).first else { continue }
      let text = cand.string
      guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }

      if includeCharBoxes {
        var chStrings: [String] = []
        var rawBoxes: [CGRect?] = []
        chStrings.reserveCapacity(text.count)
        rawBoxes.reserveCapacity(text.count)
        var idx = text.startIndex
        while idx < text.endIndex {
          let next = text.index(after: idx)
          chStrings.append(String(text[idx..<next]))
          rawBoxes.append((try? cand.boundingBox(for: idx..<next))?.boundingBox)
          idx = next
        }

        let repairedBoxes = ScreenshotOCRPolicy.repairCharBoxes(rawBoxes, lineBoundingBox: obs.boundingBox)
        let chars = zip(chStrings, repairedBoxes).map {
          ScreenshotOCRCharBox(character: $0, boundingBox: $1)
        }
        if !chars.isEmpty {
          rawLines.append(ScreenshotOCRLine(text: text, boundingBox: obs.boundingBox, chars: chars))
        }
      } else {
        // 翻译链路只需要整行 boundingBox 与文本；放入轻量占位元素以兼容 sortLines 非空校验
        let stubChar = ScreenshotOCRCharBox(character: text, boundingBox: obs.boundingBox)
        rawLines.append(ScreenshotOCRLine(text: text, boundingBox: obs.boundingBox, chars: [stubChar]))
      }
    }
    return ScreenshotOCRPolicy.sortLines(rawLines)
  }

  private static func upscaleIfTiny(_ image: CGImage) -> CGImage {
    let w = image.width
    let h = image.height
    guard w > 0, h > 0, min(w, h) < 100, max(w, h) <= 2400 else {
      return image
    }
    let nw = w * 2
    let nh = h * 2
    guard let cs = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB),
          let ctx = CGContext(
            data: nil,
            width: nw,
            height: nh,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
          ) else {
      return image
    }
    ctx.interpolationQuality = .high
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: nw, height: nh))
    return ctx.makeImage() ?? image
  }
}
