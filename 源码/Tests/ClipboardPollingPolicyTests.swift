// Copyright 2026 Toolbox. All rights reserved.
//
// ClipboardPollingPolicyTests.swift
// 剪贴板低功耗阶梯退避策略纯逻辑门禁

import Foundation

private func assertEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String) {
  if actual != expected {
    fputs("FAIL: \(message) — expected \(expected), got \(actual)\n", stderr)
    exit(1)
  }
}

@main
enum ClipboardPollingPolicyTests {
  static func main() {
    // 1. 活跃操作期 → 0.8s + 0.4s leeway
    assertEqual(
      ClipboardPollingPolicy.nextTier(
        isModuleEnabled: true,
        isPaused: false,
        isSleepingOrLocked: false,
        hasAnyKindEnabled: true,
        secondsSinceLastUserInput: 0
      ),
      .active,
      "刚操作键鼠应处于活跃档"
    )
    assertEqual(ClipboardPollingTier.active.interval, 0.8, "活跃周期应为 0.8s")
    assertEqual(ClipboardPollingTier.active.leeway, 0.4, "活跃 leeway 应为 0.4s")

    // 2. 闲置 25s → 退避至 3.0s
    assertEqual(
      ClipboardPollingPolicy.nextTier(
        isModuleEnabled: true,
        isPaused: false,
        isSleepingOrLocked: false,
        hasAnyKindEnabled: true,
        secondsSinceLastUserInput: 25.0
      ),
      .idleBackoff,
      "闲置 25s 应进入退避档"
    )
    assertEqual(ClipboardPollingTier.idleBackoff.interval, 3.0, "退避周期应为 3.0s")

    // 3. 深度闲置 90s → 完全停表（0 唤醒）
    assertEqual(
      ClipboardPollingPolicy.nextTier(
        isModuleEnabled: true,
        isPaused: false,
        isSleepingOrLocked: false,
        hasAnyKindEnabled: true,
        secondsSinceLastUserInput: 90.0
      ),
      .paused,
      "闲置 90s 应彻底停表"
    )

    // 4. 模块关闭 / 总开关暂停 / 锁屏休眠 / 三类全关 → 立即停表
    for (label, enabled, paused, sleeping, anyKind) in [
      ("模块关闭", false, false, false, true),
      ("全局暂停", true, true, false, true),
      ("息屏休眠", true, false, true, true),
      ("三类全关", true, false, false, false),
    ] {
      assertEqual(
        ClipboardPollingPolicy.nextTier(
          isModuleEnabled: enabled,
          isPaused: paused,
          isSleepingOrLocked: sleeping,
          hasAnyKindEnabled: anyKind,
          secondsSinceLastUserInput: 0
        ),
        .paused,
        "\(label) 必须立刻停表"
      )
    }

    print("CLIPBOARD_POLLING_POLICY_OK")
  }
}
