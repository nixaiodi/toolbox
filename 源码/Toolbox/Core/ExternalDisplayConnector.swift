// Copyright 2026 Toolbox. All rights reserved.
//
// ExternalDisplayConnector.swift
// 外接屏软件断开连接通道（私有 SPI 收敛点，macOS 大版本升级需回归）
//
// ⚠ 私有 API 纪律（PROJECT_CONVENTIONS.md R7）：
//   ① 无公开等价物：macOS 没有「只断开或禁用某块外接屏」的公开 API（公开 CGDisplayConfig
//      仅支持坐标/分辨率/镜像；pmset displaysleepnow 会连内建屏一起休眠）。
//   ② 运行时探测三件套：dlopen CoreGraphics/SkyLight → dlsym 查找
//      CGSConfigureDisplayEnabled（或 SLSConfigureDisplayEnabled）与 CGSGetDisplayList
//      （或 SLSGetDisplayList）→ 调一次列表查询验证 ABI 正常，任一失败即禁用。
//   ③ 失败自动回退公开路径：ExternalDisplaySleepController 会自动回退全黑覆盖窗路径。
//   ④ 触碰点收敛在本文件；macOS 大版本升级需回归。

import CoreGraphics
import Foundation

/// 外接屏软件断开通道（通过 WindowServer 事务动态启停指定 CGDirectDisplayID）
final class ExternalDisplayConnector {

  static let shared = ExternalDisplayConnector()

  // MARK: - 私有 SPI 函数签名

  private typealias ConfigureDisplayEnabledFn =
    @convention(c) (CGDisplayConfigRef?, CGDirectDisplayID, Bool) -> CGError

  private typealias GetDisplayListFn =
    @convention(c) (UInt32, UnsafeMutablePointer<CGDirectDisplayID>?, UnsafeMutablePointer<UInt32>?) -> CGError

  private struct Symbols {
    let configureDisplayEnabled: ConfigureDisplayEnabledFn
    let getDisplayList: GetDisplayListFn
  }

  private static let frameworkPaths = [
    "/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics",
    "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight",
  ]

  // MARK: - 状态

  private let lock = NSLock()
  private var didLoad = false
  private var symbols: Symbols?

  private init() {}

  // MARK: - 探测与查询

  /// 是否具备「框架 + 启停函数 + 全量列表函数 + ABI 验证通过」完整链路
  var isAvailable: Bool {
    loadSymbols() != nil
  }

  /// 当前仍处于 Online 状态的显示器 ID（纯公开 API）
  func onlineDisplayIDs() -> Set<CGDirectDisplayID> {
    var count: UInt32 = 0
    guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
    guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return [] }
    return Set(ids.prefix(Int(count)))
  }

  /// 通过 CGSGetDisplayList 读取包括「已被软件断开但物理仍在」的外接显示设备快照
  func externalDisplaySnapshots(knownNames: [CGDirectDisplayID: String] = [:]) -> [ExternalDisplayIdentity] {
    guard let symbols = loadSymbols() else { return [] }
    var count: UInt32 = 0
    guard symbols.getDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
    guard symbols.getDisplayList(count, &ids, &count) == .success else { return [] }

    return ids.prefix(Int(count)).compactMap { id in
      guard CGDisplayIsBuiltin(id) == 0 else { return nil }
      return ExternalDisplayIdentity(
        displayID: id,
        vendorNumber: CGDisplayVendorNumber(id),
        modelNumber: CGDisplayModelNumber(id),
        serialNumber: CGDisplaySerialNumber(id),
        unitNumber: CGDisplayUnitNumber(id),
        name: knownNames[id] ?? "",
        pixelWidth: Int(CGDisplayPixelsWide(id)),
        pixelHeight: Int(CGDisplayPixelsHigh(id))
      )
    }
  }

  // MARK: - 断开 / 重连

  /// 批量软件断开或重连指定外接屏（同步事务，调用方保证在主线程或退出流程安全调用）
  func setDisplays(_ displayIDs: [CGDirectDisplayID], enabled: Bool) -> Bool {
    guard !displayIDs.isEmpty, let symbols = loadSymbols() else { return false }

    var configRef: CGDisplayConfigRef?
    let beginErr = CGBeginDisplayConfiguration(&configRef)
    guard beginErr == .success, let config = configRef else {
      Logger.warning("ExternalDisplayConnector: CGBeginDisplayConfiguration 失败 err=\(beginErr.rawValue)", module: "ExternalDisplay")
      return false
    }

    for id in displayIDs {
      let cfgErr = symbols.configureDisplayEnabled(config, id, enabled)
      if cfgErr != .success {
        Logger.warning("ExternalDisplayConnector: configureDisplayEnabled(\(id), \(enabled)) 失败 err=\(cfgErr.rawValue)", module: "ExternalDisplay")
        CGCancelDisplayConfiguration(config)
        return false
      }
    }

    let completeErr = CGCompleteDisplayConfiguration(config, .forSession)
    if completeErr != .success {
      Logger.warning("ExternalDisplayConnector: CGCompleteDisplayConfiguration(\(enabled)) 失败 err=\(completeErr.rawValue)", module: "ExternalDisplay")
      return false
    }

    Logger.info("ExternalDisplayConnector: \(enabled ? "重连" : "断开")事务提交成功 ids=\(displayIDs)", module: "ExternalDisplay")
    return true
  }

  // MARK: - 符号加载

  private func loadSymbols() -> Symbols? {
    lock.lock()
    defer { lock.unlock() }
    if didLoad { return symbols }
    didLoad = true

    var configureFn: ConfigureDisplayEnabledFn?
    var listFn: GetDisplayListFn?

    for path in Self.frameworkPaths {
      guard let handle = dlopen(path, RTLD_LAZY) else { continue }
      if configureFn == nil {
        let sym = dlsym(handle, "CGSConfigureDisplayEnabled") ?? dlsym(handle, "SLSConfigureDisplayEnabled")
        if let sym {
          configureFn = unsafeBitCast(sym, to: ConfigureDisplayEnabledFn.self)
        }
      }
      if listFn == nil {
        let sym = dlsym(handle, "CGSGetDisplayList") ?? dlsym(handle, "SLSGetDisplayList")
        if let sym {
          listFn = unsafeBitCast(sym, to: GetDisplayListFn.self)
        }
      }
      if configureFn != nil && listFn != nil { break }
    }

    guard let configureFn, let listFn else {
      Logger.warning("ExternalDisplayConnector: 未找到 CGS/SLS 显示启停私有符号，自动回退遮黑路径", module: "ExternalDisplay")
      return nil
    }

    // R7 ABI 探测：实测调用一次 CGSGetDisplayList 确认可用
    var testCount: UInt32 = 0
    let probeErr = listFn(0, nil, &testCount)
    guard probeErr == .success, testCount > 0 else {
      Logger.warning("ExternalDisplayConnector: CGSGetDisplayList ABI 探测失败 err=\(probeErr.rawValue) count=\(testCount)", module: "ExternalDisplay")
      return nil
    }

    let loaded = Symbols(configureDisplayEnabled: configureFn, getDisplayList: listFn)
    symbols = loaded
    Logger.info("ExternalDisplayConnector: 私有软断开通道探测通过（总管线 \(testCount)）", module: "ExternalDisplay")
    return loaded
  }
}
