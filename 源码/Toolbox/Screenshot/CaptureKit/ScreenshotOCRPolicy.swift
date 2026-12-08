// Copyright 2026 Toolbox. All rights reserved.
//
// ScreenshotOCRPolicy.swift
// 截图本地 OCR 语言白名单与文本行视觉顺序排版纯逻辑

import CoreGraphics
import Foundation

/// 单行识别观测结果（归一化坐标：左下角为原点，y 向上）
struct ScreenshotOCRObservation: Equatable {
  let text: String
  let boundingBox: CGRect
}

enum ScreenshotOCRPolicy {

  /// 严格锁定的识别语言列表（避免全语种自动探测首次冷启动 40s 延迟）
  static let recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]

  /// 判定两行观测是否处于同一视觉行（中心 y 差距不超过较小行高的 55%）
  static func areSameVisualLine(_ a: CGRect, _ b: CGRect) -> Bool {
    let minHeight = max(0.001, min(a.height, b.height))
    return abs(a.midY - b.midY) <= minHeight * 0.55
  }

  /// 按视觉阅读顺序重排并拼接识别文本：从上到下（midY 降序），同行从左到右（minX 升序）
  static func formatRecognizedText(from observations: [ScreenshotOCRObservation]) -> String {
    let valid = observations
      .map { ScreenshotOCRObservation(text: $0.text.trimmingCharacters(in: .whitespacesAndNewlines), boundingBox: $0.boundingBox) }
      .filter { !$0.text.isEmpty }
    guard !valid.isEmpty else { return "" }

    // 先按 y 降序粗排，再聚合成视觉行后每行内按 minX 升序
    let ySorted = valid.sorted { lhs, rhs in
      if abs(lhs.boundingBox.midY - rhs.boundingBox.midY) > 0.0001 {
        return lhs.boundingBox.midY > rhs.boundingBox.midY
      }
      return lhs.boundingBox.minX < rhs.boundingBox.minX
    }

    var lines: [[ScreenshotOCRObservation]] = []
    for item in ySorted {
      if var lastLine = lines.last, let anchor = lastLine.first,
         areSameVisualLine(anchor.boundingBox, item.boundingBox) {
        lastLine.append(item)
        lines[lines.count - 1] = lastLine
      } else {
        lines.append([item])
      }
    }

    return lines
      .map { row in
        row.sorted { $0.boundingBox.minX < $1.boundingBox.minX }
          .map(\.text)
          .joined(separator: " ")
      }
      .joined(separator: "\n")
  }
}
