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
}
