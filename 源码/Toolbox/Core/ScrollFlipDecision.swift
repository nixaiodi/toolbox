// Copyright 2026 Toolbox. All rights reserved.
//
// ScrollFlipDecision.swift
// 滚轮翻转判定 + 写回纯逻辑（可测核心）
//
// 2026-10-29 v8 重写（用户报修「滚轮滑一下卡一下、偶尔不生效」）：
// 旧逻辑赌 continuous 标志判源（continuous=1 放行、continuous=0 一律翻），
// 且写回「只翻 DeltaAxis、指望系统重算 FixedPt/Point」。两个缺陷叠加导致
// 平滑滚轮（小米/罗技等）连续滚动时 Delta=0 只带 FixedPt/Point 的事件被漏翻/
// 平滑流被切断 → 卡顿、方向丢失。
//
// v8 原则（贴合「翻转后手感 = 触控板」诉求）：
//   1. 判定不再赌 continuous：**有滚动量就翻，全零就放行**。滚动量 = 三组字段
//      （Delta / FixedPt / Point）任一轴非零。谁发的不重要，只要真在滚就翻。
//   2. 写回三组同号全翻（Delta → FixedPt → Point 顺序，Scroll Reverser 坑注释
//      钉死），平滑流完整、方向绝不漏。全零事件不动。
//   3. 保留 continuous 作为退路（classify 仍识别触控板连续事件）。
//
// 纯函数（无副作用），供 ScrollWheelFlipper 调用与门禁测试钉死。

import Foundation

/// 滚轮事件源判定结果（沿用旧命名，语义不变）
enum ScrollEventKind {
  case mouse      // 需要翻转
  case trackpad   // 放行
}

/// 判定上下文：上一次判定结果（保留以兼容旧门禁/未来扩展）
struct ScrollFlipDecisionState {
  var lastEventWasMouse: Bool = true
}

enum ScrollFlipDecision {

  /// 判定一次滚轮事件是否需要翻转。
  /// v8：以「是否有真实滚动量」为唯一判据（delta/fixed/point 任一轴非零即翻），
  /// 不再依赖 continuous 标志赌源——平滑滚轮 Delta=0 只带 FixedPt/Point 的事件
  /// 也必须翻。触控板连续事件（continuous=1）仍放行，作为退路。
  /// - continuous: scrollWheelEventIsContinuous == 1
  /// - hasScrollAmount: 三组滚动量字段任一轴非零
  static func classify(
    continuous: Bool,
    hasScrollAmount: Bool,
    state: inout ScrollFlipDecisionState
  ) -> ScrollEventKind {
    if continuous {
      state.lastEventWasMouse = false
      return .trackpad
    }
    // 非触控板连续事件：有滚动量就翻，无滚动量（全零）放行
    if hasScrollAmount {
      state.lastEventWasMouse = true
      return .mouse
    }
    state.lastEventWasMouse = false
    return .trackpad
  }

  /// 翻转写回顺序约定（对标 Scroll Reverser 注释坑）：
  /// 必须先读全所有字段，再按 Delta → FixedPt → Point 顺序写回。
  /// 此处只钉字段顺序常量，实际读写由 ScrollWheelFlipper.flipEvent 执行。
  static let writeBackOrder: [String] = [
    "DeltaAxis", "FixedPtDeltaAxis", "PointDeltaAxis"
  ]
}
