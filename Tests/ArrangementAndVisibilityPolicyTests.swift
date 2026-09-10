// Copyright 2026 Toolbox. All rights reserved.
//
// ArrangementAndVisibilityPolicyTests.swift
// 两个纯逻辑策略的回归资产：
//  1. ArrangementUndoPolicy —— 分屏撤销只在"同区段且未过期"时生效
//     （2026-09-10 用户反馈：拖到左线条再拖右线条，第二次会被撤销分支吞掉）；
//  2. WindowVisibilityPolicy —— "窗口事实上不可见"的判定与拉回可见区的目标原点
//     （2026-09-10 用户反馈：解除吸附后重接外接屏，窗口停在外接屏之外）。
//
// 坐标约定：与 EdgeDockCoordinator 调用点一致，使用 AppKit 全局坐标
// （左下原点、y 向上）。屏幕数据取自用户实机：内建 1710×1073(2x)、Redmi 1920×1080(1x)。

import Foundation

@main
struct ArrangementAndVisibilityPolicyTests {
  static func main() {
    testUndoPolicy()
    testVisibilityPolicy()
    print("ARRANGEMENT_AND_VISIBILITY_POLICY_OK")
  }

  // MARK: - 撤销判定

  private static func testUndoPolicy() {
    let now = Date()
    let ttl: TimeInterval = 120

    // 同区段且未过期 → 撤销（基线行为，必须保留）
    precondition(
      ArrangementUndoPolicy.decide(savedZone: 2, savedAt: now, now: now, requestedZone: 2, ttl: ttl) == .undo,
      "同区段未过期必须撤销"
    )
    // 换区段 → 正常排列（本用例守护的就是这条：左半屏 → 右半屏不该被当成撤销）
    precondition(
      ArrangementUndoPolicy.decide(savedZone: 0, savedAt: now, now: now, requestedZone: 2, ttl: ttl) == .arrange,
      "换区段必须按新目标排列，不能被撤销分支吞掉"
    )
    precondition(
      ArrangementUndoPolicy.decide(savedZone: 1, savedAt: now, now: now, requestedZone: 0, ttl: ttl) == .arrange,
      "全屏 → 左半屏同样是换区段，必须排列"
    )
    // 过期 → 排列（同区段也一样）
    let expired = now.addingTimeInterval(-(ttl + 1))
    precondition(
      ArrangementUndoPolicy.decide(savedZone: 2, savedAt: expired, now: now, requestedZone: 2, ttl: ttl) == .arrange,
      "过期后同区段也不再撤销"
    )
    precondition(
      ArrangementUndoPolicy.decide(savedZone: 0, savedAt: expired, now: now, requestedZone: 2, ttl: ttl) == .arrange,
      "过期后换区段必须排列"
    )
    // 边界：恰好等于 TTL 仍算未过期（<= 语义）
    let exactlyTTL = now.addingTimeInterval(-ttl)
    precondition(
      ArrangementUndoPolicy.decide(savedZone: 1, savedAt: exactlyTTL, now: now, requestedZone: 1, ttl: ttl) == .undo,
      "恰好 TTL 边界必须视为未过期"
    )
  }

  // MARK: - 可见性判定

  private static func testVisibilityPolicy() {
    // 用户实机屏幕
    let builtIn = CGRect(x: 0, y: 0, width: 1710, height: 1073)
    let redmi = CGRect(x: 1710, y: 442, width: 1920, height: 1080)
    let frames = [builtIn, redmi]

    // 1. EdgeDock 停放位（右边缘 maxX-1，只剩 1pt 宽的缝）→ 必须判定为"事实上不可见"
    let parked = CGRect(x: 3629, y: 900, width: 1904, height: 929)
    precondition(
      WindowVisibilityPolicy.isEffectivelyOffscreen(windowFrame: parked, screenFrames: frames),
      "停在边缘只露 1pt 必须算不可见"
    )

    // 2. 解除吸附后被打断在动画起点（slideStartX = 屏幕右侧 +300）→ 完全屏外
    let slideStart = CGRect(x: 3930, y: 900, width: 1904, height: 929)
    precondition(
      WindowVisibilityPolicy.isEffectivelyOffscreen(windowFrame: slideStart, screenFrames: frames),
      "动画起点（屏幕右侧 +300）必须算屏外"
    )

    // 3. 正常停在内建屏上的窗口 → 可见
    let onBuiltIn = CGRect(x: 0, y: 100, width: 1600, height: 900)
    precondition(
      !WindowVisibilityPolicy.isEffectivelyOffscreen(windowFrame: onBuiltIn, screenFrames: frames),
      "完全落在内建屏内的窗口必须算可见"
    )

    // 4. 边界：恰好 40pt 可见 → 可见；39pt → 不可见
    let exactly40 = CGRect(x: -100, y: 100, width: 140, height: 900)
    precondition(
      !WindowVisibilityPolicy.isEffectivelyOffscreen(windowFrame: exactly40, screenFrames: frames),
      "恰好 40pt 可见视为可见（阈值闭区间）"
    )
    let only39 = CGRect(x: -101, y: 100, width: 140, height: 900)
    precondition(
      WindowVisibilityPolicy.isEffectivelyOffscreen(windowFrame: only39, screenFrames: frames),
      "只剩 39pt 可见视为不可见"
    )

    // 5. 救援原点：停放窗口 → 回到最近屏幕（Redmi）的可见区内
    guard let parkedTarget = WindowVisibilityPolicy.rescueOrigin(windowFrame: parked, visibleFrames: frames) else {
      fatalError("停放窗口必须能算出救援位置")
    }
    precondition(parkedTarget.x == 1710 + 1920 - 1904, "应贴到 Redmi 右边缘内侧：\(parkedTarget)")
    precondition(parkedTarget.y >= redmi.minY && parkedTarget.y <= redmi.maxY - 929, "Y 必须落在 Redmi 可见区：\(parkedTarget)")

    // 6. 救援原点：动画起点 → 同样回到 Redmi 可见区（而不是继续留在屏外）
    guard let slideTarget = WindowVisibilityPolicy.rescueOrigin(windowFrame: slideStart, visibleFrames: frames) else {
      fatalError("屏外窗口必须能算出救援位置")
    }
    precondition(slideTarget.x == 1710 + 1920 - 1904, "应拉回 Redmi 右边缘内侧：\(slideTarget)")
    precondition(
      !WindowVisibilityPolicy.isEffectivelyOffscreen(
        windowFrame: CGRect(origin: slideTarget, size: slideStart.size), screenFrames: frames
      ),
      "救援后的位置必须可见"
    )

    // 7. 窗口比屏幕还大 → 钳到该屏左上角，保证标题栏可达
    let huge = CGRect(x: 5000, y: 5000, width: 4000, height: 3000)
    guard let hugeTarget = WindowVisibilityPolicy.rescueOrigin(windowFrame: huge, visibleFrames: [builtIn]) else {
      fatalError("超大窗口必须能算出救援位置")
    }
    precondition(hugeTarget == CGPoint(x: builtIn.minX, y: builtIn.minY), "超大窗口应钳到屏幕左上角：\(hugeTarget)")

    // 8. 无屏幕 → nil（调用方跳过救援）
    precondition(
      WindowVisibilityPolicy.rescueOrigin(windowFrame: parked, visibleFrames: []) == nil,
      "无屏幕时必须返回 nil"
    )

    // 9. 落点策略：显示器变化 → 最近屏幕**居中**
    guard let centered = WindowVisibilityPolicy.rescueOrigin(
      windowFrame: parked, visibleFrames: frames, placement: .centerOnNearestScreen
    ) else { fatalError("居中救援必须能算出位置") }
    precondition(centered.x == 1710 + (1920 - 1904) / 2, "居中 X 必须落在 Redmi 中央：\(centered)")
    precondition(centered.y == (redmi.midY - 929 / 2).rounded(), "居中 Y 必须落在 Redmi 中央：\(centered)")
    precondition(
      !WindowVisibilityPolicy.isEffectivelyOffscreen(
        windowFrame: CGRect(origin: centered, size: parked.size), screenFrames: frames
      ),
      "居中后的位置必须可见"
    )

    // 10. 落点策略：解除吸附 → 优先回到"原恢复位置"（只要它可见）
    // 用一个两块屏都放得下的窗口（被钳制的超大窗口会失去 X 自由度，不用于本用例）
    let parkedFitting = CGRect(x: 3629, y: 900, width: 900, height: 700)
    let remembered = CGPoint(x: 100, y: 300)
    let preferred = WindowVisibilityPolicy.rescueOrigin(
      windowFrame: parkedFitting, visibleFrames: frames,
      placement: .clampIntoNearestScreen, preferredOrigin: remembered
    )
    precondition(preferred == remembered, "原恢复位置可见时必须原样使用：\(String(describing: preferred))")

    // 11. 原恢复位置已不可见（例如目标屏已拔掉）→ 仍要钳进当前屏幕的可见区
    let staleTarget = CGPoint(x: 3000, y: 1200)
    guard let stale = WindowVisibilityPolicy.rescueOrigin(
      windowFrame: parkedFitting, visibleFrames: [builtIn],
      placement: .clampIntoNearestScreen, preferredOrigin: staleTarget
    ) else { fatalError("陈旧目标必须能算出位置") }
    precondition(stale.x <= builtIn.maxX - parkedFitting.width && stale.y <= builtIn.maxY - parkedFitting.height,
                 "陈旧目标必须被钳进当前屏幕可见区：\(stale)")

    // 12. 返回原点必须是整点（像素对齐）
    for point in [centered, parkedTarget, stale, hugeTarget] {
      precondition(point.x == point.x.rounded() && point.y == point.y.rounded(),
                   "救援原点必须取整：\(point)")
    }

    // 13. 记得"它本该在哪块屏"时，居中要落到那块屏（而不是窗口此刻被丢到的那块）
    let rememberedOnBuiltIn = CGPoint(x: 400, y: 300)
    guard let centeredOnBuiltIn = WindowVisibilityPolicy.rescueOrigin(
      windowFrame: parkedFitting, visibleFrames: frames,
      placement: .centerOnNearestScreen, preferredOrigin: rememberedOnBuiltIn
    ) else { fatalError("带记忆的居中必须能算出位置") }
    precondition(
      centeredOnBuiltIn == CGPoint(x: (builtIn.width - parkedFitting.width) / 2,
                                   y: ((builtIn.height - parkedFitting.height) / 2).rounded()),
      "记忆在主屏时必须居中到主屏：\(centeredOnBuiltIn)"
    )
    precondition(centeredOnBuiltIn.x < builtIn.maxX, "落点必须在主屏范围内")
  }
}
