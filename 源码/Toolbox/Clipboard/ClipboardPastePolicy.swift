// Copyright 2026 Toolbox. All rights reserved.
//
// ClipboardPastePolicy.swift
// 晾衣绳剪贴板卡片点击分流、自动粘贴焦点计划与单击收起延时纯逻辑（零 AppKit 依赖）

import Foundation

/// 卡片鼠标释放时的交互动作决策
enum ClipboardCardClickAction: Equatable {
  case none
  case cornerAction
  case openWithDefault
  case toggleSelection
  case singleClickCopy
  case doubleClickPaste
}

/// 双击自动粘贴的焦点恢复与投递计划
struct ClipboardPasteExecutionPlan: Equatable {
  /// 是否具备辅助功能权限以投递系统级 ⌘V
  let canSimulatePaste: Bool
  /// 是否需要主动激活原前台应用以归还焦点
  let shouldActivatePreviousApp: Bool
  /// 面板隐藏后等待多少秒再投递 ⌘V（让原窗口光标稳定恢复）
  let pasteDelaySeconds: TimeInterval
}

enum ClipboardPastePolicy {

  /// 仅面板隐藏、目标应用本就在前台时的等待时长（秒）
  static let sameAppFocusSettleDelay: TimeInterval = 0.055
  /// 需要跨应用激活原前台应用时的等待时长（秒）
  static let crossAppActivateDelay: TimeInterval = 0.085

  /// 根据系统双击间隔计算单击「已复制」后自动收起延迟：
  /// 兼顾快速收起手感与常规双击连击窗口。
  static func singleClickAutoHideDelay(systemDoubleClickInterval: TimeInterval) -> TimeInterval {
    let scaled = systemDoubleClickInterval * 0.76
    return min(0.42, max(0.30, scaled))
  }

  /// 判断卡片点击应触发的动作
  static func clickAction(
    clickCount: Int,
    hasCommand: Bool,
    hasShift: Bool,
    hasControlOrOption: Bool,
    isCornerButton: Bool,
    didDrag: Bool
  ) -> ClipboardCardClickAction {
    if isCornerButton {
      return .cornerAction
    }
    if didDrag {
      return .none
    }
    if hasCommand {
      return .openWithDefault
    }
    if hasShift {
      return .toggleSelection
    }
    if clickCount >= 2 && !hasControlOrOption {
      return .doubleClickPaste
    }
    return .singleClickCopy
  }

  /// 计算双击自动粘贴的焦点归还与投递时序计划
  static func executionPlan(
    isAccessibilityTrusted: Bool,
    previousAppPID: Int32?,
    previousAppBundleID: String?,
    selfBundleID: String?,
    isSelfActive: Bool,
    currentFrontmostPID: Int32?,
    isPreviousAppTerminated: Bool
  ) -> ClipboardPasteExecutionPlan {
    guard isAccessibilityTrusted else {
      return ClipboardPasteExecutionPlan(
        canSimulatePaste: false,
        shouldActivatePreviousApp: false,
        pasteDelaySeconds: 0
      )
    }

    let hasValidPreviousApp =
      previousAppPID != nil &&
      !isPreviousAppTerminated &&
      previousAppBundleID != selfBundleID

    let needsActivation =
      hasValidPreviousApp &&
      (isSelfActive || currentFrontmostPID != previousAppPID)

    return ClipboardPasteExecutionPlan(
      canSimulatePaste: true,
      shouldActivatePreviousApp: needsActivation,
      pasteDelaySeconds: needsActivation ? crossAppActivateDelay : sameAppFocusSettleDelay
    )
  }
}
