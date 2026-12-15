// Copyright 2026 Toolbox. All rights reserved.
//
// ExternalDisplayConnectionPolicyTests.swift
// 外接屏软件断开纯逻辑门禁（DISPLAY-2）

import Foundation

@main
struct ExternalDisplayConnectionPolicyTests {

  static func main() {
    testPreferredActionSelection()
    testPhysicalHardwareDetection()
    testReconcileKeepsDisconnectedPhysicalMonitor()
    testReconcileDetectsPhysicalUnplugEvenOnEmptyPipe()
    testReconcileDetectsExternalReconnect()
    testReconcileTracksShiftedDisplayIDByHardwareFingerprint()
    testStartupRecoveryIgnoresEmptyOrAlreadyOnline()
    testIdentityPersistenceRoundTrip()
    testModeRestoreDetectionAndMatching()
    testSleepRecoveryDispositionKeepsRecordsOnFailureOrPendingOnline()
    testTerminationShouldClearPersistedOnlyWhenCommittedOrEmpty()
    testOrphanedDisabledDisplaysFiltersOnlineAndEmptyPipes()
    print("ExternalDisplayConnectionPolicyTests: 全部通过")
  }

  private static func makeRedmi(id: UInt32 = 2, serial: UInt32 = 1) -> ExternalDisplayIdentity {
    ExternalDisplayIdentity(
      displayID: id,
      vendorNumber: 0x61A9,
      modelNumber: 0x23C3,
      serialNumber: serial,
      unitNumber: 1,
      name: "Redmi Monitor",
      pixelWidth: 1920,
      pixelHeight: 1080
    )
  }

  private static func makeEmptyPipe(id: UInt32) -> ExternalDisplayIdentity {
    ExternalDisplayIdentity(
      displayID: id,
      vendorNumber: 0,
      modelNumber: 0,
      serialNumber: 0,
      unitNumber: id,
      name: "",
      pixelWidth: 1,
      pixelHeight: 1
    )
  }

  private static func testPreferredActionSelection() {
    precondition(
      ExternalDisplayConnectionPolicy.preferredAction(softwareOnly: false, connectorAvailable: true) == .disconnect,
      "未开仅遮黑且私有连接器可用时必须首选软断开"
    )
    precondition(
      ExternalDisplayConnectionPolicy.preferredAction(softwareOnly: true, connectorAvailable: true) == .blackoutFallback,
      "开启仅遮黑（兼容模式）时必须走遮黑路径"
    )
    precondition(
      ExternalDisplayConnectionPolicy.preferredAction(softwareOnly: false, connectorAvailable: false) == .blackoutFallback,
      "私有连接器不可用时必须自动回退遮黑路径"
    )
  }

  private static func testPhysicalHardwareDetection() {
    let redmi = makeRedmi()
    let emptyPipe = makeEmptyPipe(id: 3)
    precondition(redmi.isPhysicalHardwarePresent, "带 vendor/model 的外接屏应判定物理存在")
    precondition(!emptyPipe.isPhysicalHardwarePresent, "Apple Silicon 空管线(0/0)不得误判为物理显示器")
  }

  private static func testReconcileKeepsDisconnectedPhysicalMonitor() {
    let redmi = makeRedmi(id: 2)
    let cgs = [
      ExternalDisplayIdentity(
        displayID: 2, vendorNumber: 0x61A9, modelNumber: 0x23C3, serialNumber: 1, unitNumber: 1,
        name: "", pixelWidth: 1, pixelHeight: 1
      ),
      makeEmptyPipe(id: 3),
    ]
    let outcome = ExternalDisplayConnectionPolicy.reconcileDisconnected(
      recorded: [redmi],
      onlineIDs: [1],
      cgsSnapshots: cgs
    )
    precondition(outcome.remainingDisconnected == [redmi], "离线但硬件仍在时必须保留断开记录且保留原名与分辨率")
    precondition(outcome.cameBackOnline.isEmpty)
    precondition(outcome.physicallyUnplugged.isEmpty)
  }

  private static func testReconcileDetectsPhysicalUnplugEvenOnEmptyPipe() {
    let redmi = makeRedmi(id: 2)
    // 物理拔掉 HDMI 后，id=2 要么消失，要么变成 vendor=0/model=0 的空管线
    let cgs = [makeEmptyPipe(id: 2), makeEmptyPipe(id: 3)]
    let outcome = ExternalDisplayConnectionPolicy.reconcileDisconnected(
      recorded: [redmi],
      onlineIDs: [1],
      cgsSnapshots: cgs
    )
    precondition(outcome.remainingDisconnected.isEmpty)
    precondition(outcome.cameBackOnline.isEmpty)
    precondition(outcome.physicallyUnplugged == [redmi], "物理拔线后必须清理断开态，不能卡死在重连按钮")
  }

  private static func testReconcileDetectsExternalReconnect() {
    let redmi = makeRedmi(id: 2)
    let outcome = ExternalDisplayConnectionPolicy.reconcileDisconnected(
      recorded: [redmi],
      onlineIDs: [1, 2],
      cgsSnapshots: [redmi, makeEmptyPipe(id: 3)]
    )
    precondition(outcome.cameBackOnline == [redmi], "系统或手动重新拉起时必须收口断开态")
    precondition(outcome.remainingDisconnected.isEmpty)
  }

  private static func testReconcileTracksShiftedDisplayIDByHardwareFingerprint() {
    let old = makeRedmi(id: 2)
    let shifted = ExternalDisplayIdentity(
      displayID: 5,
      vendorNumber: 0x61A9,
      modelNumber: 0x23C3,
      serialNumber: 1,
      unitNumber: 1,
      name: "",
      pixelWidth: 1,
      pixelHeight: 1
    )
    let outcome = ExternalDisplayConnectionPolicy.reconcileDisconnected(
      recorded: [old],
      onlineIDs: [1],
      cgsSnapshots: [makeEmptyPipe(id: 2), shifted]
    )
    precondition(outcome.remainingDisconnected.count == 1)
    precondition(outcome.remainingDisconnected.first?.displayID == 5, "displayID 漂移时应按硬件指纹跟踪到新 ID")
    precondition(outcome.remainingDisconnected.first?.name == "Redmi Monitor")
  }

  private static func testStartupRecoveryIgnoresEmptyOrAlreadyOnline() {
    let redmi = makeRedmi(id: 2)
    let second = ExternalDisplayIdentity(
      displayID: 4, vendorNumber: 0x1E6D, modelNumber: 0x5B11, serialNumber: 99, unitNumber: 2,
      name: "LG", pixelWidth: 2560, pixelHeight: 1440
    )

    // 情景 1：id=2 仍物理连接且离线，id=4 已拔走
    let targets = ExternalDisplayConnectionPolicy.startupRecoveryIDs(
      persisted: [redmi, second],
      onlineIDs: [1],
      cgsSnapshots: [redmi, makeEmptyPipe(id: 3)]
    )
    precondition(targets == [2], "启动自愈只能重连仍物理连接且离线的显示器")

    // 情景 2：id=2 已经自己恢复 online
    let alreadyOnline = ExternalDisplayConnectionPolicy.startupRecoveryIDs(
      persisted: [redmi],
      onlineIDs: [1, 2],
      cgsSnapshots: [redmi]
    )
    precondition(alreadyOnline.isEmpty, "已经在线的显示器不需重复恢复")
  }

  private static func testIdentityPersistenceRoundTrip() {
    let items = [makeRedmi(id: 2)]
    do {
      let data = try JSONEncoder().encode(items)
      let decoded = try JSONDecoder().decode([ExternalDisplayIdentity].self, from: data)
      precondition(decoded == items, "断开记录序列化往返必须一致")
    } catch {
      preconditionFailure("序列化往返不得失败: \(error)")
    }
  }

  private static func testModeRestoreDetectionAndMatching() {
    let target1710 = ExternalDisplayModeSnapshot(
      ioDisplayModeID: 8, width: 1710, height: 1112, pixelWidth: 3420, pixelHeight: 2224, refreshRate: 60.0
    )
    let fallback1470 = ExternalDisplayModeSnapshot(
      ioDisplayModeID: 6, width: 1470, height: 956, pixelWidth: 2940, pixelHeight: 1912, refreshRate: 60.0
    )
    let loDPI1710 = ExternalDisplayModeSnapshot(
      ioDisplayModeID: 12, width: 1710, height: 1112, pixelWidth: 1710, pixelHeight: 1112, refreshRate: 60.0
    )
    let shiftedID1710 = ExternalDisplayModeSnapshot(
      ioDisplayModeID: 99, width: 1710, height: 1112, pixelWidth: 3420, pixelHeight: 2224, refreshRate: 60.0
    )

    precondition(
      ExternalDisplayConnectionPolicy.needsModeRestore(current: fallback1470, target: target1710),
      "系统跳回 1470×956 时必须判定需要还原到 1710×1112"
    )
    precondition(
      !ExternalDisplayConnectionPolicy.needsModeRestore(current: target1710, target: target1710),
      "分辨率未变化时不得多余重设"
    )
    precondition(
      ExternalDisplayConnectionPolicy.needsModeRestore(current: loDPI1710, target: target1710),
      "像素倍率变化（HiDPI→LoDPI）也必须识别并还原"
    )

    let candidates = [fallback1470, loDPI1710, shiftedID1710, target1710]
    precondition(
      ExternalDisplayConnectionPolicy.bestMatchingModeIndex(for: target1710, in: candidates) == 3,
      "优先精确匹配 ioDisplayModeID + 分辨率"
    )
    precondition(
      ExternalDisplayConnectionPolicy.bestMatchingModeIndex(for: target1710, in: [fallback1470, loDPI1710, shiftedID1710]) == 2,
      "ioID 变化时应回退到同逻辑+物理像素分辨率的 HiDPI 模式，不能误选 LoDPI"
    )
  }

  private static func testSleepRecoveryDispositionKeepsRecordsOnFailureOrPendingOnline() {
    let redmi = makeRedmi(id: 2)

    precondition(
      ExternalDisplayConnectionPolicy.sleepRecoveryDisposition(
        recorded: [redmi],
        reconnectTargetIDs: [2],
        committed: false,
        onlineAfter: [1]
      ) == .keepForWakeRetry,
      "休眠前 CGCompleteDisplayConfiguration 失败（如 err=1014）必须保留台账待唤醒补连"
    )

    precondition(
      ExternalDisplayConnectionPolicy.sleepRecoveryDisposition(
        recorded: [redmi],
        reconnectTargetIDs: [2],
        committed: true,
        onlineAfter: [1]
      ) == .keepForWakeRetry,
      "提交成功但外接屏尚未进 online 列表时，也必须保留台账待唤醒核验"
    )

    precondition(
      ExternalDisplayConnectionPolicy.sleepRecoveryDisposition(
        recorded: [redmi],
        reconnectTargetIDs: [2],
        committed: true,
        onlineAfter: [1, 2]
      ) == .cleared,
      "目标全部已在 online 列表中时允许清空断开台账"
    )

    precondition(
      ExternalDisplayConnectionPolicy.sleepRecoveryDisposition(
        recorded: [redmi],
        reconnectTargetIDs: [],
        committed: true,
        onlineAfter: [1]
      ) == .cleared,
      "无待恢复目标时允许清空台账"
    )
  }

  private static func testTerminationShouldClearPersistedOnlyWhenCommittedOrEmpty() {
    precondition(
      !ExternalDisplayConnectionPolicy.terminationShouldClearPersisted(targetIDs: [2], committed: false),
      "退出前重连失败时不得删除持久化自愈记录"
    )
    precondition(
      ExternalDisplayConnectionPolicy.terminationShouldClearPersisted(targetIDs: [2], committed: true),
      "退出前重连提交成功时应清除持久化自愈记录"
    )
    precondition(
      ExternalDisplayConnectionPolicy.terminationShouldClearPersisted(targetIDs: [], committed: false),
      "无待恢复目标时可清除持久化自愈记录"
    )
  }

  private static func testOrphanedDisabledDisplaysFiltersOnlineAndEmptyPipes() {
    let redmiOffline = makeRedmi(id: 2)
    let onlineExt = makeRedmi(id: 4, serial: 99)
    let emptyPipe = makeEmptyPipe(id: 3)

    let orphans = ExternalDisplayConnectionPolicy.orphanedDisabledDisplays(
      onlineIDs: [1, 4],
      cgsSnapshots: [onlineExt, redmiOffline, emptyPipe]
    )
    precondition(
      orphans == [redmiOffline],
      "兜底识别只能捞出离线且具备物理硬件指纹的外接屏，绝不能误触 online 屏或空管线"
    )
  }
}
