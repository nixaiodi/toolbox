// Copyright 2026 Toolbox. All rights reserved.
//
// EdgeDockWindowLevelsTests.swift
// 保护 EDGE-MC-1（2026-10-22）的层级契约：
// EdgeDock 的任何覆盖窗都不得落在 Mission Control 的「MC 覆盖窗」判据区间（2...19），
// 否则吸附/呼出/解除吸附产生的窗口事件会被 MC 检测误判成 MC 信号，最坏把
// isMCActive 卡在 true，EdgeDock 对所有拖拽早退（用户体感：再吸附没反应）。

import Foundation

@main
struct EdgeDockWindowLevelsTests {
  static func main() {
    let upper = EdgeDockWindowLevels.mcOverlayLayerUpperBound
    precondition(upper == 19, "MC 覆盖窗判据上限必须与 MCWindowSignal.mcLayerWindowLevel 一致（2...19）")
    precondition(!EdgeDockWindowLevels.all.isEmpty, "层级登记表不能为空")

    for entry in EdgeDockWindowLevels.all {
      precondition(
        entry.level > upper,
        "EdgeDock 窗口 \(entry.name) 层级 \(entry.level) 落在 MC 覆盖窗判据 2...\(upper) 内——"
        + "会产生假 MC 信号并把 EdgeDock 拖拽整体卡死（EDGE-MC-1）"
      )
      // 也不能高过主菜单(24)/状态栏(25)，否则会盖住系统菜单与菜单栏图标
      precondition(entry.level < 24, "EdgeDock 窗口 \(entry.name) 层级 \(entry.level) 不得高过主菜单(24)")
    }

    // 命中条必须高于视觉 overlay，否则 1pt 命中区会被视觉层遮挡
    precondition(
      EdgeDockWindowLevels.hitStrip > EdgeDockWindowLevels.overlay,
      "贴边命中条必须高于视觉 overlay"
    )

    print("EDGE_DOCK_WINDOW_LEVELS_OK")
  }
}
