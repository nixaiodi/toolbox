// Copyright 2026 Toolbox. All rights reserved.
//
// EdgeDockSessionLivenessPolicyTests.swift
// 门禁（EDGE-DEAD-1）：保护 EdgeDock 僵尸会话判定、不误杀在屏外/隐身/非打包进程活窗口及 settle 报错分类。

import CoreGraphics
import Foundation

@main
struct EdgeDockSessionLivenessPolicyTests {
  private static func desc(wid: UInt32, pid: pid_t, onscreen: Bool = true, alpha: Double = 1.0, x: Double = 0) -> [String: Any] {
    [
      kCGWindowNumber as String: NSNumber(value: wid),
      kCGWindowOwnerPID as String: NSNumber(value: pid),
      kCGWindowIsOnscreen as String: NSNumber(value: onscreen),
      kCGWindowAlpha as String: NSNumber(value: alpha),
      kCGWindowBounds as String: ["X": x, "Y": 0, "Width": 800, "Height": 600],
    ]
  }

  static func main() {
    // 1. API 返回 nil 且进程未确认退出 → 保守不删
    let s1 = EdgeDockSessionLivenessPolicy.SessionProbeInput(
      key: "100_200", pid: 100, windowID: 200, isAppTerminated: false
    )
    let s1Nil = EdgeDockSessionLivenessPolicy.SessionProbeInput(
      key: "101_201", pid: 101, windowID: 201, isAppTerminated: nil
    )
    precondition(
      EdgeDockSessionLivenessPolicy.deadSessionKeys(sessions: [s1, s1Nil], windowDescriptions: nil).isEmpty,
      "API 不可判时绝不能误删活窗口"
    )

    // 2. API 返回 nil 但进程明确已退出 → 判死
    let sDeadApp = EdgeDockSessionLivenessPolicy.SessionProbeInput(
      key: "102_202", pid: 102, windowID: 202, isAppTerminated: true
    )
    precondition(
      EdgeDockSessionLivenessPolicy.deadSessionKeys(sessions: [s1, sDeadApp], windowDescriptions: nil) == ["102_202"],
      "已退出进程的会话即使 API 返回 nil 也应清理"
    )

    // 3. windowID == 0 → 判死
    let sZeroWID = EdgeDockSessionLivenessPolicy.SessionProbeInput(
      key: "103_0", pid: 103, windowID: 0, isAppTerminated: false
    )
    precondition(
      EdgeDockSessionLivenessPolicy.deadSessionKeys(sessions: [sZeroWID], windowDescriptions: []) == ["103_0"],
      "无效 windowID(0) 应清理"
    )

    // 4. Chrome 单窗关闭（进程仍活着但描述数组缺少该 WID，例如返回 []）→ 判死
    let chromeClosed = EdgeDockSessionLivenessPolicy.SessionProbeInput(
      key: "86633_13455", pid: 86633, windowID: 13455, isAppTerminated: false
    )
    precondition(
      EdgeDockSessionLivenessPolicy.deadSessionKeys(sessions: [chromeClosed], windowDescriptions: []) == ["86633_13455"],
      "App 未退出但单窗已从 WindowServer 消失时必须判定为死会话"
    )

    // 5. 描述存在但 PID 不匹配 → 判死
    precondition(
      EdgeDockSessionLivenessPolicy.deadSessionKeys(
        sessions: [chromeClosed],
        windowDescriptions: [desc(wid: 13455, pid: 99999)]
      ) == ["86633_13455"],
      "WID 归属 PID 不匹配时不能视为同一活窗口"
    )

    // 6. 未打包 CLI/Java/Python GUI（isAppTerminated == nil）只要描述命中即判活
    precondition(
      EdgeDockSessionLivenessPolicy.deadSessionKeys(
        sessions: [s1Nil],
        windowDescriptions: [desc(wid: 201, pid: 101)]
      ).isEmpty,
      "NSRunningApplication 为 nil 的活跃 GUI 进程不能误杀"
    )

    // 7. deepHidden(-20000) / alpha=0.01 / 不在屏(跨 Space/最小化/⌘H) → 必须判活
    let deepHidden = EdgeDockSessionLivenessPolicy.SessionProbeInput(
      key: "300_301", pid: 300, windowID: 301, isAppTerminated: false
    )
    precondition(
      EdgeDockSessionLivenessPolicy.deadSessionKeys(
        sessions: [deepHidden],
        windowDescriptions: [desc(wid: 301, pid: 300, onscreen: false, alpha: 0.01, x: -20000)]
      ).isEmpty,
      "处于 deepHidden/隐身/其他 Space/最小化的活窗口绝不能误杀"
    )

    // 8. 实机 CoreGraphics 桥接回归：不存在的 CGWindowID 必须返回空数组而非 nil
    let missingDesc = EdgeDockSessionLivenessPolicy.windowDescriptions(for: [UInt32.max - 1])
    precondition(
      missingDesc != nil && missingDesc!.isEmpty,
      "不存在的 CGWindowID 经 CGWindowListCreateDescriptionFromArray 应返回空数组 []"
    )

    // 9. hideSettle 报错分类：dead window + current=nil 不弹窗；活窗口仍报错
    precondition(
      !EdgeDockSessionLivenessPolicy.shouldReportHideSettleFailure(currentPosition: nil, isWindowAlive: false),
      "已销毁窗口在 hideSettle 超时时不准误弹「窗口吸附异常，请重试」"
    )
    precondition(
      EdgeDockSessionLivenessPolicy.shouldReportHideSettleFailure(currentPosition: nil, isWindowAlive: true),
      "存活窗口 AX 读取失败仍应提示异常"
    )
    precondition(
      EdgeDockSessionLivenessPolicy.shouldReportHideSettleFailure(currentPosition: CGPoint(x: 100, y: 100), isWindowAlive: true),
      "存活窗口未收敛仍应提示异常"
    )

    print("EDGE_DOCK_LIVENESS_OK")
  }
}
