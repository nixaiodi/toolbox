// Copyright 2026 Toolbox. All rights reserved.
//
// RetentionCleanupPolicyTests.swift
// 共用定时清理策略纯逻辑门禁（覆盖剪贴板与截图清理周期、过期边界、节流与关停保护）

import Foundation

private func assertEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String) {
  if actual != expected {
    fputs("FAIL: \(message) — expected \(expected), got \(actual)\n", stderr)
    exit(1)
  }
}

private func assertTrue(_ cond: Bool, _ message: String) {
  if !cond {
    fputs("FAIL: \(message)\n", stderr)
    exit(1)
  }
}

private func assertFalse(_ cond: Bool, _ message: String) {
  assertTrue(!cond, message)
}

@main
enum RetentionCleanupPolicyTests {
  static func main() {
    // 1. 档位与持久化安全兜底
    assertEqual(RetentionCleanupPeriod.allCases.map(\.rawValue), [0, 1, 3, 5, 7, 30], "应支持不清理及 1/3/5/7/30 天档位")
    assertEqual(RetentionCleanupPeriod.from(rawDays: nil), .never, "缺省值应默认为不清理")
    assertEqual(RetentionCleanupPeriod.from(rawDays: -5), .never, "负数应兜底为不清理")
    assertEqual(RetentionCleanupPeriod.from(rawDays: 14), .never, "未知天数应兜底为不清理")
    assertEqual(RetentionCleanupPeriod.from(rawDays: 7), .sevenDays, "合法天数应精准还原")

    // 2. 不清理模式下绝对不产出任何过期条目
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    assertTrue(RetentionCleanupPolicy.cutoffDate(for: .never, now: now) == nil, "不清理模式不应存在截止时间")
    assertFalse(RetentionCleanupPolicy.isExpired(timestamp: .distantPast, period: .never, now: now), "不清理模式不得判定任何记录过期")

    // 3. 1/3/5/7/30 天精确边界判定（到期即清理，未到期保留）
    for period in RetentionCleanupPeriod.allCases where period != .never {
      let span = TimeInterval(period.rawValue) * 86_400
      let exactBoundary = now.addingTimeInterval(-span)
      let oneSecondOlder = exactBoundary.addingTimeInterval(-1)
      let oneSecondNewer = exactBoundary.addingTimeInterval(1)

      assertTrue(RetentionCleanupPolicy.isExpired(timestamp: exactBoundary, period: period, now: now), "\(period.displayName) 恰好到达边界应判定过期")
      assertTrue(RetentionCleanupPolicy.isExpired(timestamp: oneSecondOlder, period: period, now: now), "\(period.displayName) 超期 1 秒应判定过期")
      assertFalse(RetentionCleanupPolicy.isExpired(timestamp: oneSecondNewer, period: period, now: now), "\(period.displayName) 差 1 秒到期应保留")
    }

    // 4. 剪贴板（UUID）与截图文件（URL）共用同一 expiredIDs 筛选逻辑
    let idOldPinned = UUID()
    let idOldLoose = UUID()
    let idFresh = UUID()
    let clipEntries = [
      RetentionCleanupEntry(id: idOldPinned, timestamp: now.addingTimeInterval(-3 * 86_400 - 10)),
      RetentionCleanupEntry(id: idOldLoose, timestamp: now.addingTimeInterval(-3 * 86_400)),
      RetentionCleanupEntry(id: idFresh, timestamp: now.addingTimeInterval(-2 * 86_400)),
    ]
    let expiredClip = RetentionCleanupPolicy.expiredIDs(entries: clipEntries, period: .threeDays, now: now)
    assertEqual(expiredClip, [idOldPinned, idOldLoose], "到期后所有超期记录（不区分是否 Pin）均应进入清理列表")

    let oldShot = URL(fileURLWithPath: "/tmp/old.png")
    let freshShot = URL(fileURLWithPath: "/tmp/fresh.png")
    let shotEntries = [
      RetentionCleanupEntry(id: oldShot, timestamp: now.addingTimeInterval(-7 * 86_400 - 60)),
      RetentionCleanupEntry(id: freshShot, timestamp: now.addingTimeInterval(-6 * 86_400)),
    ]
    let expiredShots = RetentionCleanupPolicy.expiredIDs(entries: shotEntries, period: .sevenDays, now: now)
    assertEqual(expiredShots, [oldShot], "截图文件超过 7 天应进入清理列表")
    assertEqual(RetentionCleanupPolicy.expiredIDs(entries: shotEntries, period: .never, now: now), [], "切换回不清理时应返回空")

    // 5. 节流与开关/时钟回拨保护
    assertFalse(
      RetentionCleanupPolicy.shouldRunSweep(period: .never, lastSweepAt: nil, now: now, force: true),
      "关闭自动清理时即便 force=true 也不得触发扫盘"
    )
    assertTrue(
      RetentionCleanupPolicy.shouldRunSweep(period: .oneDay, lastSweepAt: nil, now: now, force: false),
      "首次扫描应立即允许执行"
    )
    assertFalse(
      RetentionCleanupPolicy.shouldRunSweep(
        period: .oneDay,
        lastSweepAt: now.addingTimeInterval(-1_800),
        now: now,
        force: false
      ),
      "节流窗口内非强制调用应跳过"
    )
    assertTrue(
      RetentionCleanupPolicy.shouldRunSweep(
        period: .oneDay,
        lastSweepAt: now.addingTimeInterval(-1_800),
        now: now,
        force: true
      ),
      "用户改短配置或手动强制时应突破节流"
    )
    assertTrue(
      RetentionCleanupPolicy.shouldRunSweep(
        period: .oneDay,
        lastSweepAt: now.addingTimeInterval(-3_600),
        now: now,
        force: false
      ),
      "达到节流阈值后应允许再次扫描"
    )
    assertTrue(
      RetentionCleanupPolicy.shouldRunSweep(
        period: .oneDay,
        lastSweepAt: now.addingTimeInterval(600),
        now: now,
        force: false
      ),
      "系统时间回拨时应自动解锁扫描避免长期卡死"
    )

    print("RetentionCleanupPolicyTests: all assertions passed")
  }
}
