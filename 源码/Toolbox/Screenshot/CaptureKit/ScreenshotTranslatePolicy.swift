// Copyright 2026 Toolbox. All rights reserved.
//
// ScreenshotTranslatePolicy.swift
// 截图本地英译中纯逻辑：英文内容判定、自然段落聚类合并与译文块状态排版

import CoreGraphics
import Foundation

/// 待翻译的英文段落块（归一化坐标：原点左下，y 向上，与 Vision / AppKit 一致）
struct ScreenshotTranslateBlock: Equatable {
  let id: String
  let sourceText: String
  let boundingBox: CGRect
  let lineCount: Int
  /// 估算的单行参考高度（归一化），用于原位渲染时推导初始字号
  let lineHeight: CGFloat
}

/// 翻译完成后的原位展示块
struct ScreenshotTranslatedBlock: Equatable {
  let id: String
  let sourceText: String
  let translatedText: String
  let boundingBox: CGRect
  let lineCount: Int
  let lineHeight: CGFloat
}

enum ScreenshotTranslatePolicy {

  /// 判断单行 OCR 文本是否包含值得翻译的英文内容
  /// - 规则：
  ///   1. 过滤纯数字、纯符号与单个散落字母（至少存在一个长度 >= 2 的英文单词 `[A-Za-z]{2,}`）。
  ///   2. 若含汉字（CJK），仅当英文内容占主导时才纳入（英文单词 >= 2 且 ASCII 字母数 > 汉字数），
  ///      避免把「已保存 PNG 文件」这类中文 UI 句子拿去误翻译。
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

  /// 从 OCR 行集合中筛选英文行并按空间排版聚合成自然段落，提升机器翻译连贯度并减少贴框碎片
  static func buildBlocks(from rawLines: [ScreenshotOCRLine]) -> [ScreenshotTranslateBlock] {
    let sorted = ScreenshotOCRPolicy.sortLines(rawLines)
    let englishLines = sorted.filter { isEnglishLine($0.text) }
    guard !englishLines.isEmpty else { return [] }

    struct WorkingGroup {
      var texts: [String]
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

      if let lastIdx = groups.indices.last,
         shouldMerge(prevText: groups[lastIdx].texts.last ?? "",
                     prevBox: groups[lastIdx].lastLineBox,
                     currText: cleanedText,
                     currBox: lineBox) {
        groups[lastIdx].texts.append(cleanedText)
        groups[lastIdx].box = groups[lastIdx].box.union(lineBox)
        groups[lastIdx].lastLineBox = lineBox
        groups[lastIdx].lineCount += 1
        groups[lastIdx].maxLineHeight = max(groups[lastIdx].maxLineHeight, lineBox.height)
      } else {
        groups.append(WorkingGroup(
          texts: [cleanedText],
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
        lineHeight: g.maxLineHeight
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
      // 行尾连字符断词（如 "trans-\nlation" → "translation"）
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

  /// 判断当前行是否应并入上一段落
  private static func shouldMerge(
    prevText: String,
    prevBox: CGRect,
    currText: String,
    currBox: CGRect
  ) -> Bool {
    // 1. 若垂直方向高度大幅重叠，说明是同行左右两列（分栏/表格），绝不合并
    let overlapY = min(prevBox.maxY, currBox.maxY) - max(prevBox.minY, currBox.minY)
    let minH = max(0.0001, min(prevBox.height, currBox.height))
    if overlapY > minH * 0.45 {
      return false
    }

    // 2. 行高应接近同一排版层级（标题与正文不混并）
    let maxH = max(prevBox.height, currBox.height)
    if maxH / minH > 1.45 {
      return false
    }

    // 3. 垂直间距在正常段内行距范围（归一化坐标 y 向上，curr 在 prev 下方）
    let avgH = (prevBox.height + currBox.height) * 0.5
    let verticalGap = prevBox.minY - currBox.maxY
    guard verticalGap >= -avgH * 0.25, verticalGap <= avgH * 0.85 else {
      return false
    }

    // 4. 水平位置应存在左对齐、居中对齐或明显的横向交集
    let alignTol = max(0.035, avgH * 1.8)
    let leftAligned = abs(prevBox.minX - currBox.minX) <= alignTol
    let centerAligned = abs(prevBox.midX - currBox.midX) <= alignTol
    let horizOverlap = min(prevBox.maxX, currBox.maxX) > max(prevBox.minX, currBox.minX)
    guard leftAligned || centerAligned || horizOverlap else {
      return false
    }

    // 5. 防止把竖向排列的独立短菜单/按钮标签（如 "Home" / "Settings" / "Profile"）误合并
    if isStandaloneShortLabel(prevText) && isStandaloneShortLabel(currText) {
      return false
    }

    // 6. 上一行以句末标点结束且行宽明显偏短（说明已主动换段），不强行并入下一段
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

  /// 拼接全部译文用于一键复制
  static func joinAllTranslations(from blocks: [ScreenshotTranslatedBlock]) -> String {
    blocks
      .map { $0.translatedText.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
      .joined(separator: "\n")
  }
}
