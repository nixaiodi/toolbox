// Copyright 2026 Toolbox. All rights reserved.
//
// EdgeDockWindowCompatibilityTests.swift
// 保护小米互联的选择性隐藏策略，并确保 peek 仍保持原有动画路径。

import Foundation

@main
struct EdgeDockWindowCompatibilityTests {
  static func main() {
    precondition(
      EdgeDockWindowCompatibility.hideMotion(bundleID: "com.xiaomi.hyperConnect") == .directVisual,
      "小米互联禁止 deep move，必须直接写 visualX"
    )
    precondition(
      EdgeDockWindowCompatibility.hideMotion(bundleID: "com.apple.finder") == .deepThenVisual,
      "普通窗口必须保留 deepThenVisual 增强策略"
    )
    precondition(
      EdgeDockWindowCompatibility.hideMotion(bundleID: nil) == .deepThenVisual,
      "未知 bundle 必须保持普通窗口策略"
    )

    precondition(
      EdgeDockWindowCompatibility.peekMotion(bundleID: "com.xiaomi.hyperConnect") == .jump,
      "小米互联 peek 禁止 60fps AX 动画，必须单次 jump"
    )
    precondition(
      EdgeDockWindowCompatibility.peekMotion(bundleID: "com.apple.finder") == .animated,
      "普通窗口必须保持 animated"
    )

    precondition(
      EdgeDockWindowCompatibility.restoreMotion(bundleID: "com.xiaomi.hyperConnect") == .jump,
      "小米互联解除吸附禁止尺寸写入与 60fps 滑入动画，必须单次 jump 到最终坐标"
    )
    precondition(
      EdgeDockWindowCompatibility.restoreMotion(bundleID: "com.apple.finder") == .animated,
      "普通窗口解除吸附必须保持 animated 滑入体验"
    )
    precondition(
      EdgeDockWindowCompatibility.restoreMotion(bundleID: nil) == .animated,
      "未知 bundle 解除吸附必须保持普通窗口策略"
    )

    var jumpCount = 0
    var animatedCount = 0
    EdgeDockWindowCompatibility.performPeek(
      bundleID: "com.xiaomi.hyperConnect",
      jump: { jumpCount += 1 },
      animated: { animatedCount += 1 }
    )
    precondition(jumpCount == 1 && animatedCount == 0,
                 "小米互联窗口只能执行一次 jump")

    jumpCount = 0
    animatedCount = 0
    EdgeDockWindowCompatibility.performPeek(
      bundleID: "com.apple.finder",
      jump: { jumpCount += 1 },
      animated: { animatedCount += 1 }
    )
    precondition(jumpCount == 0 && animatedCount == 1,
                 "普通窗口必须执行 animated")

    print("EDGE_DOCK_COMPAT_OK")
  }
}
