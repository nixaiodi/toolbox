// Copyright 2026 Toolbox. All rights reserved.
//
// EdgeDockPersistedSession.swift
// EdgeDock 吸附会话的持久化记录。
//
// 从 EdgeDockCoordinator 拆出并保持 internal 可见性，目的是让
// Tests/EdgeDockPersistedSessionTests.swift 能对「旧记录必须仍可解码」
// 这条契约做回归——它无法在 Coordinator 内部被测试。
//
// ⚠️ 新增字段必须是 Optional（或自定义 init(from:) 用 decodeIfPresent）：
// 合成 Codable 对可选属性使用 decodeIfPresent，旧版本写入的记录（缺少新键）
// 仍能整份解码成功；若声明成非可选，解码会整体抛错 → recoverPersistedSessions
// 里的 `try?` 静默吞掉 → 升级后首次启动一个吸附窗口都不会恢复
// （2026-09-09 P1-5 的踩坑点，已被上面的测试守住）。

import CoreGraphics
import Foundation

struct EdgeDockPersistedSession: Codable {
  let pid: pid_t
  let windowID: CGWindowID
  let bundleID: String
  let appName: String
  let windowTitle: String
  let savedFrameX: CGFloat
  let savedFrameY: CGFloat
  let savedFrameW: CGFloat
  let savedFrameH: CGFloat
  let edge: String
  let screenID: String
  let colorIndex: Int

  /// P1-5（2026-09-09）：吸附前位置，重启恢复时用于把窗口放回原位，
  /// 而不是退化成"屏幕居中"。旧记录没有这四个键 → nil → 保持原居中行为。
  let preDockFrameX: CGFloat?
  let preDockFrameY: CGFloat?
  let preDockFrameW: CGFloat?
  let preDockFrameH: CGFloat?
  /// 显示器数值 ID（Optional 以兼容旧记录；解决同型号多外接屏同名冲突）
  let displayID: UInt32?

  /// 显式成员构造器（替代合成版本）。
  /// 因为下面自定义了 `init(from:)`，合成成员构造器不再生成；而
  /// `Tests/EdgeDockPersistedSessionTests.swift` 与 `recoverPersistedSessions`
  /// 都依赖它，故按原签名补回（尾部可选字段保持默认 nil，
  /// 与合成版本一致：三个参数的调用点无需改动）。
  init(pid: pid_t, windowID: CGWindowID, bundleID: String, appName: String,
       windowTitle: String, savedFrameX: CGFloat, savedFrameY: CGFloat,
       savedFrameW: CGFloat, savedFrameH: CGFloat, edge: String, screenID: String,
       colorIndex: Int,
       preDockFrameX: CGFloat? = nil, preDockFrameY: CGFloat? = nil,
       preDockFrameW: CGFloat? = nil, preDockFrameH: CGFloat? = nil,
       displayID: UInt32? = nil) {
    self.pid = pid
    self.windowID = windowID
    self.bundleID = bundleID
    self.appName = appName
    self.windowTitle = windowTitle
    self.savedFrameX = savedFrameX
    self.savedFrameY = savedFrameY
    self.savedFrameW = savedFrameW
    self.savedFrameH = savedFrameH
    self.edge = edge
    self.screenID = screenID
    self.colorIndex = colorIndex < 0 ? 0 : colorIndex   // 与 decode 同规则
    self.preDockFrameX = preDockFrameX
    self.preDockFrameY = preDockFrameY
    self.preDockFrameW = preDockFrameW
    self.preDockFrameH = preDockFrameH
    self.displayID = displayID
  }

  /// 自定义解码（2026-09-20 BUG-10）：在被污染/损坏的 UserDefaults 数据上做
  /// **值域校验**，把"能解码但会崩"的记录挡在恢复之前。
  ///
  /// 只做钳位、绝不抛错丢弃整条记录——门禁 4 的契约是「旧记录必须仍能整份
  /// 解码」，任何让解码整体失败的改动都会造成升级后一个窗口都不恢复。
  ///
  /// 具体防护：`colorIndex` 为负值时，`EdgeDockColors.nsColor(at:)` 里的
  /// `index % lineColors.count` 在 Swift 中取余结果**跟随被除数符号**
  /// （`-1 % 6 == -1`）→ `lineColors[-1]` 数组越界 → 启动恢复即崩、应用不可用。
  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    pid = try c.decode(pid_t.self, forKey: .pid)
    windowID = try c.decode(CGWindowID.self, forKey: .windowID)
    bundleID = try c.decode(String.self, forKey: .bundleID)
    appName = try c.decode(String.self, forKey: .appName)
    windowTitle = try c.decode(String.self, forKey: .windowTitle)
    savedFrameX = try c.decode(CGFloat.self, forKey: .savedFrameX)
    savedFrameY = try c.decode(CGFloat.self, forKey: .savedFrameY)
    savedFrameW = try c.decode(CGFloat.self, forKey: .savedFrameW)
    savedFrameH = try c.decode(CGFloat.self, forKey: .savedFrameH)
    edge = try c.decode(String.self, forKey: .edge)
    screenID = try c.decode(String.self, forKey: .screenID)
    let rawColorIndex = try c.decode(Int.self, forKey: .colorIndex)
    colorIndex = rawColorIndex < 0 ? 0 : rawColorIndex
    preDockFrameX = try c.decodeIfPresent(CGFloat.self, forKey: .preDockFrameX)
    preDockFrameY = try c.decodeIfPresent(CGFloat.self, forKey: .preDockFrameY)
    preDockFrameW = try c.decodeIfPresent(CGFloat.self, forKey: .preDockFrameW)
    preDockFrameH = try c.decodeIfPresent(CGFloat.self, forKey: .preDockFrameH)
    displayID = try c.decodeIfPresent(UInt32.self, forKey: .displayID)
  }
}

extension EdgeDockPersistedSession {
  /// 四字段齐全且尺寸有效时给出吸附前位置（AppKit 坐标）。
  var preDockFrame: NSRect? {
    guard let x = preDockFrameX, let y = preDockFrameY,
          let w = preDockFrameW, let h = preDockFrameH,
          w > 0, h > 0 else { return nil }
    return NSRect(x: x, y: y, width: w, height: h)
  }
}
