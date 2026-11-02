// Copyright 2026 Toolbox. All rights reserved.
//
// ScrollGesturePhase.swift
// 合成滚动手势的相位编排（SCROLL-2 v9.2，对标 Mos ScrollPhase）。
//
// 为什么必须有相位（用户真机报修「往下滑没事，往上滑会瞬间停住甚至反向跳」）：
// 应用（Chrome / Safari / 任何 NSScrollView）判断「这次滚动手势什么时候开始、
// 什么时候结束」靠的不是 delta，而是事件里的两个相位字段：
//   kCGScrollWheelEventScrollPhase   （跟随阶段：1 开始 / 2 进行中 / 4 结束）
//   kCGScrollWheelEventMomentumPhase （惯性阶段：1 开始 / 2 进行中 / 3 结束）
// 我们之前只设了 isContinuous=1、相位留空（=0）。应用于是把每一帧都当成
// 「无手势归属」的瞬时滚动：手势永不结束 → 到达页面边界时弹性回弹（rubber band）
// 停在伸展态无法释放 → 再反向滚动时先被回弹拽回去（看起来就是「卡一下」和
// 「往反方向跳」）。Mos 正是用这套相位状态机解决同一问题。
//
// 状态机（与 Mos 的 Tracking / Momentum 两段式一致）：
//   idle ──首帧──▶ tracking（1 开始，后续 2 进行中）
//   tracking ──输入停止 > continuationInterval──▶ momentum（先发 4 结束跟随，再发 1 开始惯性）
//   momentum ──新输入到达──▶ tracking（先发 3 结束惯性，再发 1 开始新手势）
//   任意阶段「引擎排空且宽限结束」──▶ idle（跟随发 4，惯性发 3，把手势收干净）
//
// 纯逻辑无副作用：宿主只负责把返回的 Frame 逐条发布成合成事件，门禁
// ScrollGesturePhaseTests 钉死全部相位序列契约。

import Foundation

/// 合成滚动手势的相位编排（纯逻辑，宿主逐帧调用）。
struct ScrollGesturePhaseSequencer {

  // MARK: - 相位取值（与 kCGScrollWheelEvent*Phase 一致，数值契约）

  /// 跟随阶段：手势首帧
  static let scrollBegan: Double = 1
  /// 跟随阶段：手势进行中
  static let scrollChanged: Double = 2
  /// 跟随阶段：手势末帧（此后应用可以释放弹性回弹）
  static let scrollEnded: Double = 4
  /// 惯性阶段：首帧
  static let momentumBegin: Double = 1
  /// 惯性阶段：进行中
  static let momentumContinue: Double = 2
  /// 惯性阶段：末帧
  static let momentumEnd: Double = 3

  /// 输入间隔阈值（秒）：距上次真实滚轮输入小于此值，视为同一次跟随手势的延续；
  /// 超过则判定用户已松手，转入惯性。对标 Mos 的 continuation 0.18s。
  static let continuationInterval: Double = 0.18

  // MARK: - 状态

  /// 当前手势阶段
  enum Gesture: Equatable {
    case idle
    case tracking
    case momentum
  }

  /// 一帧输出：要么带滚动量的事件，要么只带相位的零位移事件（相位边界标记）
  enum Frame: Equatable {
    case frame(dy: Double, scrollPhase: Double, momentumPhase: Double)
    case phase(scrollPhase: Double, momentumPhase: Double)
  }

  private(set) var gesture: Gesture = .idle

  // MARK: - 编排

  /// 清空状态（开关关闭 / 睡眠 / 触控板接管 / 卸载）。
  mutating func reset() {
    gesture = .idle
  }

  /// 计算本帧要发布的全部事件（顺序即发布顺序）。
  /// - Parameters:
  ///   - dy: 本帧滚动量（像素，nil 表示本帧无补帧量，只发相位）
  ///   - inputAge: 距上一次真实滚轮输入的秒数（.infinity 表示本次会话尚无输入）
  ///   - needed: 引擎是否仍需驱动（false = 排空且宽限结束，手势必须收尾）
  mutating func frames(dy: Double?, inputAge: Double, needed: Bool) -> [Frame] {
    var out: [Frame] = []

    if let dy {
      switch gesture {
      case .idle:
        out.append(.frame(dy: dy, scrollPhase: Self.scrollBegan, momentumPhase: 0))
        gesture = .tracking
      case .tracking:
        if inputAge < Self.continuationInterval {
          out.append(.frame(dy: dy, scrollPhase: Self.scrollChanged, momentumPhase: 0))
        } else {
          // 用户已松手：先结束跟随（应用据此释放弹性回弹），再转入惯性补帧
          out.append(.phase(scrollPhase: Self.scrollEnded, momentumPhase: 0))
          out.append(.frame(dy: dy, scrollPhase: 0, momentumPhase: Self.momentumBegin))
          gesture = .momentum
        }
      case .momentum:
        if inputAge < Self.continuationInterval {
          // 惯性未走完又来了新输入：结束惯性，开新手势
          out.append(.phase(scrollPhase: 0, momentumPhase: Self.momentumEnd))
          out.append(.frame(dy: dy, scrollPhase: Self.scrollBegan, momentumPhase: 0))
          gesture = .tracking
        } else {
          out.append(.frame(dy: dy, scrollPhase: 0, momentumPhase: Self.momentumContinue))
        }
      }
    }

    if !needed {
      switch gesture {
      case .tracking:
        out.append(.phase(scrollPhase: Self.scrollEnded, momentumPhase: 0))
        gesture = .idle
      case .momentum:
        out.append(.phase(scrollPhase: 0, momentumPhase: Self.momentumEnd))
        gesture = .idle
      case .idle:
        break
      }
    }

    return out
  }
}
