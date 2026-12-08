// Copyright 2026 Toolbox. All rights reserved.
//
// ScreenshotOCRService.swift
// 基于 macOS 原生 Vision.framework 的离线按需 OCR 服务（零常驻功耗，无宿主依赖）

import CoreGraphics
import Foundation
import Vision

enum ScreenshotOCRService {

  /// 对给定图像执行一次性本地高精度文字识别，语言严格限定为 ["zh-Hans", "zh-Hant", "en-US"]
  static func recognizeText(in image: CGImage) -> String {
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.usesLanguageCorrection = true
    request.automaticallyDetectsLanguage = false
    request.recognitionLanguages = ScreenshotOCRPolicy.recognitionLanguages

    let handler = VNImageRequestHandler(cgImage: image, options: [:])
    do {
      try handler.perform([request])
    } catch {
      NSLog("⚠️ 截图 OCR 识别失败: \(error.localizedDescription)")
      return ""
    }

    let observations: [ScreenshotOCRObservation] = (request.results ?? []).compactMap { obs in
      guard let candidate = obs.topCandidates(1).first else { return nil }
      return ScreenshotOCRObservation(text: candidate.string, boundingBox: obs.boundingBox)
    }
    return ScreenshotOCRPolicy.formatRecognizedText(from: observations)
  }
}
