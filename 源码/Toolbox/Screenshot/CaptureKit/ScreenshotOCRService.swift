// Copyright 2026 Toolbox. All rights reserved.
//
// ScreenshotOCRService.swift
// 基于 macOS 原生 Vision.framework 的离线按需 OCR 服务（带逐字符精确坐标）

import CoreGraphics
import Foundation
import Vision

enum ScreenshotOCRService {

  /// 对给定图像执行一次性本地高精度文字识别，并返回按阅读顺序排列的逐字符位置行
  static func recognizeLines(in image: CGImage) -> [ScreenshotOCRLine] {
    // 1x 屏或超小选区（高/宽不足 100px）自动做 2x 双三次上采样，大幅提升低分屏小字识别率
    let preparedImage = upscaleIfTiny(image)
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.usesLanguageCorrection = true
    request.automaticallyDetectsLanguage = false
    request.recognitionLanguages = ScreenshotOCRPolicy.recognitionLanguages
    if min(preparedImage.width, preparedImage.height) < 160 {
      request.minimumTextHeight = 0.015
    }

    let handler = VNImageRequestHandler(cgImage: preparedImage, options: [:])
    do {
      try handler.perform([request])
    } catch {
      NSLog("⚠️ 截图 OCR 识别失败: \(error.localizedDescription)")
      return []
    }

    var rawLines: [ScreenshotOCRLine] = []
    for obs in request.results ?? [] {
      guard let cand = obs.topCandidates(1).first else { continue }
      let text = cand.string
      guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }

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
