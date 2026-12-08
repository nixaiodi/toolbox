// Copyright 2026 Toolbox. All rights reserved.
//
// ClipboardPastePolicyTests.swift
// 晾衣绳双击自动粘贴分流与焦点恢复策略纯逻辑门禁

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

@main
enum ClipboardPastePolicyTests {
  static func main() {
    // 1. 单击与双击分流
    assertEqual(
      ClipboardPastePolicy.clickAction(
        clickCount: 1,
        hasCommand: false,
        hasShift: false,
        hasControlOrOption: false,
        isCornerButton: false,
        didDrag: false
      ),
      .singleClickCopy,
      "普通单击应仅复制"
    )

    assertEqual(
      ClipboardPastePolicy.clickAction(
        clickCount: 2,
        hasCommand: false,
        hasShift: false,
        hasControlOrOption: false,
        isCornerButton: false,
        didDrag: false
      ),
      .doubleClickPaste,
      "普通双击应触发自动填充"
    )

    assertEqual(
      ClipboardPastePolicy.clickAction(
        clickCount: 2,
        hasCommand: false,
        hasShift: false,
        hasControlOrOption: false,
        isCornerButton: false,
        didDrag: true
      ),
      .none,
      "拖拽后释放不应误触双击粘贴"
    )

    assertEqual(
      ClipboardPastePolicy.clickAction(
        clickCount: 2,
        hasCommand: false,
        hasShift: true,
        hasControlOrOption: false,
        isCornerButton: false,
        didDrag: false
      ),
      .toggleSelection,
      "Shift 连点应保持多选切换而非自动粘贴"
    )

    assertEqual(
      ClipboardPastePolicy.clickAction(
        clickCount: 2,
        hasCommand: true,
        hasShift: false,
        hasControlOrOption: false,
        isCornerButton: false,
        didDrag: false
      ),
      .openWithDefault,
      "⌘ 点击优先执行打开"
    )

    assertEqual(
      ClipboardPastePolicy.clickAction(
        clickCount: 2,
        hasCommand: false,
        hasShift: false,
        hasControlOrOption: false,
        isCornerButton: true,
        didDrag: false
      ),
      .cornerAction,
      "角标按钮优先执行 Pin/删除"
    )

    // 2. 单击自动收起延迟边界钳制
    assertEqual(ClipboardPastePolicy.singleClickAutoHideDelay(systemDoubleClickInterval: 0.2), 0.30, "极短双击间隔下限应钳制到 0.30s")
    assertEqual(ClipboardPastePolicy.singleClickAutoHideDelay(systemDoubleClickInterval: 0.5), 0.38, "默认 0.5s 双击间隔应映射为 0.38s")
    assertEqual(ClipboardPastePolicy.singleClickAutoHideDelay(systemDoubleClickInterval: 1.2), 0.42, "超长双击间隔上限应钳制到 0.42s")

    // 3. 自动粘贴执行计划：无权限时降级为不模拟按键
    let untrusted = ClipboardPastePolicy.executionPlan(
      isAccessibilityTrusted: false,
      previousAppPID: 1234,
      previousAppBundleID: "com.google.Chrome",
      selfBundleID: "com.toolbox.app",
      isSelfActive: false,
      currentFrontmostPID: 1234,
      isPreviousAppTerminated: false
    )
    assertEqual(untrusted.canSimulatePaste, false, "无辅助功能权限时禁止模拟按键")
    assertEqual(untrusted.shouldActivatePreviousApp, false, "无权限时不应激活原应用")

    // 4. 目标应用本就在前台且工具箱未激活：无需重新激活，直接短延时投递
    let sameFront = ClipboardPastePolicy.executionPlan(
      isAccessibilityTrusted: true,
      previousAppPID: 1234,
      previousAppBundleID: "com.google.Chrome",
      selfBundleID: "com.toolbox.app",
      isSelfActive: false,
      currentFrontmostPID: 1234,
      isPreviousAppTerminated: false
    )
    assertTrue(sameFront.canSimulatePaste, "有权限应允许自动粘贴")
    assertEqual(sameFront.shouldActivatePreviousApp, false, "目标应用已在前台时不需重复 activate")
    assertEqual(sameFront.pasteDelaySeconds, ClipboardPastePolicy.sameAppFocusSettleDelay, "同应用应采用短稳定延时")

    // 5. 工具箱曾被激活或前台应用切换过：需先激活原应用再投递
    let crossApp = ClipboardPastePolicy.executionPlan(
      isAccessibilityTrusted: true,
      previousAppPID: 1234,
      previousAppBundleID: "com.google.Chrome",
      selfBundleID: "com.toolbox.app",
      isSelfActive: true,
      currentFrontmostPID: 9999,
      isPreviousAppTerminated: false
    )
    assertTrue(crossApp.canSimulatePaste, "有权限应允许自动粘贴")
    assertTrue(crossApp.shouldActivatePreviousApp, "工具箱处于激活态时必须先归还焦点给原应用")
    assertEqual(crossApp.pasteDelaySeconds, ClipboardPastePolicy.crossAppActivateDelay, "跨应用恢复应采用稍长缓冲延时")

    print("CLIPBOARD_PASTE_POLICY_OK")
  }
}
