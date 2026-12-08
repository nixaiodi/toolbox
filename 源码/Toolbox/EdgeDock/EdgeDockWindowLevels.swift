// Copyright 2026 Toolbox. All rights reserved.
//
// EdgeDockWindowLevels.swift
// EdgeDock 所有覆盖窗的窗口层级（唯一真源）。
//
// EDGE-MC-1（2026-10-22 李工报修「刚刚吸附了一个窗口，再吸附时就不生效了」）：
// MissionControlDetector / MCWindowSignal 把 **CGWindowLevel 2...19** 的窗口一律
// 当作 Mission Control 覆盖窗（单屏 MC 覆盖窗实测为 19/14/2，见 DOT-2 决策记录）。
// EdgeDock 的 overlay / 命中条等覆盖窗原先用 floating 3 + 2~6 = 5~9，正好落进
// 这个区间：每次吸附、呼出、解除吸附产生窗口/层级/隐藏事件时，都会被 MC 检测
// 判成「MC 覆盖窗命中」并进入 watch list；最坏情况下 MC 失活确认被挡死
// （日志：MC absent re-check … overlayGone=false — deactivation cancelled），
// isMCActive 卡 true 数分钟 → EdgeDock 对所有鼠标拖拽早退 → 再吸附完全没反应。
//
// 因此：EdgeDock 自己的窗口层级必须 **> 19**（本文件统一 21/22），
// 永远不进 MC 的 2...19 判据；同时仍低于主菜单（24）/状态栏（25），
// 高于普通窗（0）与 Dock（20）。新增 EdgeDock 窗口时必须从这里取层级，
// 门禁 EdgeDockWindowLevelsTests 会挡住回到 2...19 的改动。

import Foundation

enum EdgeDockWindowLevels {

  /// MC 检测判据的层级上限（含）。MCWindowSignal.mcLayerWindowLevel 认 2...19。
  static let mcOverlayLayerUpperBound = 19

  /// 线条条 / 视觉 overlay（原 floating+5 = 8）。
  static let overlay = 21
  /// 贴边 1pt 命中条（原 floating+6 = 9；必须高于 overlay，命中不被视觉层遮挡）。
  static let hitStrip = 22
  /// 拖拽磁吸指示器（原 floating+2 = 5）。
  static let dragIndicator = 21
  /// 吸附成功涟漪（原 floating+3 = 6）。
  static let ripple = 21
  /// 呼出锁定的胶囊（原 floating = 3）。
  static let peekOverlay = 21
  /// 呼出窗口的彩色边框（原 floating = 3）。
  static let peekBorder = 21
  /// 悬浮球窗口（EDGE-MC-1：必须 > 19）。
  static let floatingOrb = 22
  /// 悬浮球展开的气泡列表弹窗（EDGE-MC-1：必须 > 19）。
  static let orbBubble = 22

  /// 全部层级（门禁用；新增窗口层级必须登记到这里）。
  static let all: [(name: String, level: Int)] = [
    ("overlay", overlay),
    ("hitStrip", hitStrip),
    ("dragIndicator", dragIndicator),
    ("ripple", ripple),
    ("peekOverlay", peekOverlay),
    ("peekBorder", peekBorder),
    ("floatingOrb", floatingOrb),
    ("orbBubble", orbBubble),
  ]
}
