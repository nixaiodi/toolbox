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
}
