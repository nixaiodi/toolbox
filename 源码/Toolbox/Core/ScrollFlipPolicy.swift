// Copyright 2026 Toolbox. All rights reserved.
//
// ScrollFlipPolicy.swift
// 纯方向反转核心判定与编码器回弹杂散去抖策略（无副作用，门禁钉死）
//
// 设计原则：
// 1. 纯方向反转（不做平滑补帧），原位改写事件，保留系统原生加速与滚动语义。
// 2. 硬件设备归因优先（ScrollDeviceClassifier 查 IOHID SenderID），
//    探测不可用或无法识别时安全回退至公开 isContinuous 字段。
// 3. 写回按 Delta → FixedPt → Point 顺序三组同号全翻，防止平滑滚轮（Delta=0
//    仅带 FixedPt/Point）漏翻或被系统按 8x 重算。
// 4. 无缓冲零延迟杂散去抖：针对机械/光栅编码器单向滚动中 20–85ms 内
//    偶发的孤立单格回弹杂散（2026-11-06 双探针实锤根因）做纯时间戳滤波，
//    避免「向下滑突然往回跳一下又恢复」；正常停顿回改或连续反向不受影响。

import Foundation

/// 滚轮事件硬件来源
enum ScrollDeviceSource: Equatable {
  /// 物理鼠标 / 外接滚轮设备（需要反转）
  case mouse
  /// 触控板（原样放行）
  case trackpad
  /// 无法通过 HID SenderID 归因（由 isContinuous 与滚动量回退判定）
  case unknown
}

/// 一次滚轮事件输入的纯逻辑快照
struct ScrollEventSnapshot {
  let deviceSource: ScrollDeviceSource
  let isContinuous: Bool
  let delta1: Int64
  let delta2: Int64
  let fixed1: Double
  let fixed2: Double
  let point1: Double
  let point2: Double
  /// 单调递增时间戳（秒，建议来自 uptime / mach_absolute_time 换算）
  let timestamp: TimeInterval

  var hasScrollAmount: Bool {
    delta1 != 0 || delta2 != 0 || fixed1 != 0 || fixed2 != 0 || point1 != 0 || point2 != 0
  }

  /// 主垂直轴（axis1）符号：正为 +1，负为 -1，零为 0（优先参考 delta1，其次 fixed1 / point1）
  var primaryVerticalSign: Int {
    if delta1 > 0 { return 1 }
    if delta1 < 0 { return -1 }
    if fixed1 > 0 { return 1 }
    if fixed1 < 0 { return -1 }
    if point1 > 0 { return 1 }
    if point1 < 0 { return -1 }
    return 0
  }

  /// 是否属于「编码器单格/微小脉冲」尺度（高速甩动的多格事件 |delta1| >= 2 不视为回弹杂散）
  var isSinglePulseVertical: Bool {
    guard delta2 == 0, fixed2 == 0, point2 == 0 else { return false }
    if delta1 != 0 {
      return abs(delta1) <= 1
    }
    return abs(fixed1) <= 1.5 && abs(point1) <= 24.0
  }
}

/// 策略输出动作
enum ScrollFlipAction: Equatable {
  /// 原样放行（触控板、全零事件或暂停态）
  case passthrough
  /// 原位反转写回（三组非零字段取反）
  case flip
  /// 判定为物理编码器回弹杂散，丢弃该事件（不往反方向跳）
  case suppressBounce
}

/// 纯方向反转的轻量状态机（零 Timer、零事件缓冲）
struct ScrollFlipPolicyState {
  var lastVerticalSign: Int = 0
  var lastVerticalTime: TimeInterval = 0
  var lastSuppressedBounceTime: TimeInterval = 0
}

/// 纯方向反转策略
enum ScrollFlipPolicy {

  /// 连续同向滚动中，紧随上一格出现的孤立单格反向脉冲被视作编码器回弹的判定窗（秒）
  static let bounceWindow: TimeInterval = 0.085
  /// 若用户紧接着又发出下一笔反向，说明确实有意换向而非杂散（秒）
  static let consecutiveReversalConfirmWindow: TimeInterval = 0.35
  /// 超过该间隔视为一次新的滚动动作，清除之前的同向惯性历史（秒）
  static let sessionResetGap: TimeInterval = 0.60

  /// 写回顺序约定（先 Delta 再 FixedPt 再 Point，防止系统重算覆盖平滑流）
  static let writeBackOrder: [String] = [
    "DeltaAxis", "FixedPtDeltaAxis", "PointDeltaAxis"
  ]

  /// 判定来源是否为需要反转的鼠标设备
  static func isTargetMouse(_ snapshot: ScrollEventSnapshot) -> Bool {
    switch snapshot.deviceSource {
    case .mouse:
      return snapshot.hasScrollAmount
    case .trackpad:
      return false
    case .unknown:
      // 无法归因时回退到公开 continuous 标志：触控板恒为 continuous=1，
      // 非连续且存在非零滚动量视为物理鼠标滚轮。
      if snapshot.isContinuous {
        return false
      }
      return snapshot.hasScrollAmount
    }
  }

  /// 评估单条滚轮事件的最终动作（纯函数，无副作用）
  static func evaluate(
    _ snapshot: ScrollEventSnapshot,
    bounceFilterEnabled: Bool = true,
    state: inout ScrollFlipPolicyState
  ) -> ScrollFlipAction {
    guard isTargetMouse(snapshot) else {
      return .passthrough
    }

    let sign = snapshot.primaryVerticalSign
    let now = snapshot.timestamp

    // 横向滚轮或垂直方向无位移：不走垂直回弹去抖，直接反转
    guard sign != 0 else {
      return .flip
    }

    // 超出单次滚动会话间隔：重置方向历史，保证新起手永远零迟滞
    if state.lastVerticalTime > 0 && (now - state.lastVerticalTime) > sessionResetGap {
      state.lastVerticalSign = 0
      state.lastSuppressedBounceTime = 0
    }

    if bounceFilterEnabled,
       state.lastVerticalSign != 0,
       sign != state.lastVerticalSign,
       snapshot.isSinglePulseVertical
    {
      let dtFromLast = now - state.lastVerticalTime
      let recentlySuppressed =
        state.lastSuppressedBounceTime > 0 &&
        (now - state.lastSuppressedBounceTime) <= consecutiveReversalConfirmWindow

      // 只有在「刚完成上一同向格 < 85ms」且「不是刚抑制完又连续反向」时，
      // 才把孤立单脉冲当作编码器物理回弹丢弃；第 2 格起立刻恢复正常换向。
      if dtFromLast >= 0 && dtFromLast < bounceWindow && !recentlySuppressed {
        state.lastSuppressedBounceTime = now
        return .suppressBounce
      }
    }

    state.lastVerticalSign = sign
    state.lastVerticalTime = now
    state.lastSuppressedBounceTime = 0
    return .flip
  }
}
