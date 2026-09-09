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
