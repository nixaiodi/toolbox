// Copyright 2026 Toolbox. All rights reserved.
//
// ScreenshotTranslatePolicyTests.swift
// 截图英文过滤、段落聚类合并、像素取色坐标/主色聚类与按行分配门禁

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

private func makeLine(_ text: String, x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat = 0.03) -> ScreenshotOCRLine {
  let chars = text.enumerated().map { idx, ch in
    let cw = w / CGFloat(max(1, text.count))
    return ScreenshotOCRCharBox(
      character: String(ch),
      boundingBox: CGRect(x: x + CGFloat(idx) * cw, y: y, width: cw, height: h)
    )
  }
  return ScreenshotOCRLine(
    text: text,
    boundingBox: CGRect(x: x, y: y, width: w, height: h),
    chars: chars
  )
}

@main
enum ScreenshotTranslatePolicyTests {
  static func main() {
    // 1. 英文行过滤规则
    assertTrue(ScreenshotTranslatePolicy.isEnglishLine("Hello world"), "纯英文句子应识别为英文")
    assertTrue(ScreenshotTranslatePolicy.isEnglishLine("Settings"), "单个多字母英文单词应识别为英文")
    assertTrue(!ScreenshotTranslatePolicy.isEnglishLine("这是一段中文说明"), "纯中文应跳过")
    assertTrue(!ScreenshotTranslatePolicy.isEnglishLine("已导出 PNG 图片"), "中文为主仅含单个缩写词应跳过")
    assertTrue(!ScreenshotTranslatePolicy.isEnglishLine("2026-12-09 10:00"), "纯数字日期应跳过")
    assertTrue(!ScreenshotTranslatePolicy.isEnglishLine("A"), "单字母符号应跳过")

    // 2. 连续英文自然段合并 + 子行锚点保留
    let p1 = makeLine("Click the trans-", x: 0.10, y: 0.80, w: 0.40, h: 0.03)
    let p2 = makeLine("late button next to OCR", x: 0.10, y: 0.758, w: 0.42, h: 0.03)
    let p3 = makeLine("to view Chinese text.", x: 0.10, y: 0.716, w: 0.36, h: 0.03)
    let blocks = ScreenshotTranslatePolicy.buildBlocks(from: [p3, p1, p2])
    assertEqual(blocks.count, 1, "同段三行英文应聚合成 1 个段落块")
    assertEqual(
      blocks[0].sourceText,
      "Click the translate button next to OCR to view Chinese text.",
      "断词连字符应无空格拼合，其余行按空格合并"
    )
    assertEqual(blocks[0].lineCount, 3, "段落块应记录合并行数")
    assertEqual(blocks[0].lineAnchors.count, 3, "段落块应保留每行原始坐标锚点供原地细粒度覆盖")
    assertTrue(abs(blocks[0].boundingBox.maxY - 0.83) < 0.001, "合并框顶边应覆盖首行")
    assertTrue(abs(blocks[0].boundingBox.minY - 0.716) < 0.001, "合并框底边应覆盖末行")

    // 3. 同行左右分栏绝不合并
    let leftCol = makeLine("Left column item", x: 0.10, y: 0.60, w: 0.25, h: 0.03)
    let rightCol = makeLine("Right column item", x: 0.55, y: 0.60, w: 0.25, h: 0.03)
    let colBlocks = ScreenshotTranslatePolicy.buildBlocks(from: [leftCol, rightCol])
    assertEqual(colBlocks.count, 2, "同行左右分栏应各自独立保持 2 块")

    // 4. 竖向排列的独立短菜单标签不误合并
    let m1 = makeLine("Home", x: 0.10, y: 0.50, w: 0.08, h: 0.03)
    let m2 = makeLine("Settings", x: 0.10, y: 0.458, w: 0.10, h: 0.03)
    let m3 = makeLine("Profile", x: 0.10, y: 0.416, w: 0.09, h: 0.03)
    let menuBlocks = ScreenshotTranslatePolicy.buildBlocks(from: [m1, m2, m3])
    assertEqual(menuBlocks.count, 3, "竖排短菜单标签应各自独立贴框")

    // 5. 标题与正文（字号差异 > 1.45）不误合并
    let title = makeLine("Overview", x: 0.10, y: 0.35, w: 0.22, h: 0.06)
    let body = makeLine("This section introduces details.", x: 0.10, y: 0.30, w: 0.40, h: 0.03)
    let titleBodyBlocks = ScreenshotTranslatePolicy.buildBlocks(from: [title, body])
    assertEqual(titleBodyBlocks.count, 2, "大标题与小正文不应合并为同一翻译框")

    // 6. 边框采样像素坐标转换（Vision 左下原点 -> CGImage 左上原点）
    let topHalfNorm = CGRect(x: 0.1, y: 0.8, width: 0.5, height: 0.1) // 位于图像顶部 10%..20%
    let coords = ScreenshotTranslatePolicy.borderSampleCoordinates(normBox: topHalfNorm, imageWidth: 1000, imageHeight: 1000)
    assertTrue(!coords.isEmpty, "应生成边框采样点")
    assertTrue(coords.allSatisfy { $0.x >= 0 && $0.x < 1000 && $0.y >= 0 && $0.y < 1000 }, "采样坐标不得越界")
    assertTrue(coords.allSatisfy { $0.y <= 210 }, "顶部文字框在左上原点 CGImage 中 y 坐标应位于上方 (<210)")

    // 7. 背景主色聚类（少数线条干扰不污染纯白/深色底，并自动选择深浅文字）
    let white = ScreenshotTranslateRGB(r: 1.0, g: 1.0, b: 1.0)
    let borderNoise = ScreenshotTranslateRGB(r: 0.05, g: 0.35, b: 0.85)
    let whiteSamples = Array(repeating: white, count: 24) + Array(repeating: borderNoise, count: 4)
    let lightStyle = ScreenshotTranslatePolicy.dominantBackgroundStyle(samples: whiteSamples)
    assertTrue(lightStyle.background.r > 0.95 && !lightStyle.isComplexBackground, "白底加少量边线干扰应识别为纯白简单背景")
    assertTrue(lightStyle.foreground.relativeLuminance < 0.2, "浅背景应自动配深色文字")

    let dark = ScreenshotTranslateRGB(r: 0.12, g: 0.12, b: 0.14)
    let darkStyle = ScreenshotTranslatePolicy.dominantBackgroundStyle(samples: Array(repeating: dark, count: 20))
    assertTrue(darkStyle.foreground.relativeLuminance > 0.85, "深背景应自动配浅白文字")

    let rainbow = (0..<12).map { idx in
      ScreenshotTranslateRGB(r: CGFloat(idx) / 11.0, g: CGFloat((idx * 5) % 11) / 11.0, b: 0.3)
    }
    let complexStyle = ScreenshotTranslatePolicy.dominantBackgroundStyle(samples: rainbow)
    assertTrue(complexStyle.isComplexBackground, "多色杂乱背景应标记为复杂背景启用局部模糊兜底")

    // 8. 按行宽度顺次分流填充（中文短时末行自然留白，长时完整流入下几行）
    let distributed = ScreenshotTranslatePolicy.distributeTextByLineWidths(
      "点击识别按钮旁的翻译图标。",
      lineWidths: [72, 72, 72],
      measureWidth: { CGFloat($0.count) * 12 } // 每行约装 6 字
    )
    assertEqual(distributed.count, 3, "输出行槽位数应与原行数一致")
    assertEqual(distributed.joined(), "点击识别按钮旁的翻译图标。", "拆分后总文本应无损一致")
    assertTrue(distributed[2].isEmpty, "两行已写完时第三行应留空，仅擦除原英文")

    // 9. 译文汇总复制格式
    let translated = [
      ScreenshotTranslatedBlock(id: "0", sourceText: "A", translatedText: "第一段译文", boundingBox: .zero, lineCount: 1, lineHeight: 0.03, lineAnchors: [], blockStyle: nil),
      ScreenshotTranslatedBlock(id: "1", sourceText: "B", translatedText: "  ", boundingBox: .zero, lineCount: 1, lineHeight: 0.03, lineAnchors: [], blockStyle: nil),
      ScreenshotTranslatedBlock(id: "2", sourceText: "C", translatedText: "第二段译文", boundingBox: .zero, lineCount: 1, lineHeight: 0.03, lineAnchors: [], blockStyle: nil),
    ]
    assertEqual(
      ScreenshotTranslatePolicy.joinAllTranslations(from: translated),
      "第一段译文\n第二段译文",
      "译文拼接应跳过空白项并用换行分隔"
    )

    print("ScreenshotTranslatePolicyTests passed!")
  }
}
