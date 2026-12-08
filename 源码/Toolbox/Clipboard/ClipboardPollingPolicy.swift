// Copyright 2026 Toolbox. All rights reserved.
//
// ClipboardPollingPolicy.swift
// 剪贴板低功耗自适应监测状态机（零 AppKit 依赖）
//
// 能耗策略：
// 1. 活跃操作期：0.8s 周期 + 0.4s leeway（系统唤醒合并，只读整数 changeCount）。
// 2. 轻闲置退避：连续 25s 无键鼠输入 → 退避至 3.0s（1.0s leeway）。
// 3. 深度闲置/锁屏/休眠/关闭：> 90s 无输入或熄屏/锁屏 → 彻底停表（0 唤醒），
//    等下次切应用通知、屏幕唤醒或用户按下呼出快捷键时再恢复活跃档。

import Foundation

/// 剪贴板定时器运行档位
enum ClipboardPollingTier: Equatable {
  case active
  case idleBackoff
  case paused

  var interval: TimeInterval {
    switch self {
    case .active: return 0.8
    case .idleBackoff: return 3.0
    case .paused: return 0
    }
  }

  var leeway: TimeInterval {
    switch self {
    case .active: return 0.4
    case .idleBackoff: return 1.0
    case .paused: return 0
    }
  }
}

enum ClipboardPollingPolicy {

  /// 超过该秒数无键鼠操作则从活跃档退避到低频档
  static let idleBackoffThresholdSeconds: TimeInterval = 25.0
  /// 超过该秒数无键鼠操作则完全停表（0 唤醒）
  static let pauseThresholdSeconds: TimeInterval = 90.0

  static func nextTier(
    isModuleEnabled: Bool,
    isPaused: Bool,
    isSleepingOrLocked: Bool,
    hasAnyKindEnabled: Bool,
    secondsSinceLastUserInput: TimeInterval
  ) -> ClipboardPollingTier {
    guard isModuleEnabled, !isPaused, !isSleepingOrLocked, hasAnyKindEnabled else {
      return .paused
    }
    if secondsSinceLastUserInput >= pauseThresholdSeconds {
      return .paused
    }
    if secondsSinceLastUserInput >= idleBackoffThresholdSeconds {
      return .idleBackoff
    }
    return .active
  }
}
