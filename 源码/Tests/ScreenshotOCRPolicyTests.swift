// Copyright 2026 Toolbox. All rights reserved.
//
// ScreenshotOCRPolicyTests.swift
// 截图本地 OCR 语言白名单、排序排版与跨行划选定位门禁

import CoreGraphics
import Foundation

private func assertEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String) {
  if actual != expected {
    fputs("FAIL: \(message) — expected \(expected), got \(actual)\n", stderr)
    exit(1)
  }
}

private func assertTrue(_ cond: Bool, _ message: String) {
  if !cond {
    fputs("FAIL: \(message)\n", stderr)
    exit(1)
  }
}

private func makeFakeLine(_ text: String, originX: CGFloat, y: CGFloat, charW: CGFloat = 0.04, h: CGFloat = 0.05) -> ScreenshotOCRLine {
  var chars: [ScreenshotOCRCharBox] = []
  var x = originX
  for ch in text {
    chars.append(ScreenshotOCRCharBox(character: String(ch), boundingBox: CGRect(x: x, y: y, width: charW, height: h)))
    x += charW
  }
  let fullBox = CGRect(x: originX, y: y, width: CGFloat(text.count) * charW, height: h)
  return ScreenshotOCRLine(text: text, boundingBox: fullBox, chars: chars)
}

@main
enum ScreenshotOCRPolicyTests {
  static func main() {
    // 1. 严格锁定仅此三种语言，防止误启用全语言自动探测拖慢冷启动
    assertEqual(
      ScreenshotOCRPolicy.recognitionLanguages,
      ["zh-Hans", "zh-Hant", "en-US"],
      "识别语言必须严格限定为简繁中与美式英文"
    )

    // 2. 多行与同行阅读顺序排序与整段拼接
    let lineRight = makeFakeLine("World", originX: 0.45, y: 0.80)
    let lineBottom = makeFakeLine("第二行内容", originX: 0.10, y: 0.50)
    let lineLeft = makeFakeLine("Hello", originX: 0.10, y: 0.805)
    let sorted = ScreenshotOCRPolicy.sortLines([lineRight, lineBottom, lineLeft])
    assertEqual(sorted.map(\.text), ["Hello", "World", "第二行内容"], "应按从上到下、同行从左到右排序")
    assertEqual(ScreenshotOCRPolicy.joinAllText(from: sorted), "Hello World\n第二行内容", "全文拼接应保留同行空格与换行")

    // 3. 逐字符命中与跨行划选（包括反向划选）
    let p1 = ScreenshotOCRPolicy.hitTest(lines: sorted, pointNorm: CGPoint(x: 0.145, y: 0.82))
    assertEqual(p1, ScreenshotOCRTextPos(lineIndex: 0, charIndex: 1), "应命中 Hello 的第 1 个字符 e")

    let forwardRange = ScreenshotOCRTextRange(
      anchor: ScreenshotOCRTextPos(lineIndex: 0, charIndex: 2), // "llo"
      focus: ScreenshotOCRTextPos(lineIndex: 2, charIndex: 1)   // "第二"
    )
    assertEqual(
      ScreenshotOCRPolicy.selectedText(in: sorted, range: forwardRange),
      "llo World\n第二",
      "跨行划选应精准抽取局部字符并保留格式"
    )

    // 反向从下往上拖选结果应与正向一致
    let reverseRange = ScreenshotOCRTextRange(anchor: forwardRange.focus, focus: forwardRange.anchor)
    assertEqual(
      ScreenshotOCRPolicy.selectedText(in: sorted, range: reverseRange),
      "llo World\n第二",
      "反向拖选结果应一致"
    )

    let highlights = ScreenshotOCRPolicy.selectedHighlightBoxes(in: sorted, range: forwardRange)
    assertEqual(highlights.count, 3, "跨三段选区应生成 3 个连续行高亮框")
    assertTrue(highlights[0].minX > lineLeft.boundingBox.minX, "首行高亮框起点应从第 2 字符开始")

    // 4. 回归门禁：单字符闭合区间（anchor == focus，即 lo == hi）绝不能因 (lo+1)...hi 触发 SIGTRAP 闪退
    let singlePos = ScreenshotOCRTextPos(lineIndex: 0, charIndex: 1)
    let singleRange = ScreenshotOCRTextRange(anchor: singlePos, focus: singlePos)
    assertEqual(
      ScreenshotOCRPolicy.selectedText(in: sorted, range: singleRange),
      "e",
      "单字符选区应精准返回该字符"
    )
    let singleHighlights = ScreenshotOCRPolicy.selectedHighlightBoxes(in: sorted, range: singleRange)
    assertEqual(singleHighlights.count, 1, "单字符选区应安全生成 1 个高亮框且不越界")
    assertEqual(singleHighlights[0], sorted[0].chars[1].boundingBox, "单字符高亮框应精确等于该字符矩形")

    print("SCREENSHOT_OCR_POLICY_OK")
  }
}
