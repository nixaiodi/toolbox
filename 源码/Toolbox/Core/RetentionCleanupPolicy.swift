// Copyright 2026 Toolbox. All rights reserved.
//
// RetentionCleanupPolicy.swift
// 共用定时清理策略（纯逻辑，供剪贴板与截图模块共同复用并接受单测门禁保护）

import Foundation

/// 定时自动清理周期档位（单位：天；0 表示关闭自动清理）
enum RetentionCleanupPeriod: Int, CaseIterable, Codable, Equatable {
  case never = 0
  case oneDay = 1
  case threeDays = 3
  case fiveDays = 5
  case sevenDays = 7
  case thirtyDays = 30

  /// 从持久化原始值安全还原；非法值统一回退为默认「不清理」
  static func from(rawDays: Int?) -> RetentionCleanupPeriod {
    guard let rawDays, let matched = RetentionCleanupPeriod(rawValue: rawDays) else {
      return .never
    }
    return matched
  }

  /// 对应的有效保留时长（秒）；`.never` 返回 `nil`
  var retentionInterval: TimeInterval? {
    guard rawValue > 0 else { return nil }
    return TimeInterval(rawValue) * 86_400
  }

  /// 紧凑胶囊按钮展示文案
  var shortLabel: String {
    switch self {
    case .never: return "不清理"
    case .oneDay: return "1天"
    case .threeDays: return "3天"
    case .fiveDays: return "5天"
    case .sevenDays: return "7天"
    case .thirtyDays: return "30天"
    }
  }

  /// 完整展示文案
  var displayName: String {
    switch self {
    case .never: return "不清理"
    case .oneDay: return "1 天"
    case .threeDays: return "3 天"
    case .fiveDays: return "5 天"
    case .sevenDays: return "7 天"
    case .thirtyDays: return "30 天"
    }
  }
}

/// 待判定过期的轻量条目快照（时间基准与业务载体解耦）
struct RetentionCleanupEntry<ID> {
  let id: ID
  let timestamp: Date
}

/// 共用定时清理纯逻辑（无 AppKit 依赖）
enum RetentionCleanupPolicy {

  /// 常规交互/系统事件触发的默认扫盘节流间隔（1 小时），避免频繁唤醒与重复 IO
  static let defaultSweepThrottleInterval: TimeInterval = 3_600

  /// 计算指定清理周期在当前时刻的截止时间点（早于或等于该时间点的记录视为过期）
  static func cutoffDate(
    for period: RetentionCleanupPeriod,
    now: Date = Date()
  ) -> Date? {
    guard let interval = period.retentionInterval else { return nil }
    return now.addingTimeInterval(-interval)
  }

  /// 判断单个时间戳是否已达到清理期限
  static func isExpired(
    timestamp: Date,
    period: RetentionCleanupPeriod,
    now: Date = Date()
  ) -> Bool {
    guard let cutoff = cutoffDate(for: period, now: now) else { return false }
    return timestamp <= cutoff
  }

  /// 批量筛选已达到清理期限的条目 ID（剪贴板条目与截图文件共用同一判定逻辑）
  static func expiredIDs<ID>(
    entries: [RetentionCleanupEntry<ID>],
    period: RetentionCleanupPeriod,
    now: Date = Date()
  ) -> [ID] {
    guard let cutoff = cutoffDate(for: period, now: now) else { return [] }
    return entries.compactMap { entry in
      entry.timestamp <= cutoff ? entry.id : nil
    }
  }

  /// 判断当前是否应当执行一次清理扫描（带节流与开关/时钟回拨保护）
  static func shouldRunSweep(
    period: RetentionCleanupPeriod,
    lastSweepAt: Date?,
    now: Date = Date(),
    throttleInterval: TimeInterval = defaultSweepThrottleInterval,
    force: Bool = false
  ) -> Bool {
    guard period != .never else { return false }
    if force { return true }
    guard let lastSweepAt else { return true }
    let elapsed = now.timeIntervalSince(lastSweepAt)
    return elapsed >= throttleInterval || elapsed < 0
  }
}
