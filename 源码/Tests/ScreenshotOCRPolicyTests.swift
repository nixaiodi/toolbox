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

    // 5. 回归门禁：Apple Vision 对空格返回的 (0, 1, 0, 0) 哨兵框绝不能把蓝框拉到选区左上角
    let lineText = "• ./build.sh run"
    let originY: CGFloat = 0.37
    let charH: CGFloat = 0.025
    let charW: CGFloat = 0.015
    var rawBoxes: [CGRect?] = []
    var validChars: [ScreenshotOCRCharBox] = []
    for (idx, ch) in lineText.enumerated() {
      let x = 0.33 + CGFloat(idx) * charW
      let box: CGRect
      if ch == " " {
        // 真实复现 Apple Vision 返回的哨兵点 (0, 1, 0, 0)
        box = CGRect(x: 0.0, y: 1.0, width: 0.0, height: 0.0)
      } else {
        box = CGRect(x: x, y: originY, width: charW * 0.9, height: charH)
      }
      rawBoxes.append(box)
      validChars.append(ScreenshotOCRCharBox(character: String(ch), boundingBox: box))
    }
    let cmdLineBox = CGRect(x: 0.33, y: originY, width: CGFloat(lineText.count) * charW, height: charH)
    let repaired = ScreenshotOCRPolicy.repairCharBoxes(rawBoxes, lineBoundingBox: cmdLineBox)
    assertEqual(repaired.count, lineText.count, "修复后字符框总数应与原文本等长")
    assertTrue(repaired[1].minX > 0.33 && repaired[1].minY >= originY - 0.001 && repaired[1].maxY <= originY + charH + 0.001,
               "第1处空格应插值在相邻两字符之间，绝不能位于 (0, 1)")
    assertTrue(repaired[12].minX > 0.45 && repaired[12].maxY <= originY + charH + 0.001,
               "第2处空格应插值在 '.sh' 与 'run' 之间，绝不能位于 (0, 1)")

    let repairedLine = ScreenshotOCRLine(
      text: lineText,
      boundingBox: cmdLineBox,
      chars: zip(lineText, repaired).map { ScreenshotOCRCharBox(character: String($0), boundingBox: $1) }
    )
    let cmdRange = ScreenshotOCRTextRange(
      anchor: ScreenshotOCRTextPos(lineIndex: 0, charIndex: 0),
      focus: ScreenshotOCRTextPos(lineIndex: 0, charIndex: lineText.count - 1)
    )
    let cmdBoxes = ScreenshotOCRPolicy.selectedHighlightBoxes(in: [repairedLine], range: cmdRange)
    assertEqual(cmdBoxes.count, 1, "单行含空格整行选区应产生 1 个紧贴框")
    assertTrue(cmdBoxes[0].minX >= 0.329 && cmdBoxes[0].maxY <= originY + charH + 0.001,
               "含空格高亮框绝不可拉向左上角 (0, 1)")

    // 即使在未经修复的哨兵字符框中调用 selectedHighlightBoxes，也必须具备第二层防御
    let dirtyLine = ScreenshotOCRLine(text: lineText, boundingBox: cmdLineBox, chars: validChars)
    let dirtyBoxes = ScreenshotOCRPolicy.selectedHighlightBoxes(in: [dirtyLine], range: cmdRange)
    assertEqual(dirtyBoxes.count, 1, "未修复数据输入时高亮框兜底数量应为 1")
    assertTrue(dirtyBoxes[0].minX >= 0.329 && dirtyBoxes[0].maxY <= originY + charH + 0.001,
               "selectedHighlightBoxes 第二层防御必须过滤哨兵框")

    // 鼠标停在空格区域上时应能正确命中空格（而不是跑到 x=0.0）
    let spacePos = ScreenshotOCRPolicy.hitTest(lines: [repairedLine], pointNorm: CGPoint(x: repaired[12].midX, y: originY + charH * 0.5))
    assertEqual(spacePos, ScreenshotOCRTextPos(lineIndex: 0, charIndex: 12), "空格区应精确命中该空格索引")

    // 6. 竖排文本插值与 midY 命中测试
    let vBox = CGRect(x: 0.20, y: 0.30, width: 0.04, height: 0.30)
    let vRaw: [CGRect?] = [
      CGRect(x: 0.20, y: 0.54, width: 0.04, height: 0.05),
      CGRect(x: 0.0, y: 1.0, width: 0.0, height: 0.0), // 空格哨兵
      CGRect(x: 0.20, y: 0.42, width: 0.04, height: 0.05),
    ]
    let vRepaired = ScreenshotOCRPolicy.repairCharBoxes(vRaw, lineBoundingBox: vBox)
    assertEqual(vRepaired.count, 3, "竖排字符框数应一致")
    assertTrue(vRepaired[1].minY >= 0.469 && vRepaired[1].maxY <= 0.541 && abs(vRepaired[1].minX - 0.20) < 0.01,
               "竖排空格应垂直插值于上下两字之间")
    let vLine = ScreenshotOCRLine(
      text: "天 地",
      boundingBox: vBox,
      chars: zip("天 地", vRepaired).map { ScreenshotOCRCharBox(character: String($0), boundingBox: $1) }
    )
    let vHit = ScreenshotOCRPolicy.hitTest(lines: [vLine], pointNorm: CGPoint(x: 0.22, y: 0.44))
    assertEqual(vHit, ScreenshotOCRTextPos(lineIndex: 0, charIndex: 2), "竖排应按 midY 精准命中下方字符")

    print("SCREENSHOT_OCR_POLICY_OK")
  }
}
