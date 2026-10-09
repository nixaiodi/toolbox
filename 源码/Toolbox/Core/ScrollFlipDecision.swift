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
  /// - momentumPhase / scrollPhase: 仅作日志参考，**不参与判定**
  ///
  /// 2026-10-09 v5.1 修正（用户真机报修「滑动滚轮方向不生效」）：
  /// v5.0 曾把 momentum/scrollPhase 非 0 的事件判为触控板放行——但部分鼠标
  /// （小米/罗技等带平滑滚轮或驱动合成的滚轮事件）也带非零 phase 值，
  /// 导致鼠标滚轮被整批放行、翻转完全失效。教训：**continuous=0 一律按鼠标**
  /// （v4 的单判从未出错）；momentum/scrollPhase 不能作为独立放行判据。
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
    // continuous=0 一律按鼠标（v5.1 修正，见上）
    state.lastEventWasMouse = true
    return .mouse
  }

  /// 翻转写回顺序约定（对标 Scroll Reverser 注释坑）：
  /// 必须先读全所有字段，再按 Delta → FixedPt → Point 顺序写回。
  /// 此处只钉字段顺序常量，实际读写由 ScrollWheelFlipper.flipEvent 执行。
  static let writeBackOrder: [String] = [
    "DeltaAxis", "FixedPtDeltaAxis", "PointDeltaAxis"
  ]
}
