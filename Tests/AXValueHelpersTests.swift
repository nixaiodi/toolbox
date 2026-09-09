// Copyright 2026 Toolbox. All rights reserved.
//
// AXValueHelpersTests.swift
// 保护 AXValueHelpers 的「类型不符必须返回 nil」契约。
//
// 这条契约是 2026-09-09 审查项 P0-3 / P1-7 的修复基础：
// 原写法 `AXValueGetValue(v as! AXValue, …)` 在值不是 AXValue 时返回 false，
// 调用点拿到的是 (0,0)/0×0 伪值并继续参与窗口匹配；现在必须变成明确的 nil。
// 一旦有人把 nil 改回零值兜底，本用例立即失败。

import ApplicationServices
import CoreGraphics
import Foundation

@main
struct AXValueHelpersTests {
  static func main() {
    var point = CGPoint(x: 12.5, y: -340.25)
    var size = CGSize(width: 1440, height: 900)
    let pointValue = AXValueCreate(.cgPoint, &point)!
    let sizeValue = AXValueCreate(.cgSize, &size)!

    // 1. 正常取值
    precondition(AXValueHelpers.point(from: pointValue) == point, "合法 AXValue 必须能取出 CGPoint")
    precondition(AXValueHelpers.size(from: sizeValue) == size, "合法 AXValue 必须能取出 CGSize")

    // 2. 类型不匹配（内部 AXValueType 不同）必须返回 nil，不能返回零值
    precondition(AXValueHelpers.point(from: sizeValue) == nil, "cgSize 的 AXValue 不得被当成 cgPoint")
    precondition(AXValueHelpers.size(from: pointValue) == nil, "cgPoint 的 AXValue 不得被当成 cgSize")

    // 3. 非 AXValue 值（Qt/Java/Electron 等会返回字符串/数组/占位对象）必须返回 nil
    let stringValue = "not an axvalue" as CFString
    let numberValue = 42 as CFNumber
    let arrayValue = [1, 2, 3] as CFArray
    precondition(AXValueHelpers.point(from: stringValue) == nil, "CFString 不得被当成 AXValue")
    precondition(AXValueHelpers.size(from: stringValue) == nil, "CFString 不得被当成 AXValue")
    precondition(AXValueHelpers.point(from: numberValue) == nil, "CFNumber 不得被当成 AXValue")
    precondition(AXValueHelpers.point(from: arrayValue) == nil, "CFArray 不得被当成 AXValue")

    // 4. nil 输入
    precondition(AXValueHelpers.point(from: nil) == nil, "nil 必须返回 nil")
    precondition(AXValueHelpers.size(from: nil) == nil, "nil 必须返回 nil")

    // 5. AXUIElement 提取：只有真正的 AXUIElement 才通过
    let appElement = AXUIElementCreateApplication(getpid())
    precondition(AXValueHelpers.element(from: appElement) != nil, "AXUIElement 必须能取出")
    precondition(AXValueHelpers.element(from: pointValue) == nil, "AXValue 不得被当成 AXUIElement")
    precondition(AXValueHelpers.element(from: stringValue) == nil, "CFString 不得被当成 AXUIElement")
    precondition(AXValueHelpers.element(from: nil) == nil, "nil 必须返回 nil")

    print("AX_VALUE_HELPERS_OK")
  }
}
