// Copyright 2026 Toolbox. All rights reserved.
//
// ScrollFlipDecision.swift
// 滚轮翻转判定纯逻辑（v5 判定增强的可测核心）
//
// 对标调研见 文档/评估报告/2026-10-09-滚轮翻转开源对标调研.md：
// Scroll Reverser 三路投票（isContinuous + 触摸计数 + momentumPhase），
// 信息不足沿用上一次判定。工具箱无需手势 tap，取其可离线测的两路简化版。
//
// 纯函数（state 显式传入传出），供 ScrollWheelFlipper 调用
// 与门禁测试（ScrollFlipDecisionTests）钉死。

import Foundation

/// 滚轮事件源判定结果
enum ScrollEventKind {
  case mouse      // 需要翻转
  case trackpad   // 放行
}

/// 判定上下文：上一次判定结果（信息不足时沿用）
struct ScrollFlipDecisionState {
  var lastEventWasMouse: Bool = true
}

enum ScrollFlipDecision {

  /// 判定一次滚轮事件是否来自鼠标（需要翻转）。
  /// - continuous: scrollWheelEventIsContinuous == 1（触控板；Magic Mouse 除外）
  /// - momentumPhase: scrollWheelEventMomentumPhase（触控板惯性非 0）
  /// - scrollPhase: scrollWheelEventScrollPhase（触控板手势非 0）
  static func classify(
    continuous: Bool,
    momentumPhase: Double,
    scrollPhase: Double,
    state: inout ScrollFlipDecisionState
  ) -> ScrollEventKind {
    if continuous {
      state.lastEventWasMouse = false
      return .trackpad
    }
    // continuous=0 但带 momentum/scroll phase：触控板惯性事件，放行
    if momentumPhase != 0 || scrollPhase != 0 {
      state.lastEventWasMouse = false
      return .trackpad
    }
    // 两路都无法判定：沿用上一次（对标 Scroll Reverser "assume the same as
    // last time"，治「偶尔某一下没翻过来」）
    let kind: ScrollEventKind = state.lastEventWasMouse ? .mouse : .trackpad
    state.lastEventWasMouse = (kind == .mouse)
    return kind
  }

  /// 翻转写回顺序约定（对标 Scroll Reverser 注释坑）：
  /// 必须先读全所有字段，再按 Delta → FixedPt → Point 顺序写回。
  /// 此处只钉字段顺序常量，实际读写由 ScrollWheelFlipper.flipEvent 执行。
  static let writeBackOrder: [String] = [
    "DeltaAxis", "FixedPtDeltaAxis", "PointDeltaAxis"
  ]
}
