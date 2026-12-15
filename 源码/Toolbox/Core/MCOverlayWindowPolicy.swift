// Copyright 2026 Toolbox. All rights reserved.
//
// MCOverlayWindowPolicy.swift
// MC 宿主覆盖窗描述查询与匹配策略（纯逻辑 + CoreGraphics 桥接，可门禁回归）。
//
// 2026-11-28 根因修复（BUGFIX-1 回归）：
// `CGWindowListCreateDescriptionFromArray` 的参数是存放裸 `CGWindowID`
// 整数值（`const void *`、`callbacks = nil`）的 `CFArray`，不能传
// `[NSNumber] as CFArray`。传入 `NSNumber` 对象数组时 CoreGraphics 会
// 静默返回空数组 `[]`，导致 `activeHostMCOverlayExists` 恒返回 `false`，
// 进而使 811/815 检测与看门狗全面失效（调度中心无红点、快捷键失灵）。

import CoreGraphics
import Foundation

enum MCOverlayWindowPolicy {

  /// 构造供 `CGWindowListCreateDescriptionFromArray` 使用的裸 `CGWindowID` `CFArray`。
  static func makeCGWindowIDCFArray(_ wids: [UInt32]) -> CFArray? {
    var ptrs: [UnsafeRawPointer?] = []
    ptrs.reserveCapacity(wids.count)
    for wid in wids where wid != 0 {
      ptrs.append(UnsafeRawPointer(bitPattern: UInt(wid)))
    }
    guard !ptrs.isEmpty else { return nil }
    return ptrs.withUnsafeMutableBufferPointer { buf in
      CFArrayCreate(nil, buf.baseAddress, buf.count, nil)
    }
  }

  /// 查询指定窗口 ID 列表的 CoreGraphics 窗口描述。
  /// - Returns: `[]` 表示无有效非零窗口 ID；`nil` 表示 API 不可判。
  static func windowDescriptions(for wids: [UInt32]) -> [[String: Any]]? {
    let validWids = wids.filter { $0 != 0 }
    guard !validWids.isEmpty else { return [] }
    guard let idArray = makeCGWindowIDCFArray(validWids),
          let list = CGWindowListCreateDescriptionFromArray(idArray) as? [[String: Any]] else {
      return nil
    }
    return list
  }

  /// 判断窗口描述列表中是否存在在屏的 MC 宿主（WindowManager / Dock）layer 2–19 覆盖窗。
  static func containsActiveHostMCOverlay(
    in descriptions: [[String: Any]],
    hostPids: Set<pid_t>
  ) -> Bool {
    guard !hostPids.isEmpty else { return false }
    for w in descriptions {
      guard let pid = w[kCGWindowOwnerPID as String] as? pid_t,
            hostPids.contains(pid),
            let layer = w[kCGWindowLayer as String] as? Int,
            (2...19).contains(layer),
            (w[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue == true else {
        continue
      }
      let winName = w[kCGWindowName as String] as? String
      if winName == "Wallpaper" { continue }
      return true
    }
    return false
  }

  /// 判断窗口描述列表中是否包含任意宿主（WindowManager / Dock）创建的非壁纸窗口（不要求已 onscreen/升层）。
  /// 用于 811 突发通道识别宿主刚创建但尚未升层上屏的覆盖窗，同时排除输入法/普通应用候选窗的误入。
  static func containsAnyHostWindow(
    in descriptions: [[String: Any]],
    hostPids: Set<pid_t>
  ) -> Bool {
    guard !hostPids.isEmpty else { return false }
    for w in descriptions {
      guard let pid = w[kCGWindowOwnerPID as String] as? pid_t,
            hostPids.contains(pid) else {
        continue
      }
      let winName = w[kCGWindowName as String] as? String
      if winName == "Wallpaper" { continue }
      return true
    }
    return false
  }

  /// 判断窗口是否在 WindowServer 816 (`windowOrderedOut`) 的监听集内。
  /// 必须同时覆盖临时突发监听集与持久宿主覆盖窗复用池，否则 `WindowManager` 复用池窗口退场时
  /// 回调线程会直接丢弃 816 事件，导致 MC 无法收到退出信号。
  static func isWatchedWindow(
    _ wid: UInt32,
    temporaryWids: [UInt32: TimeInterval],
    persistentHostWids: Set<UInt32>
  ) -> Bool {
    temporaryWids[wid] != nil || persistentHostWids.contains(wid)
  }

  /// MC 覆盖层表面不可见时的失活判定结果。
  enum AbsentDeactivationDecision: Equatable {
    case keepActive
    case scheduleConfirmation
  }

  /// 评估在 `exposeSurfacePresent() == false` 时 MC 会话的失活策略。
  static func absentDeactivationDecision(
    isSpaceRebuildWindow: Bool,
    overlayGone: Bool?,
    withinSignalGrace: Bool,
    hasCachedContent: Bool
  ) -> AbsentDeactivationDecision {
    if isSpaceRebuildWindow {
      return .keepActive
    }
    if let overlayGone {
      // overlayGone == false：单屏等场景覆盖窗明确仍在场，禁止误杀；
      // overlayGone == true：双通道一致确认宿主 layer 2–19 覆盖窗已全部退场，
      // 不再被旧缩略图缓存或 2.5s 信号余晖锁死，交由 +0.6s 单发复检收口。
      return overlayGone ? .scheduleConfirmation : .keepActive
    }
    return (withinSignalGrace || hasCachedContent) ? .keepActive : .scheduleConfirmation
  }
}
