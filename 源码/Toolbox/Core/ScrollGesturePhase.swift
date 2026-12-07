// Copyright 2026 Toolbox. All rights reserved.
//
// ScrollGesturePhase.swift
// 合成滚动手势的相位编排（对标 Mos ScrollPhase：Tracking / Momentum 两段式）
//
// 应用（Chrome / Safari / NSScrollView）判断「滚动手势何时开始、何时结束、
// 何时释放边界弹性回弹」依赖事件里的两个相位字段：
//   kCGScrollWheelEventScrollPhase   （跟随阶段：1 开始 / 2 进行中 / 4 结束）
//   kCGScrollWheelEventMomentumPhase （惯性阶段：1 开始 / 2 进行中 / 3 结束）
// 补齐相位序列后，惯性尾部与页面边界回弹均可与原生触控板一致。

import Foundation

/// 合成滚动手势的相位编排（纯逻辑，宿主逐帧调用）
struct ScrollGesturePhaseSequencer {

  // MARK: - 相位取值（与 kCGScrollWheelEvent*Phase 一致，数值契约）

  /// 跟随阶段：手势首帧
  static let scrollBegan: Double = 1
  /// 跟随阶段：手势进行中
  static let scrollChanged: Double = 2
  /// 跟随阶段：手势末帧（此后应用可释放弹性回弹）
  static let scrollEnded: Double = 4
  /// 惯性阶段：首帧
  static let momentumBegin: Double = 1
  /// 惯性阶段：进行中
  static let momentumContinue: Double = 2
  /// 惯性阶段：末帧
  static let momentumEnd: Double = 3

  /// 输入间隔阈值（秒）：距上次真实滚轮输入小于此值视为跟随延续；
  /// 超过则判定手指已松开，转入惯性衰减阶段（对标 Mos 0.18s，微调至 0.15s 让惯性更快接管）。
  static let continuationInterval: Double = 0.15

  // MARK: - 状态

  enum Gesture: Equatable {
    case idle
    case tracking
    case momentum
  }

  /// 一帧输出：带位移的事件，或只带相位的零位移边界标记
  enum Frame: Equatable {
    case frame(dy: Double, scrollPhase: Double, momentumPhase: Double)
    case phase(scrollPhase: Double, momentumPhase: Double)
  }

  private(set) var gesture: Gesture = .idle

  mutating func reset() {
    gesture = .idle
  }

  /// 计算本帧要发布的全部事件（顺序即发布顺序）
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
          // 用户已松手：结束跟随（释放边界回弹），转入惯性补帧阶段
          out.append(.phase(scrollPhase: Self.scrollEnded, momentumPhase: 0))
          out.append(.frame(dy: dy, scrollPhase: 0, momentumPhase: Self.momentumBegin))
          gesture = .momentum
        }
      case .momentum:
        if inputAge < Self.continuationInterval {
          // 惯性未走完又来新输入：结束旧惯性，开启新跟随手势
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
