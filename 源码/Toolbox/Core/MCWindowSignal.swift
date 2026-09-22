// Copyright 2026 Toolbox. All rights reserved.
//
// MCWindowSignal.swift
// MC 覆盖窗单窗口级信号（私有 SkyLight API，R7 四前提收敛单一文件）
//
// 2026-09-22 事件雷达实证（macOS 27.0）：MC 打开时 WM 创建 8 个覆盖窗，
// 811 创建事件连接级到达（data 前 4 字节 = 窗口 ID）；覆盖窗升到 layer 16–19
// 在创建之后。单窗口查询（微秒级）替代全量扫描（毫秒级）。
//
// R7 私有 API 四前提：
// ① 无公开等价物（CGWindowList 全量扫描是唯一公开路径）；
// ② 启动探测（dlopen/dlsym），任一失败不启用；
// ③ 失败回退节流全量扫描；
// ④ 触碰点收敛本文件。

import CoreGraphics
import Foundation

/// MC 覆盖窗信号（进程级单例）
final class MCWindowSignal {

  static let shared = MCWindowSignal()

  private(set) var isAvailable = false

  private typealias SLSGetWindowLevelFn = @convention(c) (
    CGSConnectionID, UInt32, UnsafeMutablePointer<Int32>
  ) -> CGError
  private var getWindowLevel: SLSGetWindowLevelFn?

  private typealias CGSCopyWindowPropertyFn = @convention(c) (
    CGSConnectionID, UInt32, CFString, UnsafeMutablePointer<CFTypeRef?>
  ) -> CGError
  private var copyWindowProperty: CGSCopyWindowPropertyFn?

  private init() {}

  func probe() {
    guard getWindowLevel == nil else { return }
    let handle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
    guard let handle else {
      Logger.info("MCWindowSignal: SkyLight 不可用 → 回退节流全量扫描", module: "MCDetect")
      return
    }
    // 符号名兼容（macOS 14/15 可能只有 CGS 前缀别名，27 实测 SLS 前缀可用；
    // alt-tab 文档：两前缀均为 ≥10.10 存在的别名）——两个名字都试
    var sym = dlsym(handle, "SLSGetWindowLevel")
    if sym == nil { sym = dlsym(handle, "CGSGetWindowLevel") }
    guard let sym else {
      Logger.info("MCWindowSignal: SLS/CGSGetWindowLevel 均不可用 → 回退节流全量扫描", module: "MCDetect")
      return
    }
    getWindowLevel = unsafeBitCast(sym, to: SLSGetWindowLevelFn.self)
    var sym2 = dlsym(handle, "CGSCopyWindowProperty")
    if sym2 == nil { sym2 = dlsym(handle, "SLSCopyWindowProperty") }
    if let sym2 {
      copyWindowProperty = unsafeBitCast(sym2, to: CGSCopyWindowPropertyFn.self)
    }
    isAvailable = true
    Logger.info("MCWindowSignal: SLS/CGSGetWindowLevel 可用 → 单窗口级 MC 信号已启用", module: "MCDetect")
  }

  /// 事件窗口是否 MC 覆盖窗（layer 16–19）。失败返回 nil → 调用方回退。
  func mcLayerWindowLevel(cid: CGSConnectionID, wid: UInt32) -> Bool? {
    guard isAvailable, let fn = getWindowLevel else { return nil }
    var level: Int32 = 0
    let status = fn(cid, wid, &level)
    guard status == .success else { return nil }
    return (16...19).contains(level)
  }

  /// 单窗口 owner pid。失败返回 nil。
  func ownerPID(cid: CGSConnectionID, wid: UInt32) -> pid_t? {
    guard isAvailable, let fn = copyWindowProperty else { return nil }
    var value: CFTypeRef?
    let status = fn(cid, wid, kCGWindowOwnerPID as CFString, &value)
    guard status == .success, let num = value as? NSNumber else { return nil }
    return num.int32Value
  }
}
