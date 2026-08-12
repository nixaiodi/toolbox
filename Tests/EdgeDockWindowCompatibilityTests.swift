// Copyright 2026 Toolbox. All rights reserved.
//
// EdgeDockWindowCompatibilityTests.swift
// 只保护两件事：小米互联不能回退到 jump 专用分支；performPeek 必须严格走单一分支。

import Foundation

@main
struct EdgeDockWindowCompatibilityTests {
  static func main() {
    precondition(
      EdgeDockWindowCompatibility.peekMotion(bundleID: "com.xiaomi.hyperConnect") == .animated,
      "小米互联窗口使用 1.1.1 已验证的 60fps 动画可选路径"
    )
    precondition(
      EdgeDockWindowCompatibility.peekMotion(bundleID: "com.apple.finder") == .animated,
      "普通窗口必须保持 animated"
    )

    var jumpCount = 0
    var animatedCount = 0
    EdgeDockWindowCompatibility.performPeek(
      bundleID: "com.xiaomi.hyperConnect",
      jump: { jumpCount += 1 },
      animated: { animatedCount += 1 }
    )
    precondition(jumpCount == 0 && animatedCount == 1,
                 "小米互联窗口使用 1.1.1 动画路径，与普通窗口一致")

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
