// Copyright 2026 Toolbox. All rights reserved.
//
// AXValueHelpers.swift
// Accessibility 属性值的安全提取。
//
// 背景（2026-09-09 审查项 P0-3 / P1-7）：
// `AXUIElementCopyAttributeValue` 返回 .success **不等于** 值是 AXValue。
// 部分应用（Qt / Java / Electron）在窗口动画、最小化或自身 AX 实现不完整时，
// 会返回数组、字符串或占位对象。
//
// 两点必须写清楚，否则后来人会"优化"错方向：
// 1. `value as! AXValue` **不会崩溃**。Swift 对 CoreFoundation 类型不做动态
//    类型校验，`as!`/`as?` 都是无检查的位重解释（编译器对 `as?` 直接报
//    "conditional downcast to CoreFoundation type will always succeed"）。
//    真正的类型判定只能靠 `CFGetTypeID`。
// 2. 原写法 `AXValueGetValue(v as! AXValue, …)` 在类型不符时返回 false，
//    于是调用点拿到的是**默认值 CGPoint.zero / CGSize.zero**——不是崩溃，
//    而是把 (0,0)/0×0 当成真实坐标参与窗口匹配，进而匹配失败并回退到
//    `axWindows[0]`（错窗事故的真正来源）。
//
// 因此这里统一改为「CFGetTypeID + AXValueGetType 双重校验 → 明确返回 nil」，
// 调用方据此走「跳过/放弃本次动作」，而不是拿零值继续算。

import ApplicationServices
import CoreGraphics

enum AXValueHelpers {

  /// 安全提取 CGPoint；类型不符或取值失败返回 nil（绝不返回零值兜底）。
  static func point(from value: CFTypeRef?) -> CGPoint? {
    guard let ax = axValue(from: value, expecting: .cgPoint) else { return nil }
    var out = CGPoint.zero
    guard AXValueGetValue(ax, .cgPoint, &out) else { return nil }
    return out
  }

  /// 安全提取 CGSize；类型不符或取值失败返回 nil。
  static func size(from value: CFTypeRef?) -> CGSize? {
    guard let ax = axValue(from: value, expecting: .cgSize) else { return nil }
    var out = CGSize.zero
    guard AXValueGetValue(ax, .cgSize, &out) else { return nil }
    return out
  }

  /// 安全提取 AXUIElement（如 kAXCloseButtonAttribute / kAXMinimizeButtonAttribute）。
  /// 非 AXUIElement 返回 nil，避免对占位对象执行 AX 动作。
  static func element(from value: CFTypeRef?) -> AXUIElement? {
    guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
    return unsafeBitCast(value, to: AXUIElement.self)
  }

  /// 双重校验：CFTypeID 必须是 AXValue，且内部类型必须与期望一致。
  private static func axValue(from value: CFTypeRef?, expecting type: AXValueType) -> AXValue? {
    guard let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
    let ax = unsafeBitCast(value, to: AXValue.self)
    guard AXValueGetType(ax) == type else { return nil }
    return ax
  }
}

// MARK: - AX 元素 → CGWindowID（R7 收敛封装，全项目唯一声明点）
// ⚠ macOS 大版本升级需回归本符号（2026-09-22 R7④ 注记）。
@_silgen_name("_AXUIElementGetWindow")
func _AXUIElementGetWindow(_ element: AXUIElement, _ id: UnsafeMutablePointer<CGWindowID>) -> AXError
