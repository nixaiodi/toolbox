// Copyright 2026 Toolbox. All rights reserved.
//
// EdgeDockSessionLivenessPolicy.swift
// EdgeDock 吸附会话的窗口存活判定与 settle 失败分类策略（纯逻辑 + CoreGraphics 桥接，可门禁回归）。
//
// EDGE-DEAD-1（2026-12-03 李工报修）：
// 当已吸附的单窗口被关闭（而所属应用主进程仍在运行，如 Chrome/Electron 关闭单个窗口）时，
// NSWorkspace.didTerminateApplicationNotification 不会触发，旧实现会遗留僵尸 session，
// 表现为屏幕边缘残留高亮条、点击无窗口呼出，且解锁重吸附时 scheduleHideSettle 因读回
// current=nil 重试 2 秒后误弹「窗口吸附异常，请重试」。
//
// 判据红线：
// - 绝对不能用 CGWindowListCopyWindowInfo([.optionOnScreenOnly]) 判存活：deepHidden(20000px外)、
//   alpha=0.01、最小化、⌘H 隐藏、其他桌面 Space 的活窗口都会被 .optionOnScreenOnly 过滤掉。
// - 必须用公开 API CGWindowListCreateDescriptionFromArray（传入裸 CGWindowID CFArray），
//   直接按 windowID 向 WindowServer 查核；API 返回 nil 时保守不误删。
// - NSRunningApplication(processIdentifier:) 返回 nil 时（未打包 GUI 进程）不单独判死，
//   仅 .isTerminated == true 时判死。

import CoreGraphics
import Foundation

enum EdgeDockSessionLivenessPolicy {

  struct SessionProbeInput {
    let key: String
    let pid: pid_t
    let windowID: CGWindowID
    /// `NSRunningApplication(processIdentifier: pid)?.isTerminated`；
    /// 无 LaunchServices 注册的进程返回 `nil`，不单独判死。
    let isAppTerminated: Bool?
  }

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

  /// 批量查询指定窗口 ID 列表的 CoreGraphics 描述。
  /// - Returns: `[]` 表示无有效非零窗口 ID；`nil` 表示 API 不可判（调用方须保守处理）。
  static func windowDescriptions(for wids: [CGWindowID]) -> [[String: Any]]? {
    let validWids = wids.filter { $0 != 0 }
    guard !validWids.isEmpty else { return [] }
    guard let idArray = makeCGWindowIDCFArray(validWids),
          let list = CGWindowListCreateDescriptionFromArray(idArray) as? [[String: Any]] else {
      return nil
    }
    return list
  }

  /// 判定已失效（应当立即清理）的吸附会话 key 集合。
  /// - Parameters:
  ///   - sessions: 待核验的吸附会话快照。
  ///   - windowDescriptions: `windowDescriptions(for:)` 返回的结果；`nil` 时仅清理明确已退出进程的会话。
  static func deadSessionKeys(
    sessions: [SessionProbeInput],
    windowDescriptions: [[String: Any]]?
  ) -> Set<String> {
    guard !sessions.isEmpty else { return [] }

    var liveOwnerByWID: [UInt32: pid_t] = [:]
    if let descriptions = windowDescriptions {
      liveOwnerByWID.reserveCapacity(descriptions.count)
      for desc in descriptions {
        guard let wid = (desc[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
              let ownerPID = (desc[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
              wid != 0 else {
          continue
        }
        liveOwnerByWID[wid] = ownerPID
      }
    }

    var deadKeys: Set<String> = []
    for session in sessions {
      if session.isAppTerminated == true {
        deadKeys.insert(session.key)
        continue
      }
      if session.windowID == 0 {
        deadKeys.insert(session.key)
        continue
      }
      guard windowDescriptions != nil else {
        // API 不可判时保守保留，绝不误删活窗口
        continue
      }
      guard let liveOwnerPID = liveOwnerByWID[session.windowID],
            liveOwnerPID == session.pid else {
        deadKeys.insert(session.key)
        continue
      }
    }
    return deadKeys
  }

  /// hideSettle 重试耗尽时是否应向用户弹出「窗口吸附异常，请重试」。
  /// 若目标窗口已确认销毁（读回 nil 且窗口已死），应静默清理会话而不误报异常。
  static func shouldReportHideSettleFailure(
    currentPosition: CGPoint?,
    isWindowAlive: Bool
  ) -> Bool {
    if currentPosition == nil && !isWindowAlive {
      return false
    }
    return true
  }
}
