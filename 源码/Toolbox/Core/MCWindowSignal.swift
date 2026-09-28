// Copyright 2026 Toolbox. All rights reserved.
//
// MCWindowSignal.swift
// MC 覆盖窗单窗口级信号（私有 SkyLight API，R7 四前提收敛单一文件）
//
// 2026-09-22 事件雷达实证（macOS 27.0）：MC 打开时 WM 创建 8 个覆盖窗，
// 811 创建事件连接级到达（data 前 4 字节 = 窗口 ID）；覆盖窗升层在创建之后
// （双屏见 16–19，单屏另见 19/14/2）。单窗口查询（微秒级）替代全量扫描（毫秒级）。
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

  /// v7.1 R4：当前 SLS 活动空间 ID（入口布防的跨会话比对用）。
  /// 2026-09-27 本机 dlopen/dlsym 实证：SLSGetActiveSpace 可解析（与
  /// CGSGetActiveSpace 同址），返回值稳定（当前活动空间 id=1）。
  private typealias SLSGetActiveSpaceFn = @convention(c) (CGSConnectionID) -> UInt64
  private var getActiveSpace: SLSGetActiveSpaceFn?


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
    isAvailable = true
    Logger.info("MCWindowSignal: SLS/CGSGetWindowLevel 可用 → 单窗口级 MC 信号已启用", module: "MCDetect")

    // v7.1 R4：活动空间 ID（可选绑定，失败仅失去入口布防能力，不影响其他功能）
    if getActiveSpace == nil {
      var spaceSym = dlsym(handle, "SLSGetActiveSpace")
      if spaceSym == nil { spaceSym = dlsym(handle, "CGSGetActiveSpace") }
      if let spaceSym {
        getActiveSpace = unsafeBitCast(spaceSym, to: SLSGetActiveSpaceFn.self)
        Logger.info("MCWindowSignal: SLS/CGSGetActiveSpace 可用 → 入口空间比对已启用", module: "MCDetect")
      } else {
        Logger.info("MCWindowSignal: SLS/CGSGetActiveSpace 不可用 → 入口布防降级关闭（不硬扛）", module: "MCDetect")
      }
    }
  }

  /// 当前 SLS 活动空间 ID；nil = 符号不可用/取值为 0（调用方按"无法判定"处理：
  /// 入口不布防，保持 v2.1.2 基线行为，绝不为它崩或零值误判）。
  /// - Note: v7.1 R4。只取低 32 位：SLS 空间 ID 实为 32 位量，低 32 位跨调用
  ///   稳定（2026-09-27 实测 64/32 位读法一致）；截断后相等性判断不受影响，
  ///   最坏情况是误判"相同"→ 不布防 → 基线行为（安全侧失败）。
  func activeSpaceID(cid: CGSConnectionID) -> Int64? {
    guard let fn = getActiveSpace else { return nil }
    let raw = fn(cid)
    guard raw != 0 else { return nil }
    return Int64(bitPattern: UInt64(truncatingIfNeeded: raw & 0xFFFF_FFFF))
  }

  /// 事件窗口是否 MC 覆盖窗。失败返回 nil → 调用方回退。
  /// DOT-2：单屏 MC 覆盖窗实证为 layer 19/14/2（决策记录 2026-09-16），
  /// 只认 16–19 会漏掉单屏信号；Wallpaper 在 Int32.min 附近，不会误入。
  func mcLayerWindowLevel(cid: CGSConnectionID, wid: UInt32) -> Bool? {
    guard isAvailable, let fn = getWindowLevel else { return nil }
    var level: Int32 = 0
    let status = fn(cid, wid, &level)
    guard status == .success else { return nil }
    return (2...19).contains(level)
  }

}
