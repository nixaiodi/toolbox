// Copyright 2026 Toolbox. All rights reserved.
//
// ScreenshotOCRPolicyTests.swift
// 截图本地 OCR 语言白名单与文本行排序拼接门禁

import CoreGraphics
import Foundation

private func assertEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String) {
  if actual != expected {
    fputs("FAIL: \(message) — expected \(expected), got \(actual)\n", stderr)
    exit(1)
  }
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

    // 2. 多行与同行从左到右阅读顺序拼接（Vision 坐标系 y 向上）
    let observations = [
      ScreenshotOCRObservation(text: "World", boundingBox: CGRect(x: 0.45, y: 0.80, width: 0.2, height: 0.05)),
      ScreenshotOCRObservation(text: "第二行内容", boundingBox: CGRect(x: 0.10, y: 0.50, width: 0.4, height: 0.05)),
      ScreenshotOCRObservation(text: "Hello", boundingBox: CGRect(x: 0.10, y: 0.805, width: 0.2, height: 0.05)),
      ScreenshotOCRObservation(text: "   ", boundingBox: CGRect(x: 0.10, y: 0.20, width: 0.1, height: 0.05)),
    ]
    assertEqual(
      ScreenshotOCRPolicy.formatRecognizedText(from: observations),
      "Hello World\n第二行内容",
      "应按从上到下、同行从左到右顺序输出"
    )

    // 3. 空结果安全返回空字符串
    assertEqual(ScreenshotOCRPolicy.formatRecognizedText(from: []), "", "空输入应返回空串")

    print("SCREENSHOT_OCR_POLICY_OK")
  }
}
