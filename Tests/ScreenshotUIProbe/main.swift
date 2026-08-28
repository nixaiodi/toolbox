// 截图 UI 交互探针（F4-11/F4-12 门禁）：离屏窗口 + 合成事件回归。
// 覆盖：画完即选中+滚轮直调（F4-11 回归）、每工具参数槽位、面板宽度目标与一步撤销、
//       直线/椭圆形态落库、椭圆环命中测试。
// 全部通过退出码 0，任一失败退出码 1。
import AppKit

MainActor.assumeIsolated {
    let w = 800, h = 600
    let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                        bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
    let img = ctx.makeImage()!
    let geo = ScreenGeometry(frame: CGRect(x: 0, y: 0, width: w, height: h), scaleFactor: 1)
    let frame = FrozenFrame(displayID: CGMainDisplayID(), image: img, geometry: geo)

    let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: w, height: h),
                       styleMask: [.borderless], backing: .buffered, defer: false)
    let view = SelectionView(frame: NSRect(x: 0, y: 0, width: w, height: h), frozenFrame: frame)
    win.contentView = view
    win.orderFrontRegardless()

    var failures = 0
    func check(_ cond: Bool, _ name: String) {
        print(cond ? "  ✓ \(name)" : "  ✗ \(name)")
        if !cond { failures += 1 }
    }
    func mouse(_ type: NSEvent.EventType, _ p: NSPoint) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: 0,
                           windowNumber: win.windowNumber, context: nil,
                           eventNumber: 0, clickCount: 1, pressure: 1)!
    }
    func scrollEvent(_ lines: Int32) -> NSEvent {
        let cg = CGEvent(scrollWheelEvent2Source: nil, units: .line,
                         wheelCount: 1, wheel1: lines, wheel2: 0, wheel3: 0)!
        return NSEvent(cgEvent: cg)!
    }
    func clearSelection() {
        view.selectedIndex = nil
        view.selectionAutoSelected = false
    }

    // 进入标注阶段（选区 x:100..600 y:150..500，视图坐标 y 向下）
    view.debugConfirmAndExport(rect: NSRect(x: 100, y: 150, width: 500, height: 350))

    print("== F4-11 回归：画完即选中 + 滚轮直调 ==")
    func drawStroke(_ tool: ToolKind, from: NSPoint, to: NSPoint, tag: String) {
        _ = view.applyToolSelection(tool)
        view.mouseDown(with: mouse(.leftMouseDown, from))
        view.mouseDragged(with: mouse(.leftMouseDragged, to))
        view.mouseUp(with: mouse(.leftMouseUp, to))
        check(view.selectedIndex != nil, "\(tag)：画完自动选中")
        guard let idx = view.selectedIndex, view.engine.items.indices.contains(idx) else { return }
        let before = view.engine.items[idx].width
        view.scrollWheel(with: scrollEvent(-3))
        view.scrollWheel(with: scrollEvent(-3))
        let after = view.engine.items[idx].width
        check(abs(after - before) > 0.01, "\(tag)：滚轮调整 width \(String(format: "%.1f", before)) → \(String(format: "%.1f", after))")
    }
    drawStroke(.arrow,     from: NSPoint(x: 200, y: 250), to: NSPoint(x: 320, y: 310), tag: "箭头")
    drawStroke(.rectangle, from: NSPoint(x: 200, y: 180), to: NSPoint(x: 300, y: 230), tag: "方框")

    _ = view.applyToolSelection(.counter)
    view.mouseDown(with: mouse(.leftMouseDown, NSPoint(x: 380, y: 300)))
    view.mouseUp(with: mouse(.leftMouseUp, NSPoint(x: 380, y: 300)))
    check(view.selectedIndex != nil, "数字：放好自动选中")
    if let idx = view.selectedIndex, view.engine.items.indices.contains(idx) {
        let before = view.engine.items[idx].width
        view.scrollWheel(with: scrollEvent(-3))
        check(abs(view.engine.items[idx].width - before) > 0.01, "数字：滚轮调整生效")
    }

    print("== F4-12：每工具参数槽位（互不串味） ==")
    clearSelection()
    _ = view.applyToolSelection(.arrow)
    view.panelSetWidth(20, live: false)                    // 无选中 → 写入箭头默认
    check(view.toolDefaults[.arrow]?.width == 20, "箭头默认宽度写入槽位(20)")
    _ = view.applyToolSelection(.text)
    check(view.strokeWidth == 8, "切换文字载入自身默认(8)")
    _ = view.applyToolSelection(.arrow)
    check(view.strokeWidth == 20, "切回箭头恢复槽位(20)")
    view.panelSetColor(2)
    check(view.colorIndex == 2 && view.toolDefaults[.arrow]?.colorIndex == 2, "面板颜色写入槽位")

    print("== F4-12：滑条目标=选中标注（一步撤销） ==")
    view.mouseDown(with: mouse(.leftMouseDown, NSPoint(x: 380, y: 380)))
    view.mouseDragged(with: mouse(.leftMouseDragged, NSPoint(x: 500, y: 400)))
    view.mouseUp(with: mouse(.leftMouseUp, NSPoint(x: 500, y: 400)))
    guard let selIdx = view.selectedIndex, view.engine.items.indices.contains(selIdx) else {
        print("  ✗ 新箭头未自动选中（前置失败）"); failures += 1; exit(1)
    }
    let originW = view.engine.items[selIdx].width
    view.panelSetWidth(22, live: true)                     // 拖动中（区间 2–24）
    check(abs(view.engine.items[selIdx].width - 22) < 0.01, "拖动中实时调整选中标注")
    view.panelSetWidth(22, live: false)                    // 松手：落撤销栈
    view.undo()
    let restored = view.engine.items.indices.contains(selIdx)
        && abs(view.engine.items[selIdx].width - originW) < 0.01
    check(restored, "滑条一次拖动 = 一步撤销")

    print("== 优化#3：删除键删除选中标注 ==")
    let countBeforeDelete = view.engine.items.count
    let delKey = NSEvent.keyEvent(with: .keyDown, location: NSPoint(x: 0, y: 0),
                                  modifierFlags: [], timestamp: 0,
                                  windowNumber: win.windowNumber, context: nil,
                                  characters: "", charactersIgnoringModifiers: "",
                                  isARepeat: false, keyCode: 51)!
    view.keyDown(with: delKey)
    check(view.engine.items.count == countBeforeDelete - 1, "⌫ 删除选中标注（items 减一）")

    print("== 优化#2：切工具自动提交未完成的注释编辑器 ==")
    _ = view.applyToolSelection(.callout)
    view.mouseDown(with: mouse(.leftMouseDown, NSPoint(x: 250, y: 300)))
    view.mouseUp(with: mouse(.leftMouseUp, NSPoint(x: 250, y: 300)))
    if let ed = view.subviews.compactMap({ $0 as? NSTextView }).first {
        ed.string = "切换自动提交"                          // 模拟打字（未按 Enter）
    }
    let countBeforeCommit = view.engine.items.count
    _ = view.applyToolSelection(.arrow)                     // 切工具 → 应自动提交注释
    check(view.engine.items.count == countBeforeCommit + 1, "切工具时注释编辑器自动提交落库")
    check(view.engine.items.last?.kind == .callout, "落库元素为注释")

    print("== F4-12：直线/椭圆形态落库与命中 ==")
    view.panelSetArrowLine(true)
    _ = view.applyToolSelection(nil)
    _ = view.applyToolSelection(.arrow)
    view.mouseDown(with: mouse(.leftMouseDown, NSPoint(x: 150, y: 420)))
    view.mouseDragged(with: mouse(.leftMouseDragged, NSPoint(x: 350, y: 440)))
    view.mouseUp(with: mouse(.leftMouseUp, NSPoint(x: 350, y: 440)))
    check(view.engine.items.last?.arrowAsLine == true, "直线形态随收笔落库")
    view.panelSetArrowLine(false)

    view.panelSetRectEllipse(true)
    _ = view.applyToolSelection(nil)
    _ = view.applyToolSelection(.rectangle)
    view.mouseDown(with: mouse(.leftMouseDown, NSPoint(x: 150, y: 460)))
    view.mouseDragged(with: mouse(.leftMouseDragged, NSPoint(x: 300, y: 485)))
    view.mouseUp(with: mouse(.leftMouseUp, NSPoint(x: 300, y: 485)))
    check(view.engine.items.last?.rectAsEllipse == true, "圆形态随收笔落库")

    // 椭圆环命中：从元素自身几何推导检测点（边缘命中 / 中心穿透）
    if let ellItem = view.engine.items.last, ellItem.points.count >= 2 {
        let a = ellItem.points[0], b = ellItem.points[1]
        let cx = (a.x + b.x) / 2, cy = (a.y + b.y) / 2
        let leftVertex = CGPoint(x: min(a.x, b.x), y: cy)
        let rx = 8.0 / 500.0, ry = 8.0 / 350.0
        check(SelectionView.hitTest(item: ellItem, point: leftVertex, rx: rx, ry: ry), "椭圆边缘命中")
        check(!SelectionView.hitTest(item: ellItem, point: CGPoint(x: cx, y: cy), rx: rx, ry: ry),
              "椭圆中心穿透（不拦截落笔）")
    } else {
        check(false, "椭圆元素存在（前置）")
    }

    print(failures == 0 ? "\n✅ UIProbe 全部通过" : "\n❌ UIProbe 失败 \(failures) 项")
    exit(failures == 0 ? 0 : 1)
}
