// Copyright 2026 Toolbox. All rights reserved.
//
// ScreenshotOCRPolicy.swift
// 截图本地 OCR 语言白名单、阅读顺序排版、字符定位与跨行划选纯逻辑

import CoreGraphics
import Foundation

/// 单个字符及其在选区图像中的归一化矩形（原点在左下角，y 向上）
struct ScreenshotOCRCharBox: Equatable {
  let character: String
  let boundingBox: CGRect
}

/// 一行识别结果（包含整行矩形与逐字符精确框）
struct ScreenshotOCRLine: Equatable {
  let text: String
  let boundingBox: CGRect
  let chars: [ScreenshotOCRCharBox]
}

/// 字符级选区定位点
struct ScreenshotOCRTextPos: Equatable, Comparable {
  let lineIndex: Int
  let charIndex: Int

  static func < (lhs: ScreenshotOCRTextPos, rhs: ScreenshotOCRTextPos) -> Bool {
    if lhs.lineIndex != rhs.lineIndex {
      return lhs.lineIndex < rhs.lineIndex
    }
    return lhs.charIndex < rhs.charIndex
  }
}

/// 跨行文本选区范围（闭区间）
struct ScreenshotOCRTextRange: Equatable {
  let anchor: ScreenshotOCRTextPos
  let focus: ScreenshotOCRTextPos

  var ordered: (start: ScreenshotOCRTextPos, end: ScreenshotOCRTextPos) {
    anchor <= focus ? (anchor, focus) : (focus, anchor)
  }
}

enum ScreenshotOCRPolicy {

  /// 严格锁定的识别语言列表（避免全语种自动探测首次冷启动 40s 延迟）
  static let recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]

  /// 校验字符框是否为有效的有限归一化矩形（过滤 Apple Vision 对空格返回的 (0, 1, 0, 0) 等哨兵框）
  static func isValidCharBox(_ box: CGRect, within lineBox: CGRect? = nil) -> Bool {
    guard !box.isNull, !box.isInfinite,
          !box.minX.isNaN, !box.minY.isNaN,
          !box.width.isNaN, !box.height.isNaN,
          box.width > 0.0001, box.height > 0.0001 else {
      return false
    }
    if let lineBox, !lineBox.isNull, !lineBox.isInfinite {
      let tolerant = lineBox.insetBy(dx: -0.05, dy: -0.05)
      if !tolerant.intersects(box) {
        return false
      }
    }
    return true
  }

  /// 判定观测框是否为竖排文本（如竖排中文书页/侧边栏，高显著大于宽且至少 2 字）
  static func isVerticalLine(_ box: CGRect, charCount: Int) -> Bool {
    charCount >= 2 && box.height > box.width * 1.4
  }

  /// 对整行原始字符框做异常值清理与几何插值（兼顾横排 X 间隙与竖排 Y 间隙插值）
  static func repairCharBoxes(_ rawBoxes: [CGRect?], lineBoundingBox lineBox: CGRect) -> [CGRect] {
    guard !rawBoxes.isEmpty else { return [] }
    var result: [CGRect?] = rawBoxes.map { box in
      guard let box, isValidCharBox(box, within: lineBox) else { return nil }
      return box
    }
    let vertical = isVerticalLine(lineBox, charCount: rawBoxes.count)

    let validIndices = result.indices.filter { result[$0] != nil }
    guard !validIndices.isEmpty else {
      // 极端兜底：整行没有单字框，按字符数沿主轴等分 lineBoundingBox
      let count = CGFloat(rawBoxes.count)
      if vertical {
        let stepH = max(0.001, lineBox.height / count)
        let safeW = max(0.001, lineBox.width)
        return (0..<rawBoxes.count).map { idx in
          CGRect(
            x: lineBox.minX,
            y: lineBox.maxY - CGFloat(idx + 1) * stepH,
            width: safeW,
            height: stepH
          )
        }
      } else {
        let stepW = max(0.001, lineBox.width / count)
        let safeH = max(0.001, lineBox.height)
        return (0..<rawBoxes.count).map { idx in
          CGRect(
            x: lineBox.minX + CGFloat(idx) * stepW,
            y: lineBox.minY,
            width: stepW,
            height: safeH
          )
        }
      }
    }

    var i = 0
    while i < result.count {
      if result[i] != nil {
        i += 1
        continue
      }
      let runStart = i
      while i < result.count, result[i] == nil {
        i += 1
      }
      let runEnd = i // 不含
      let runCount = runEnd - runStart

      let prevBox = runStart > 0 ? result[runStart - 1] : nil
      let nextBox = runEnd < result.count ? result[runEnd] : nil

      if vertical {
        switch (prevBox, nextBox) {
        case let (p?, n?):
          let xMin = min(p.minX, n.minX)
          let xMax = max(p.maxX, n.maxX)
          let w = max(0.002, xMax - xMin)
          let gap = p.minY - n.maxY
          if gap > 0.0005 {
            let step = gap / CGFloat(runCount)
            for k in 0..<runCount {
              result[runStart + k] = CGRect(
                x: xMin,
                y: p.minY - CGFloat(k + 1) * step,
                width: w,
                height: step
              )
            }
          } else {
            let h = min(0.004, max(0.001, min(p.height, n.height) * 0.25))
            for k in 0..<runCount {
              result[runStart + k] = CGRect(x: xMin, y: p.minY - h * 0.5, width: w, height: h)
            }
          }
        case let (p?, nil):
          let h = min(0.012, max(0.002, p.height * 0.45))
          for k in 0..<runCount {
            result[runStart + k] = CGRect(
              x: p.minX,
              y: max(0, p.minY - CGFloat(k + 1) * h),
              width: max(0.002, p.width),
              height: h
            )
          }
        case let (nil, n?):
          let h = min(0.012, max(0.002, n.height * 0.45))
          for k in 0..<runCount {
            result[runStart + k] = CGRect(
              x: n.minX,
              y: n.maxY + CGFloat(runCount - 1 - k) * h,
              width: max(0.002, n.width),
              height: h
            )
          }
        case (nil, nil):
          break
        }
      } else {
        switch (prevBox, nextBox) {
        case let (p?, n?):
          let yMin = min(p.minY, n.minY)
          let yMax = max(p.maxY, n.maxY)
          let h = max(0.002, yMax - yMin)
          let gap = n.minX - p.maxX
          if gap > 0.0005 {
            let step = gap / CGFloat(runCount)
            for k in 0..<runCount {
              result[runStart + k] = CGRect(
                x: p.maxX + CGFloat(k) * step,
                y: yMin,
                width: step,
                height: h
              )
            }
          } else {
            let w = min(0.004, max(0.001, min(p.width, n.width) * 0.25))
            for k in 0..<runCount {
              result[runStart + k] = CGRect(
                x: p.maxX - w * 0.5,
                y: yMin,
                width: w,
                height: h
              )
            }
          }
        case let (p?, nil):
          let w = min(0.012, max(0.002, p.width * 0.45))
          for k in 0..<runCount {
            result[runStart + k] = CGRect(
              x: p.maxX + CGFloat(k) * w,
              y: p.minY,
              width: w,
              height: max(0.002, p.height)
            )
          }
        case let (nil, n?):
          let w = min(0.012, max(0.002, n.width * 0.45))
          for k in 0..<runCount {
            let offset = CGFloat(runCount - k) * w
            result[runStart + k] = CGRect(
              x: max(0, n.minX - offset),
              y: n.minY,
              width: w,
              height: max(0.002, n.height)
            )
          }
        case (nil, nil):
          break
        }
      }
    }

    return result.map { $0 ?? lineBox }
  }

  /// 判定两行观测是否处于同一视觉行（中心 y 差距不超过较小行高的 55%）
  static func areSameVisualLine(_ a: CGRect, _ b: CGRect) -> Bool {
    let minHeight = max(0.001, min(a.height, b.height))
    return abs(a.midY - b.midY) <= minHeight * 0.55
  }

  /// 按视觉阅读顺序排好行列表：从上到下（midY 降序），同行从左到右（minX 升序）
  static func sortLines(_ rawLines: [ScreenshotOCRLine]) -> [ScreenshotOCRLine] {
    let valid = rawLines.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !$0.chars.isEmpty }
    guard !valid.isEmpty else { return [] }

    let ySorted = valid.sorted { lhs, rhs in
      if abs(lhs.boundingBox.midY - rhs.boundingBox.midY) > 0.0001 {
        return lhs.boundingBox.midY > rhs.boundingBox.midY
      }
      return lhs.boundingBox.minX < rhs.boundingBox.minX
    }

    var groups: [[ScreenshotOCRLine]] = []
    for line in ySorted {
      if var last = groups.last, let anchor = last.first,
         areSameVisualLine(anchor.boundingBox, line.boundingBox) {
        last.append(line)
        groups[groups.count - 1] = last
      } else {
        groups.append([line])
      }
    }

    return groups.flatMap { group in
      group.sorted { $0.boundingBox.minX < $1.boundingBox.minX }
    }
  }

  /// 将整组识别行拼接成完整文本（同行空格拼接、换行 \n 拼接）
  static func joinAllText(from lines: [ScreenshotOCRLine]) -> String {
    guard !lines.isEmpty else { return "" }
    var groups: [[ScreenshotOCRLine]] = []
    for line in lines {
      if var last = groups.last, let anchor = last.first,
         areSameVisualLine(anchor.boundingBox, line.boundingBox) {
        last.append(line)
        groups[groups.count - 1] = last
      } else {
        groups.append([line])
      }
    }
    return groups.map { row in
      row.sorted { $0.boundingBox.minX < $1.boundingBox.minX }
        .map(\.text)
        .joined(separator: " ")
    }.joined(separator: "\n")
  }

  /// 命中某一点（选区内归一化坐标，左下角原点）对应的行和字符索引
  /// - Parameter maxSnapDistance: 当拖拽游标稍微偏离行矩形时的吸附容差
  static func hitTest(
    lines: [ScreenshotOCRLine],
    pointNorm: CGPoint,
    maxSnapDistance: CGFloat = 0.06
  ) -> ScreenshotOCRTextPos? {
    guard !lines.isEmpty else { return nil }

    // 1. 优先命中所在行：距离该行竖直+水平边缘最近
    var bestLineIndex: Int?
    var bestLineDist = CGFloat.greatestFiniteMagnitude
    for (idx, line) in lines.enumerated() {
      let r = line.boundingBox
      let dx = max(0, max(r.minX - pointNorm.x, pointNorm.x - r.maxX))
      let dy = max(0, max(r.minY - pointNorm.y, pointNorm.y - r.maxY))
      // 竖直偏离权重更高，确保跨行拖选不跳错行
      let dist = hypot(dx, dy * 1.6)
      if dist < bestLineDist {
        bestLineDist = dist
        bestLineIndex = idx
      }
    }
    guard let lineIdx = bestLineIndex, bestLineDist <= maxSnapDistance else {
      return nil
    }

    let chars = lines[lineIdx].chars
    guard !chars.isEmpty else { return nil }

    // 2. 在命中行内按主轴定位最近字符（横排比 X，竖排比 Y）
    let vertical = isVerticalLine(lines[lineIdx].boundingBox, charCount: chars.count)
    var bestCharIdx = 0
    var bestCharDist = CGFloat.greatestFiniteMagnitude
    for (ci, c) in chars.enumerated() {
      let d = vertical
        ? abs(c.boundingBox.midY - pointNorm.y)
        : abs(c.boundingBox.midX - pointNorm.x)
      if d < bestCharDist {
        bestCharDist = d
        bestCharIdx = ci
      }
    }
    return ScreenshotOCRTextPos(lineIndex: lineIdx, charIndex: bestCharIdx)
  }

  /// 计算选中范围内的纯文本（按阅读顺序拼接跨行换行符）
  static func selectedText(in lines: [ScreenshotOCRLine], range: ScreenshotOCRTextRange) -> String {
    let (start, end) = range.ordered
    guard lines.indices.contains(start.lineIndex), lines.indices.contains(end.lineIndex) else {
      return ""
    }

    var chunks: [(line: ScreenshotOCRLine, text: String)] = []
    for li in start.lineIndex...end.lineIndex {
      let line = lines[li]
      guard !line.chars.isEmpty else { continue }
      let lo = (li == start.lineIndex) ? max(0, min(start.charIndex, line.chars.count - 1)) : 0
      let hi = (li == end.lineIndex) ? max(0, min(end.charIndex, line.chars.count - 1)) : (line.chars.count - 1)
      guard lo <= hi else { continue }
      let piece = line.chars[lo...hi].map(\.character).joined()
      if !piece.isEmpty {
        chunks.append((line, piece))
      }
    }
    guard !chunks.isEmpty else { return "" }

    // 同视觉行内片段以空格分隔，跨视觉行以换行分隔
    var out = chunks[0].text
    for i in 1..<chunks.count {
      let prev = chunks[i - 1].line
      let curr = chunks[i].line
      if areSameVisualLine(prev.boundingBox, curr.boundingBox) {
        out += " " + chunks[i].text
      } else {
        out += "\n" + chunks[i].text
      }
    }
    return out
  }

  /// 计算选中范围在每一行上的合并高亮矩形（归一化坐标），绘制流畅连续选区背景
  static func selectedHighlightBoxes(in lines: [ScreenshotOCRLine], range: ScreenshotOCRTextRange) -> [CGRect] {
    let (start, end) = range.ordered
    guard lines.indices.contains(start.lineIndex), lines.indices.contains(end.lineIndex) else {
      return []
    }

    var boxes: [CGRect] = []
    for li in start.lineIndex...end.lineIndex {
      let line = lines[li]
      guard !line.chars.isEmpty else { continue }
      let lo = (li == start.lineIndex) ? max(0, min(start.charIndex, line.chars.count - 1)) : 0
      let hi = (li == end.lineIndex) ? max(0, min(end.charIndex, line.chars.count - 1)) : (line.chars.count - 1)
      guard lo <= hi else { continue }
      var unionRect: CGRect?
      for ci in lo...hi {
        let box = line.chars[ci].boundingBox
        guard isValidCharBox(box, within: line.boundingBox) else { continue }
        unionRect = unionRect.map { $0.union(box) } ?? box
      }
      if let validRect = unionRect {
        boxes.append(validRect)
      } else if isValidCharBox(line.boundingBox) {
        boxes.append(line.boundingBox)
      }
    }
    return boxes
  }
}
