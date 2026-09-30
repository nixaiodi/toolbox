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
//
// MDI-2（2026-09-30）追加两个空间归属 API（触碰点同样收敛本文件）：
// - SLSCopyManagedDisplaySpaces：真实空间清单 + 各屏当前空间（C3）。
//   2026-09-30 真机实证（macOS 27.0.1 build 26A434）：MC 打开期间
//   SLSGetActiveSpace 返回的是**真实桌面 ID**（28/26），不是 Expose 虚拟空间
//   ——MDI-1 时代的「MC 期读数 = Expose 空间」结论在当前 build 不成立，
//   黑名单因此毒化真实桌面 ID（多桌面串扰根因，见决策记录）。
//   有了本清单即可 discriminate：读数 ∈ 清单（type 0/1 用户空间）→ 真实桌面；
//   ∉ 清单 → Expose/系统空间，才可拉黑。
// - SLSCopySpacesForWindows：逐窗空间成员（C2 主判据）。单窗返回扁平 ID 数组
//   （真机实测 ~50µs）；多窗批量调用只返回**并集**、不含逐窗映射，必须逐窗查。
// 失败回退：两 API 任一不可用 → C2/C3 闸整体不启用，行为回到 DOT-3 现状。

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

  /// MDI-2 C3：每屏当前空间 + 真实空间清单（SLSCopyManagedDisplaySpaces）。
  /// 2026-09-30 真机实测 0.14ms/次，事件点调用（无轮询）。
  private typealias SLSManagedDisplaySpacesFn = @convention(c) (CGSConnectionID) -> Unmanaged<CFArray>?
  private var getManagedDisplaySpaces: SLSManagedDisplaySpacesFn?

  /// MDI-2 C2：逐窗空间成员（SLSCopySpacesForWindows, mask=0x7 kCGSAllSpacesMask）。
  /// 单窗调用返回扁平 ID 数组（真机 ~50µs）；多窗批量只返回并集，必须逐窗查。
  private typealias SLSSpacesForWindowsFn = @convention(c) (CGSConnectionID, Int32, CFArray) -> Unmanaged<CFArray>?
  private var getSpacesForWindows: SLSSpacesForWindowsFn?

  /// 空间归属 API 是否可用（两 API 独立绑定；任一缺失调用方按"判不出"降级）。
  private(set) var spaceMembershipAvailable = false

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

    // MDI-2（R7 三件套探测）：空间归属 API（C2/C3）。独立可选绑定——
    // 缺任一即整体不启用，C2 闸降级为"判不出全放行"，行为回到 DOT-3 现状。
    if getManagedDisplaySpaces == nil {
      var s = dlsym(handle, "SLSCopyManagedDisplaySpaces")
      if s == nil { s = dlsym(handle, "CGSCopyManagedDisplaySpaces") }
      if let s { getManagedDisplaySpaces = unsafeBitCast(s, to: SLSManagedDisplaySpacesFn.self) }
    }
    if getSpacesForWindows == nil {
      var s = dlsym(handle, "SLSCopySpacesForWindows")
      if s == nil { s = dlsym(handle, "CGSCopySpacesForWindows") }
      if let s { getSpacesForWindows = unsafeBitCast(s, to: SLSSpacesForWindowsFn.self) }
    }
    spaceMembershipAvailable = (getManagedDisplaySpaces != nil) && (getSpacesForWindows != nil)
    Logger.info("Window-space probe init: api=\(spaceMembershipAvailable ? "available" : "unavailable") "
                + "(managedDisplaySpaces=\(getManagedDisplaySpaces != nil) "
                + "spacesForWindows=\(getSpacesForWindows != nil)) — C2/C3 归属闸\(spaceMembershipAvailable ? "已启用" : "不启用（回退 DOT-3 现状）")", module: "MCDetect")
  }

  /// MDI-2 C3：真实空间清单 + 各屏当前空间。nil = API 不可用/返回不可解析。
  /// - realSpaces：全部显示器上 type 0/1（用户空间/全屏空间）的 ID 集合——
  ///   用作「读数是否真实桌面」的判官（Expose/系统空间 type=2 或清单外 ID 不入集）。
  /// - currentSpaces：各屏 Current Space 的 ID 并集（多屏安全，MDI-2 设计 §四）。
  ///   调用方需再做自校验：current ∉ real 的读数视为污染，弃用该屏读数。
  func managedDisplaySpaces(cid: CGSConnectionID) -> (realSpaces: Set<Int64>, currentSpaces: Set<Int64>)? {
    guard let fn = getManagedDisplaySpaces else { return nil }
    guard let raw = fn(cid)?.takeRetainedValue(),
          let displays = raw as? [[String: Any]] else { return nil }
    var real: Set<Int64> = []
    var current: Set<Int64> = []
    func id64(_ d: [String: Any]) -> Int64? {
      guard let n = d["id64"] as? NSNumber else { return nil }
      let v = n.int64Value
      return v != 0 ? v : nil
    }
    for disp in displays {
      if let spaces = disp["Spaces"] as? [[String: Any]] {
        for s in spaces {
          // type：0=用户桌面 / 1=全屏空间 / 2=系统（Expose 等）——只收 0/1
          let type = (s["type"] as? NSNumber)?.intValue ?? -1
          if type == 0 || type == 1, let id = id64(s) { real.insert(id) }
        }
      }
      // Current Space / Collapsed Space 都可能在；Collapsed = 无当前空间的屏
      if let cs = disp["Current Space"] as? [String: Any], let id = id64(cs) {
        current.insert(id)
      }
    }
    guard !real.isEmpty else { return nil }
    return (real, current)
  }

  /// MDI-2 C2：窗口 wid 的空间成员集合。nil = API 失败；[] = WindowServer 无记录
  ///（调用方两者都按"判不出 → 放行"处理，宁滥勿缺）。
  func spacesForWindow(cid: CGSConnectionID, wid: CGWindowID) -> Set<Int64>? {
    guard wid != 0, let fn = getSpacesForWindows else { return nil }
    let arr = [NSNumber(value: wid)] as CFArray
    guard let raw = fn(cid, 0x7, arr)?.takeRetainedValue() else { return nil }
    guard let ids = raw as? [NSNumber] else { return [] }
    var out: Set<Int64> = []
    for n in ids {
      let v = n.int64Value
      if v != 0 { out.insert(v) }
    }
    return out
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
