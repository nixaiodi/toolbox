// Copyright 2026 Toolbox. All rights reserved.
//
// ScreenshotTranslatePolicy.swift
// 截图本地英译中纯逻辑：英文内容判定、自然段落聚类合并、背景主色聚类、坐标映射与按行译文分配

import CoreGraphics
import Foundation

/// sRGB 颜色三元组（0...1），纯逻辑跨层传递不依赖 AppKit
struct ScreenshotTranslateRGB: Equatable {
  let r: CGFloat
  let g: CGFloat
  let b: CGFloat

  var relativeLuminance: CGFloat {
    0.2126 * r + 0.7152 * g + 0.0722 * b
  }
}

/// 段落/行视觉融合样式（从原图背景采样推导）
struct ScreenshotTranslateStyle: Equatable {
  let background: ScreenshotTranslateRGB
  let foreground: ScreenshotTranslateRGB
  let isComplexBackground: Bool
}

/// 段落内原始单行锚点，用于「整段连贯翻译 + 按行擦除原文并顺次贴回中文」
struct ScreenshotTranslateLineAnchor: Equatable {
  let text: String
  let boundingBox: CGRect
  var style: ScreenshotTranslateStyle?
}

/// 待翻译的英文段落块（归一化坐标：原点左下，y 向上，与 Vision / AppKit 一致）
struct ScreenshotTranslateBlock: Equatable {
  let id: String
  let sourceText: String
  let boundingBox: CGRect
  let lineCount: Int
  /// 估算的单行参考高度（归一化），用于原位渲染时推导初始字号
  let lineHeight: CGFloat
  let lineAnchors: [ScreenshotTranslateLineAnchor]
}

/// 翻译完成后的原位展示块
struct ScreenshotTranslatedBlock: Equatable {
  let id: String
  let sourceText: String
  let translatedText: String
  let boundingBox: CGRect
  let lineCount: Int
  let lineHeight: CGFloat
  let lineAnchors: [ScreenshotTranslateLineAnchor]
  let blockStyle: ScreenshotTranslateStyle?
}

enum ScreenshotTranslatePolicy {

  /// 判断单行 OCR 文本是否包含值得翻译的英文内容
  static func isEnglishLine(_ text: String) -> Bool {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return false }

    var latinLetters = 0
    var cjkChars = 0
    var wordRun = 0
    var wordCount = 0
    var hasMultiLetterWord = false

    for scalar in trimmed.unicodeScalars {
      let v = scalar.value
      let isAsciiLetter = (v >= 0x41 && v <= 0x5A) || (v >= 0x61 && v <= 0x7A)
      if isAsciiLetter {
        latinLetters += 1
        wordRun += 1
      } else {
        if wordRun > 0 {
          wordCount += 1
          if wordRun >= 2 { hasMultiLetterWord = true }
          wordRun = 0
        }
        if isCJK(v) {
          cjkChars += 1
        }
      }
    }
    if wordRun > 0 {
      wordCount += 1
      if wordRun >= 2 { hasMultiLetterWord = true }
    }

    guard hasMultiLetterWord, latinLetters >= 2 else { return false }

    if cjkChars == 0 {
      return true
    }
    // 中英混排：只有英文明显占主导时才翻，纯中文带一两个缩写词（如 PNG/OCR）保持原样
    return wordCount >= 2 && latinLetters > cjkChars * 2
  }

  private static func isCJK(_ v: UInt32) -> Bool {
    (v >= 0x4E00 && v <= 0x9FFF)
      || (v >= 0x3400 && v <= 0x4DBF)
      || (v >= 0x20000 && v <= 0x2A6DF)
      || (v >= 0xF900 && v <= 0xFAFF)
  }

  /// 从 OCR 行集合中筛选英文行并按空间排版聚合成自然段落，同时保留子行锚点
  static func buildBlocks(from rawLines: [ScreenshotOCRLine]) -> [ScreenshotTranslateBlock] {
    let sorted = ScreenshotOCRPolicy.sortLines(rawLines)
    let englishLines = sorted.filter { isEnglishLine($0.text) }
    guard !englishLines.isEmpty else { return [] }

    struct WorkingGroup {
      var texts: [String]
      var anchors: [ScreenshotTranslateLineAnchor]
      var box: CGRect
      var lastLineBox: CGRect
      var lineCount: Int
      var maxLineHeight: CGFloat
    }

    var groups: [WorkingGroup] = []

    for line in englishLines {
      let cleanedText = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
      let lineBox = line.boundingBox
      guard !cleanedText.isEmpty, lineBox.width > 0, lineBox.height > 0 else { continue }
      let anchor = ScreenshotTranslateLineAnchor(text: cleanedText, boundingBox: lineBox, style: nil)

      if let lastIdx = groups.indices.last,
         shouldMerge(prevText: groups[lastIdx].texts.last ?? "",
                     prevBox: groups[lastIdx].lastLineBox,
                     currText: cleanedText,
                     currBox: lineBox) {
        groups[lastIdx].texts.append(cleanedText)
        groups[lastIdx].anchors.append(anchor)
        groups[lastIdx].box = groups[lastIdx].box.union(lineBox)
        groups[lastIdx].lastLineBox = lineBox
        groups[lastIdx].lineCount += 1
        groups[lastIdx].maxLineHeight = max(groups[lastIdx].maxLineHeight, lineBox.height)
      } else {
        groups.append(WorkingGroup(
          texts: [cleanedText],
          anchors: [anchor],
          box: lineBox,
          lastLineBox: lineBox,
          lineCount: 1,
          maxLineHeight: lineBox.height
        ))
      }
    }

    return groups.enumerated().map { idx, g in
      ScreenshotTranslateBlock(
        id: "tr-\(idx)",
        sourceText: joinParagraphLines(g.texts),
        boundingBox: g.box,
        lineCount: g.lineCount,
        lineHeight: g.maxLineHeight,
        lineAnchors: g.anchors
      )
    }
  }

  /// 合并多行英文为连贯句子（处理行尾英文连字符断词）
  static func joinParagraphLines(_ lines: [String]) -> String {
    guard !lines.isEmpty else { return "" }
    var out = ""
    for (idx, raw) in lines.enumerated() {
      let piece = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !piece.isEmpty else { continue }
      if idx == 0 {
        out = piece
        continue
      }
      if out.hasSuffix("-"),
         let prevChar = out.dropLast().last, prevChar.isLetter,
         let nextFirst = piece.first, nextFirst.isLetter, nextFirst.isLowercase {
        out.removeLast()
        out += piece
      } else {
        out += " " + piece
      }
    }
    return out
  }

  private static func shouldMerge(
    prevText: String,
    prevBox: CGRect,
    currText: String,
    currBox: CGRect
  ) -> Bool {
    // 1. 同行左右分栏绝不合并
    let overlapY = min(prevBox.maxY, currBox.maxY) - max(prevBox.minY, currBox.minY)
    let minH = max(0.0001, min(prevBox.height, currBox.height))
    if overlapY > minH * 0.45 {
      return false
    }

    // 2. 字号差异过大不合并
    let maxH = max(prevBox.height, currBox.height)
    if maxH / minH > 1.45 {
      return false
    }

    // 3. 垂直间距在正常段内行距范围
    let avgH = (prevBox.height + currBox.height) * 0.5
    let verticalGap = prevBox.minY - currBox.maxY
    guard verticalGap >= -avgH * 0.25, verticalGap <= avgH * 0.85 else {
      return false
    }

    // 4. 左对齐、居中对齐或横向存在交集
    let alignTol = max(0.035, avgH * 1.8)
    let leftAligned = abs(prevBox.minX - currBox.minX) <= alignTol
    let centerAligned = abs(prevBox.midX - currBox.midX) <= alignTol
    let horizOverlap = min(prevBox.maxX, currBox.maxX) > max(prevBox.minX, currBox.minX)
    guard leftAligned || centerAligned || horizOverlap else {
      return false
    }

    // 5. 防止竖向排列短菜单/按钮标签误合并
    if isStandaloneShortLabel(prevText) && isStandaloneShortLabel(currText) {
      return false
    }

    // 6. 上一行以句末标点结束且明显较短，不强行合并
    if endsParagraph(prevText), prevBox.width < currBox.width * 0.72 {
      return false
    }

    return true
  }

  private static func isStandaloneShortLabel(_ text: String) -> Bool {
    let words = text.split(whereSeparator: { $0.isWhitespace })
    guard words.count <= 2 else { return false }
    let endPunct: Set<Character> = [".", ",", ";", ":", "-", "—"]
    if let last = text.last, endPunct.contains(last) {
      return false
    }
    return true
  }

  private static func endsParagraph(_ text: String) -> Bool {
    guard let last = text.trimmingCharacters(in: .whitespacesAndNewlines).last else { return false }
    return last == "." || last == "!" || last == "?" || last == ":"
  }

  // MARK: - 原图背景像素采样坐标与主色聚类

  /// 将左下原点归一化矩形转换为左上原点 CGImage 像素外圈采样坐标（距边界 2px，避免采到文字本身笔画）
  static func borderSampleCoordinates(
    normBox: CGRect,
    imageWidth: Int,
    imageHeight: Int
  ) -> [(x: Int, y: Int)] {
    guard imageWidth > 0, imageHeight > 0 else { return [] }
    let w = CGFloat(imageWidth)
    let h = CGFloat(imageHeight)

    let minX = max(0, min(imageWidth - 1, Int((normBox.minX * w).rounded(.down)) - 2))
    let maxX = max(0, min(imageWidth - 1, Int((normBox.maxX * w).rounded(.up)) + 2))
    // Vision 左下原点转 CGImage 左上原点：top 用 1 - maxY，bottom 用 1 - minY
    let topY = max(0, min(imageHeight - 1, Int(((1.0 - normBox.maxY) * h).rounded(.down)) - 2))
    let bottomY = max(0, min(imageHeight - 1, Int(((1.0 - normBox.minY) * h).rounded(.up)) + 2))

    var pts: [(x: Int, y: Int)] = []
    let hSteps = 10
    for i in 0..<hSteps {
      let t = CGFloat(i) / CGFloat(hSteps - 1)
      let x = minX + Int((CGFloat(max(0, maxX - minX)) * t).rounded())
      pts.append((x, topY))
      pts.append((x, bottomY))
    }
    let vSteps = 4
    for i in 0..<vSteps {
      let t = CGFloat(i + 1) / CGFloat(vSteps + 1)
      let y = topY + Int((CGFloat(max(0, bottomY - topY)) * t).rounded())
      pts.append((minX, y))
      pts.append((maxX, y))
    }
    return pts
  }

  /// 对边框采样像素做主色簇聚类，忽略少数异色线条/图标干扰并自动匹配高对比度前景色
  static func dominantBackgroundStyle(samples: [ScreenshotTranslateRGB]) -> ScreenshotTranslateStyle {
    guard !samples.isEmpty else {
      return ScreenshotTranslateStyle(
        background: ScreenshotTranslateRGB(r: 0.086, g: 0.086, b: 0.114),
        foreground: ScreenshotTranslateRGB(r: 0.96, g: 0.96, b: 0.98),
        isComplexBackground: true
      )
    }

    struct Cluster {
      var sumR: CGFloat
      var sumG: CGFloat
      var sumB: CGFloat
      var count: Int

      var avgR: CGFloat { sumR / CGFloat(count) }
      var avgG: CGFloat { sumG / CGFloat(count) }
      var avgB: CGFloat { sumB / CGFloat(count) }
    }

    let threshold: CGFloat = 0.11
    var clusters: [Cluster] = []

    for s in samples {
      var matchedIdx: Int?
      var bestDist = CGFloat.greatestFiniteMagnitude
      for idx in clusters.indices {
        let c = clusters[idx]
        let dist = max(abs(s.r - c.avgR), max(abs(s.g - c.avgG), abs(s.b - c.avgB)))
        if dist <= threshold, dist < bestDist {
          bestDist = dist
          matchedIdx = idx
        }
      }
      if let idx = matchedIdx {
        clusters[idx].sumR += s.r
        clusters[idx].sumG += s.g
        clusters[idx].sumB += s.b
        clusters[idx].count += 1
      } else {
        clusters.append(Cluster(sumR: s.r, sumG: s.g, sumB: s.b, count: 1))
      }
    }

    let best = clusters.max(by: { $0.count < $1.count }) ?? Cluster(sumR: 0.1, sumG: 0.1, sumB: 0.12, count: 1)
    let ratio = CGFloat(best.count) / CGFloat(samples.count)
    let bg = ScreenshotTranslateRGB(r: best.avgR, g: best.avgG, b: best.avgB)
    let fg: ScreenshotTranslateRGB = bg.relativeLuminance > 0.52
      ? ScreenshotTranslateRGB(r: 0.11, g: 0.11, b: 0.13)
      : ScreenshotTranslateRGB(r: 0.96, g: 0.96, b: 0.98)

    return ScreenshotTranslateStyle(
      background: bg,
      foreground: fg,
      isComplexBackground: ratio < 0.65
    )
  }

  /// 将整段译文按各行可用宽度顺次拆分填充，前面行写满后自动流入下一行；
  /// 若提前写完则末尾行留空（仅擦除英文底色，保留原图行距）
  static func distributeTextByLineWidths(
    _ text: String,
    lineWidths: [CGFloat],
    measureWidth: (String) -> CGFloat
  ) -> [String] {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !lineWidths.isEmpty else { return [] }
    if lineWidths.count == 1 || trimmed.isEmpty {
      var out = [trimmed]
      while out.count < lineWidths.count { out.append("") }
      return out
    }

    let chars = Array(trimmed)
    var result: [String] = []
    var cursor = 0

    for lineIdx in 0..<lineWidths.count {
      if cursor >= chars.count {
        result.append("")
        continue
      }
      // 跳过行首多余空格
      while cursor < chars.count, chars[cursor] == " " {
        cursor += 1
      }
      if cursor >= chars.count {
        result.append("")
        continue
      }
      // 最后一行承接全部剩余译文（由渲染层做安全字号或微扩防截断）
      if lineIdx == lineWidths.count - 1 {
        result.append(String(chars[cursor..<chars.count]))
        cursor = chars.count
        continue
      }

      let maxW = max(12, lineWidths[lineIdx])
      var lo = cursor + 1
      var hi = chars.count
      var bestEnd = cursor + 1
      while lo <= hi {
        let mid = (lo + hi) / 2
        let candidate = String(chars[cursor..<mid])
        if measureWidth(candidate) <= maxW {
          bestEnd = mid
          lo = mid + 1
        } else {
          hi = mid - 1
        }
      }
      // 尽量避免把行尾标点孤立挤到下一行开头
      if bestEnd < chars.count, isClosingOrPausePunctuation(chars[bestEnd]), bestEnd + 1 <= chars.count {
        let withPunct = String(chars[cursor..<(bestEnd + 1)])
        if measureWidth(withPunct) <= maxW + 14 {
          bestEnd += 1
        }
      }
      result.append(String(chars[cursor..<bestEnd]).trimmingCharacters(in: .whitespaces))
      cursor = bestEnd
    }

    return result
  }

  private static func isClosingOrPausePunctuation(_ ch: Character) -> Bool {
    ch == "，" || ch == "。" || ch == "、" || ch == "；" || ch == "："
      || ch == "！" || ch == "？" || ch == "," || ch == "." || ch == ")" || ch == "）"
  }

  /// 拼接全部译文用于一键复制
  static func joinAllTranslations(from blocks: [ScreenshotTranslatedBlock]) -> String {
    blocks
      .map { $0.translatedText.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
      .joined(separator: "\n")
  }
}
