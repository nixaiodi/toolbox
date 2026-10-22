// Copyright 2026 Toolbox. All rights reserved.
//
// EdgeDockStripGeometryTests.swift
// 保护 EDGE-HIT-1（2026-10-22）的线条命中契约：
// 1. 命中条宽度必须是 1pt（李工要求「必须紧贴屏幕边缘才能操作」）；
// 2. 贴边条内纵向命中必须与视觉排版同源：index 0 = 最上面一条；
// 3. 条间 4pt 间距、条带上下边界之外一律**不命中**（宁可点空，不能取回错窗）。

import CoreGraphics

@main
struct EdgeDockStripGeometryTests {
  static func main() {
    // 命中宽度：1pt 贴边
    precondition(EdgeDockStripGeometry.hitWidth == 1, "命中条宽度必须是 1pt")

    // 总高度
    precondition(EdgeDockStripGeometry.totalHeight(count: 0) == 0, "0 条线条总高度必须为 0")
    precondition(EdgeDockStripGeometry.totalHeight(count: 1) == 58, "1 条 = 58pt")
    precondition(EdgeDockStripGeometry.totalHeight(count: 2) == 120, "2 条 = 58 + 4 + 58")
    precondition(EdgeDockStripGeometry.totalHeight(count: 3) == 182, "3 条 = 58*3 + 4*2")

    // 纵向起点：index 0 在最上面
    precondition(EdgeDockStripGeometry.lineOriginY(index: 0, count: 1) == 0, "单条起点为 0")
    precondition(EdgeDockStripGeometry.lineOriginY(index: 0, count: 2) == 62, "两条时 index 0 在上（62..<120）")
    precondition(EdgeDockStripGeometry.lineOriginY(index: 1, count: 2) == 0, "两条时 index 1 在下（0..<58）")

    // 居中：屏幕内纵向居中
    precondition(
      EdgeDockStripGeometry.stripOriginY(screenHeight: 832, count: 1) == 387,
      "单条在 832pt 屏内居中应为 (832-58)/2 = 387"
    )
    precondition(
      EdgeDockStripGeometry.stripOriginY(screenHeight: 832, count: 2) == 356,
      "两条在 832pt 屏内居中应为 (832-120)/2 = 356"
    )

    // 纵向命中：单条
    precondition(EdgeDockStripGeometry.lineIndex(atLocalY: 0, count: 1) == 0, "单条：底部边界算命中")
    precondition(EdgeDockStripGeometry.lineIndex(atLocalY: 57.9, count: 1) == 0, "单条：接近顶部仍命中")
    precondition(EdgeDockStripGeometry.lineIndex(atLocalY: 58, count: 1) == nil, "单条：顶边界之外不命中")
    precondition(EdgeDockStripGeometry.lineIndex(atLocalY: -0.1, count: 1) == nil, "单条：底边界之外不命中")
    precondition(EdgeDockStripGeometry.lineIndex(atLocalY: 0, count: 0) == nil, "0 条时任何位置都不命中")

    // 纵向命中：两条 + 间距死区
    precondition(EdgeDockStripGeometry.lineIndex(atLocalY: 10, count: 2) == 1, "两条：下方线条（index 1）")
    precondition(EdgeDockStripGeometry.lineIndex(atLocalY: 57.9, count: 2) == 1, "两条：下方线条顶部仍命中 index 1")
    precondition(EdgeDockStripGeometry.lineIndex(atLocalY: 58, count: 2) == nil, "两条：58..<62 是间距死区，必须点空")
    precondition(EdgeDockStripGeometry.lineIndex(atLocalY: 61.9, count: 2) == nil, "两条：间距死区整段不命中")
    precondition(EdgeDockStripGeometry.lineIndex(atLocalY: 62, count: 2) == 0, "两条：上方线条从 62 开始命中 index 0")
    precondition(EdgeDockStripGeometry.lineIndex(atLocalY: 119.9, count: 2) == 0, "两条：顶部边界内命中 index 0")
    precondition(EdgeDockStripGeometry.lineIndex(atLocalY: 120, count: 2) == nil, "两条：条带顶端之外不命中")

    // 三条：中间线条必须能从上下两侧分辨
    precondition(EdgeDockStripGeometry.lineIndex(atLocalY: 10, count: 3) == 2, "三条：最下 index 2（0..<58）")
    precondition(EdgeDockStripGeometry.lineIndex(atLocalY: 58, count: 3) == nil, "三条：58..<62 间距死区")
    precondition(EdgeDockStripGeometry.lineIndex(atLocalY: 62, count: 3) == 1, "三条：中间 index 1（62..<120）")
    precondition(EdgeDockStripGeometry.lineIndex(atLocalY: 122, count: 3) == nil, "三条：120..<124 间距死区")
    precondition(EdgeDockStripGeometry.lineIndex(atLocalY: 124, count: 3) == 0, "三条：最上 index 0（124..<182）")
    precondition(EdgeDockStripGeometry.lineIndex(atLocalY: 181, count: 3) == 0, "三条：最上顶端边界内仍命中")
    precondition(EdgeDockStripGeometry.lineIndex(atLocalY: 182, count: 3) == nil, "三条：顶端之外不命中")

    // 一屏能放下的线条数量：不能因为命中条越界而让顶部线条永远点不到
    let screenH: CGFloat = 832
    var count = 1
    while EdgeDockStripGeometry.totalHeight(count: count) <= screenH { count += 1 }
    for index in 0..<(count - 1) {
      let origin = EdgeDockStripGeometry.lineOriginY(index: index, count: count - 1)
      precondition(
        EdgeDockStripGeometry.lineIndex(atLocalY: origin + 1, count: count - 1) == index,
        "满屏条数下第 \(index) 条必须能命中"
      )
    }

    print("EDGE_DOCK_STRIP_GEOMETRY_OK")
  }
}
