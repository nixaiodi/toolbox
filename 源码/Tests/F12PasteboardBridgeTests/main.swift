// Copyright 2026 Toolbox. All rights reserved.
//
// F12PasteboardBridgeTests/main.swift
// F-12 门禁：pboard invalidation 推送桥的「探测三件套 → 策略决策」纯函数
// + 编码契约。swizzle 本体无法离线测（运行时行为），但**决策逻辑**必须钉死：
// 任一探测项不满足必须降级，绝不半启用（半启用 = 漏记静默复发）。

import Foundation

let bridgeType = PasteboardEventBridge.self
var passed = 0
var failed = 0

func check(_ condition: Bool, _ message: String) {
  if condition {
    passed += 1
    print("  ✓ \(message)")
  } else {
    failed += 1
    print("  ✗ \(message)")
  }
}

print("== F-12：探测三件套 → 捕获策略决策 ==")

// 1. 全满足 → 推送主路径
check(
  bridgeType.decideStrategy(cacheClassExists: true, selectorFound: true, encodingMatches: true) == .pushEvent,
  "三件套全满足 → pushEvent")

// 2. 任一不满足 → 降级轮询（绝不半启用）
check(
  bridgeType.decideStrategy(cacheClassExists: false, selectorFound: true, encodingMatches: true) == .fallbackPolling,
  "类不存在 → fallbackPolling")
check(
  bridgeType.decideStrategy(cacheClassExists: true, selectorFound: false, encodingMatches: true) == .fallbackPolling,
  "选择器不存在 → fallbackPolling")
check(
  bridgeType.decideStrategy(cacheClassExists: true, selectorFound: true, encodingMatches: false) == .fallbackPolling,
  "编码不匹配 → fallbackPolling")
check(
  bridgeType.decideStrategy(cacheClassExists: false, selectorFound: false, encodingMatches: false) == .fallbackPolling,
  "全不满足 → fallbackPolling")

// 3. 编码契约：Chromium 2025 实测 "v20@0:8i16"（v=void @=id :=SEL i=NSInteger）
//    本机 macOS 27.0 探针实测匹配。若未来系统改布局，这里会先红——
//    提醒升级本桥而不是盲改期望值。
check(bridgeType.expectedTypeEncoding == "v20@0:8i16", "期望编码 = Chromium 实测 v20@0:8i16")

// 4. 单例与回调槽存在（编译期契约：宿主接线用的接口不得被误删）
let _ = bridgeType.shared
check(true, "shared 单例可访问（宿主接线契约）")

print("")
if failed == 0 {
  print("✅ F-12 决策门禁全部通过（\(passed) 项）")
  exit(0)
} else {
  print("❌ F-12 决策门禁 \(failed) 项失败")
  exit(1)
}
