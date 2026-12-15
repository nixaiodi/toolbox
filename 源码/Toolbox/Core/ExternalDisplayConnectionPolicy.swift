// Copyright 2026 Toolbox. All rights reserved.
//
// ExternalDisplayConnectionPolicy.swift
// 外接屏「软件断开 / 物理拔线判别 / 启动自愈」纯逻辑策略（DISPLAY-2）
//
// 门禁 ExternalDisplayConnectionPolicyTests 保护以下契约：
//   1. 硬件身份识别：区分真实物理外接屏（vendor/model 非 0）与 Apple Silicon 空显示管线（全 0）；
//   2. 断开态对账：区分「仍在软件断开中」「系统/用户手动重连」「断开期间物理拔线」；
//   3. 启动自愈：仅对仍物理连接且处于 offline 的历史断开屏执行自动重连，绝不误触空管线；
//   4. 动作路径选择：仅在「未开兼容仅遮黑」且「私有连接器可用」时走软断开，否则自动回退遮黑。

import Foundation

/// 外接显示器硬件身份快照（可持久化，用于跨重启/崩毁自愈与物理拔线判定）
struct ExternalDisplayIdentity: Codable, Equatable {
  let displayID: UInt32
  let vendorNumber: UInt32
  let modelNumber: UInt32
  let serialNumber: UInt32
  let unitNumber: UInt32
  let name: String
  let pixelWidth: Int
  let pixelHeight: Int

  /// Apple Silicon 未接物理屏的空显示管线（CGSGetDisplayList 会返回）vendor/model 均为 0
  var isPhysicalHardwarePresent: Bool {
    vendorNumber != 0 || modelNumber != 0
  }

  /// 匹配同一块物理显示器（优先硬件指纹，允许 displayID 在端口枚举波动时匹配）
  func matchesHardware(_ other: ExternalDisplayIdentity) -> Bool {
    if isPhysicalHardwarePresent && other.isPhysicalHardwarePresent {
      guard vendorNumber == other.vendorNumber, modelNumber == other.modelNumber else {
        return false
      }
      if serialNumber != 0 || other.serialNumber != 0 {
        return serialNumber == other.serialNumber
      }
      return unitNumber == other.unitNumber || displayID == other.displayID
    }
    return displayID == other.displayID
  }
}

/// 息屏动作执行路径
enum ExternalDisplayPreferredAction: Equatable {
  /// 通过 CGSConfigureDisplayEnabled(false) 从桌面拓扑断开（类似拔掉 HDMI）
  case disconnect
  /// 走全黑覆盖窗（+ 可选 DDC 软关）兼容路径
  case blackoutFallback
}

/// 休眠前尝试恢复外接屏后的台账处置策略
enum ExternalDisplaySleepRecoveryDisposition: Equatable {
  /// 目标屏已在线或无需恢复，可清空断开台账
  case cleared
  /// 提交失败（如 err=1014）或尚未上线，保留台账待系统唤醒后补连
  case keepForWakeRetry
}

/// 屏幕参数变化时对「已软件断开显示器」的对账结果
struct ExternalDisplayReconcileOutcome: Equatable {
  let remainingDisconnected: [ExternalDisplayIdentity]
  let cameBackOnline: [ExternalDisplayIdentity]
  let physicallyUnplugged: [ExternalDisplayIdentity]
}

/// 主显示器分辨率模式快照（用于断开外接屏后保持内建屏原分辨率不变）
struct ExternalDisplayModeSnapshot: Equatable {
  let ioDisplayModeID: Int32
  let width: Int
  let height: Int
  let pixelWidth: Int
  let pixelHeight: Int
  let refreshRate: Double

  var hasSameResolution: Bool { width > 0 && height > 0 && pixelWidth > 0 && pixelHeight > 0 }
}

/// 外接屏软件断开纯逻辑策略（无 I/O、无 AppKit 依赖）
enum ExternalDisplayConnectionPolicy {

  static func needsModeRestore(
    current: ExternalDisplayModeSnapshot?,
    target: ExternalDisplayModeSnapshot
  ) -> Bool {
    guard target.hasSameResolution, let current else { return false }
    return current.width != target.width
      || current.height != target.height
      || current.pixelWidth != target.pixelWidth
      || current.pixelHeight != target.pixelHeight
  }

  static func bestMatchingModeIndex(
    for target: ExternalDisplayModeSnapshot,
    in candidates: [ExternalDisplayModeSnapshot]
  ) -> Int? {
    if let exact = candidates.firstIndex(where: {
      $0.ioDisplayModeID == target.ioDisplayModeID
        && $0.width == target.width
        && $0.height == target.height
        && $0.pixelWidth == target.pixelWidth
        && $0.pixelHeight == target.pixelHeight
    }) {
      return exact
    }

    let sameResIndices = candidates.indices.filter {
      let c = candidates[$0]
      return c.width == target.width
        && c.height == target.height
        && c.pixelWidth == target.pixelWidth
        && c.pixelHeight == target.pixelHeight
    }
    guard !sameResIndices.isEmpty else { return nil }

    return sameResIndices.min { lhs, rhs in
      abs(candidates[lhs].refreshRate - target.refreshRate)
        < abs(candidates[rhs].refreshRate - target.refreshRate)
    }
  }

  static func preferredAction(
    softwareOnly: Bool,
    connectorAvailable: Bool
  ) -> ExternalDisplayPreferredAction {
    if !softwareOnly && connectorAvailable {
      return .disconnect
    }
    return .blackoutFallback
  }

  static func reconcileDisconnected(
    recorded: [ExternalDisplayIdentity],
    onlineIDs: Set<UInt32>,
    cgsSnapshots: [ExternalDisplayIdentity]
  ) -> ExternalDisplayReconcileOutcome {
    var remaining: [ExternalDisplayIdentity] = []
    var onlineAgain: [ExternalDisplayIdentity] = []
    var unplugged: [ExternalDisplayIdentity] = []

    for record in recorded {
      if onlineIDs.contains(record.displayID) {
        onlineAgain.append(record)
        continue
      }

      if let matched = matchSnapshot(for: record, in: cgsSnapshots) {
        if onlineIDs.contains(matched.displayID) {
          onlineAgain.append(matched)
        } else if matched.isPhysicalHardwarePresent {
          // 物理硬件仍在，且处于离线态：保留记录并同步最新 displayID（保留原名称与分辨率）
          let updated = ExternalDisplayIdentity(
            displayID: matched.displayID,
            vendorNumber: matched.vendorNumber,
            modelNumber: matched.modelNumber,
            serialNumber: matched.serialNumber,
            unitNumber: matched.unitNumber,
            name: record.name,
            pixelWidth: record.pixelWidth,
            pixelHeight: record.pixelHeight
          )
          remaining.append(updated)
        } else {
          unplugged.append(record)
        }
      } else {
        unplugged.append(record)
      }
    }

    return ExternalDisplayReconcileOutcome(
      remainingDisconnected: remaining,
      cameBackOnline: onlineAgain,
      physicallyUnplugged: unplugged
    )
  }

  static func reconnectTargetIDs(
    recorded: [ExternalDisplayIdentity],
    onlineIDs: Set<UInt32>,
    cgsSnapshots: [ExternalDisplayIdentity]
  ) -> [UInt32] {
    var ids: [UInt32] = []
    var seen = Set<UInt32>()

    for record in recorded {
      if let matched = matchSnapshot(for: record, in: cgsSnapshots) {
        if matched.isPhysicalHardwarePresent,
           !onlineIDs.contains(matched.displayID),
           seen.insert(matched.displayID).inserted {
          ids.append(matched.displayID)
        }
      } else if cgsSnapshots.isEmpty,
                !onlineIDs.contains(record.displayID),
                seen.insert(record.displayID).inserted {
        ids.append(record.displayID)
      }
    }
    return ids
  }

  static func startupRecoveryIDs(
    persisted: [ExternalDisplayIdentity],
    onlineIDs: Set<UInt32>,
    cgsSnapshots: [ExternalDisplayIdentity]
  ) -> [UInt32] {
    guard !persisted.isEmpty, !cgsSnapshots.isEmpty else { return [] }
    var ids: [UInt32] = []
    var seen = Set<UInt32>()

    for record in persisted {
      guard let matched = matchSnapshot(for: record, in: cgsSnapshots),
            matched.isPhysicalHardwarePresent,
            !onlineIDs.contains(matched.displayID) else {
        continue
      }
      if seen.insert(matched.displayID).inserted {
        ids.append(matched.displayID)
      }
    }
    return ids
  }

  /// 休眠前尝试重连后判定是否可清理断开台账（防止 err=1014 或未完成握手时误删记录）
  static func sleepRecoveryDisposition(
    recorded: [ExternalDisplayIdentity],
    reconnectTargetIDs: [UInt32],
    committed: Bool,
    onlineAfter: Set<UInt32>
  ) -> ExternalDisplaySleepRecoveryDisposition {
    guard !recorded.isEmpty, !reconnectTargetIDs.isEmpty else { return .cleared }
    guard committed else { return .keepForWakeRetry }
    let allOnline = reconnectTargetIDs.allSatisfy { onlineAfter.contains($0) }
    return allOnline ? .cleared : .keepForWakeRetry
  }

  /// 应用退出前恢复时，仅当无待恢复目标或提交成功才允许清除持久化自愈记录
  static func terminationShouldClearPersisted(
    targetIDs: [UInt32],
    committed: Bool
  ) -> Bool {
    targetIDs.isEmpty || committed
  }

  /// 识别「当前未记录在案、不在 online 列表、但 WindowServer 仍有物理硬件指纹」的孤立已禁用外接屏
  static func orphanedDisabledDisplays(
    onlineIDs: Set<UInt32>,
    cgsSnapshots: [ExternalDisplayIdentity]
  ) -> [ExternalDisplayIdentity] {
    cgsSnapshots.filter { snapshot in
      snapshot.isPhysicalHardwarePresent && !onlineIDs.contains(snapshot.displayID)
    }
  }

  private static func matchSnapshot(
    for record: ExternalDisplayIdentity,
    in snapshots: [ExternalDisplayIdentity]
  ) -> ExternalDisplayIdentity? {
    if let exact = snapshots.first(where: { $0.displayID == record.displayID }) {
      if exact.isPhysicalHardwarePresent && (!record.isPhysicalHardwarePresent || record.matchesHardware(exact)) {
        return exact
      }
      if !exact.isPhysicalHardwarePresent {
        // 原 displayID 已成空管线：继续按硬件指纹找是否挪到了别号，找不到即判拔线
        return snapshots.first { $0.isPhysicalHardwarePresent && record.isPhysicalHardwarePresent && record.matchesHardware($0) }
      }
    }
    guard record.isPhysicalHardwarePresent else { return nil }
    return snapshots.first { $0.isPhysicalHardwarePresent && record.matchesHardware($0) }
  }
}
