// Copyright 2026 Toolbox. All rights reserved.
//
// ArrangementUndoPolicy.swift
// 分屏「120 秒内再次 Snap 即还原」的判定规则。
//
// 交互基线（docs/INTERACTIONS.md §4）与 P0-10 验收标准写的是
//   「120s 内对同一窗口**再次 Snap 同区段**即还原」
// 但 P0-10 的实现只按 windowID 命中 savedStates，**没有记录区段**，于是任何
// 第二次 Snap 都被当成撤销：用户先拖到左线条，再拖到右线条，第二次会直接
// 把窗口退回原位（不排列）。
//
// 实机证据（~/Library/Logs/Toolbox/debug.log 2026-09-10 09:19）：
//   zone=0 → target=左半屏（排列成功）
//   zone=2 → "Arrangement: restored pos=(2008,-374)"（走撤销分支，未排列）
//   zone=1 → 全屏（排列成功）
//   zone=2 → restored（再次未排列）
//   zone=0 → 排列成功 ……
// 即"每第二次与上一次不同区段的 Snap 都会被吞掉"，与用户"左/右线条很大概率
// 不排列"的反馈完全一致。
//
// 因此这里把判定收敛回基线语义：只有**同区段且未过期**才是撤销，其余按请求的
// 区段重新排列（同时保留最初保存的位置，撤销依然能退回排列前状态）。

import Foundation

enum ArrangementUndoPolicy {

  enum Decision: Equatable {
    /// 命中同一区段且未过期 → 还原到排列前的 frame
    case undo
    /// 其他情况（换区段 / 已过期）→ 按请求的区段重新排列
    case arrange
  }

  static func decide(
    savedZone: Int,
    savedAt: Date,
    now: Date,
    requestedZone: Int,
    ttl: TimeInterval
  ) -> Decision {
    guard now.timeIntervalSince(savedAt) <= ttl else { return .arrange }
    return savedZone == requestedZone ? .undo : .arrange
  }
}
