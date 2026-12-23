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

    print("== F4-12 修订：会话级全局粗细 + 颜色槽位（2026-09-07 用户规格） ==")
    clearSelection()
    _ = view.applyToolSelection(.arrow)
    view.panelSetWidth(20, live: false)                    // 无选中 → 写全局粗细
    check(view.strokeWidth == 20, "无选中调整 → 会话全局粗细生效(20)")
    _ = view.applyToolSelection(.text)
    check(view.strokeWidth == 20, "切换文字保持全局粗细(20，不再每工具分槽)")
    _ = view.applyToolSelection(.arrow)
    check(view.strokeWidth == 20, "切回箭头保持全局粗细(20)")
    view.panelSetColor(2)
    check(view.colorIndex == 2 && view.toolDefaults[.arrow]?.colorIndex == 2, "面板颜色仍按工具槽位记忆")
    view.strokeWidth = 4   // 会话级粗细复位（默认值），防几何泄漏影响后续用例测试点

    print("== 2026-09-07：画笔模式接入统一大小控制器 ==")
    // 状态自愈前置：本段结束后把工具/模式/粗细全部还原，防污染后续用例前置
    // （applyToolSelection 是 toggle 语义：同工具再点=取消，跨段复用必须显式归位）
    clearSelection()
    _ = view.applyToolSelection(nil)
    let savedWidth = view.strokeWidth, savedColor = view.colorIndex
    let savedMosaicRect = view.mosaicMode == .rect, savedEraserRect = view.eraserMode == .rect
    _ = view.applyToolSelection(.mosaic)
    view.panelSetWidth(12, live: false)
    check(view.strokeWidth == 12, "马赛克面板滑条 → 会话全局粗细(12)")
    view.panelSetMosaic(rect: false)                       // 切画笔模式
    view.mouseDown(with: mouse(.leftMouseDown, NSPoint(x: 250, y: 430)))
    view.mouseDragged(with: mouse(.leftMouseDragged, NSPoint(x: 300, y: 445)))
    view.mouseUp(with: mouse(.leftMouseUp, NSPoint(x: 350, y: 460)))
    let mosaicBrush = view.engine.items.last
    check(mosaicBrush?.kind == .mosaic && mosaicBrush?.mosaicRect == false
          && abs((mosaicBrush?.width ?? 0) - 12) < 0.01, "画笔马赛克按全局粗细落库(12)")
    _ = view.applyToolSelection(.eraser)
    view.panelSetWidth(6, live: false)
    check(view.strokeWidth == 6, "橡皮擦面板滑条 → 会话全局粗细(6)")
    view.panelSetEraser(rect: false)
    let eraserCountBefore = view.engine.items.count
    view.mouseDown(with: mouse(.leftMouseDown, NSPoint(x: 250, y: 430)))
    view.mouseDragged(with: mouse(.leftMouseDragged, NSPoint(x: 290, y: 440)))
    view.mouseUp(with: mouse(.leftMouseUp, NSPoint(x: 330, y: 450)))
    check(view.engine.items.count > eraserCountBefore, "画笔橡皮擦笔画落库")
    if view.engine.items.count > eraserCountBefore {
        let er = view.engine.items[eraserCountBefore]
        check(er.kind == .eraser && er.eraserRect == false
              && abs(er.width - 6) < 0.01, "画笔橡皮擦按全局粗细落库(6)")
    }
    view.undo(); view.undo()   // 清理本段两条笔画，防影响后续用例计数
    view.panelSetMosaic(rect: savedMosaicRect)   // 形态模式还原（本段切过画笔）
    view.panelSetEraser(rect: savedEraserRect)
    view.strokeWidth = savedWidth                // 粗细还原（会话级全局，后续用例基准）
    view.panelSetColor(savedColor)               // 颜色还原
    _ = view.applyToolSelection(.arrow)   // 滑条用例假设 tool=.arrow（保持原用例前置）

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

    print("== 方案A：引用标注智能选边与输入锁位 ==")
    view.strokeWidth = 4   // 段边界复位全局粗细：气泡尺寸回到默认几何，测试点不碰撞
    // ① 右侧方位（(150,400)：右侧空间充足）→ 左边缘(local origin.x)应锁定，输入增长左右不跑
    clearSelection()
    _ = view.applyToolSelection(.callout)
    view.mouseDown(with: mouse(.leftMouseDown, NSPoint(x: 150, y: 400)))
    view.mouseUp(with: mouse(.leftMouseUp, NSPoint(x: 150, y: 400)))
    guard let ed1 = view.subviews.compactMap({ $0 as? CalloutEditorView }).first else {
        check(false, "右侧方位编辑器出现（前置）"); exit(1)
    }
    let initialX1 = ed1.frame.origin.x
    ed1.string = "这是一段比较长的注释文字用于验证输入时气泡是否还会横向跑位"
    ed1.onTextChange?()
    check(abs(ed1.frame.origin.x - initialX1) < 0.01, "右侧方位：输入增长后 origin.x 不变（贴锚边锁定）")
    ed1.string = "右侧提交的最终文案"
    ed1.onTextChange?()                                     // 提交前 relayout 到最终文案
    let committedFrameSize1 = ed1.frame.size
    _ = view.applyToolSelection(.arrow)                     // 自动提交（新增）
    check(view.engine.items.last?.kind == .callout, "右侧方位提交为注释")
    let committedBox1 = view.calloutBoxViewRect(view.engine.items.last!)
    check(abs(committedBox1.size.width - committedFrameSize1.width) < 0.01 &&
          abs(committedBox1.size.height - committedFrameSize1.height) < 0.01,
          "右侧方位：提交后选中框尺寸与编辑期一致（不二次偏移）")

    // ② 左侧方位（(500,200)：右侧空间不足→智能选左）→ 右边缘应锁定，origin.x 左移但 box 仍在锚点左侧
    clearSelection()
    _ = view.applyToolSelection(.callout)
    view.mouseDown(with: mouse(.leftMouseDown, NSPoint(x: 500, y: 200)))
    view.mouseUp(with: mouse(.leftMouseUp, NSPoint(x: 500, y: 200)))
    guard let ed2 = view.subviews.compactMap({ $0 as? CalloutEditorView }).first else {
        check(false, "左侧方位编辑器出现（前置）"); exit(1)
    }
    let initialMaxX2 = ed2.frame.maxX
    ed2.string = "这是一段比较长的注释文字，验证左侧方位输入时框是否会越过锚点或反向跑动"
    ed2.onTextChange?()
    check(ed2.frame.maxX <= (500 - CalloutLayout.anchorGap + 0.5), "左侧方位：右边缘仍贴锚点间隙（不越过锚点）")
    check(ed2.frame.maxX < 500, "左侧方位：气泡整体仍在锚点左侧")
    check(!(abs(ed2.frame.maxX - initialMaxX2) > CalloutLayout.anchorGap), "左侧方位：右边缘基本锁定（无大距离横跳）")
    ed2.string = "左侧提交"
    _ = view.applyToolSelection(.arrow)                     // 自动提交
    check(view.engine.items.last?.kind == .callout, "左侧方位提交为注释")

    // ③ 右边缘锚点 → 智能选边应为左侧
    clearSelection()
    _ = view.applyToolSelection(.callout)
    view.mouseDown(with: mouse(.leftMouseDown, NSPoint(x: 570, y: 250)))
    view.mouseUp(with: mouse(.leftMouseUp, NSPoint(x: 570, y: 250)))
    guard let ed3 = view.subviews.compactMap({ $0 as? CalloutEditorView }).first else {
        check(false, "右边缘编辑器出现（前置）"); exit(1)
    }
    check(ed3.frame.origin.x < 570, "右边缘：气泡选在锚点左侧（origin.x=\(Int(ed3.frame.origin.x)) < 570）")
    ed3.string = "边缘提交"
    _ = view.applyToolSelection(.arrow)                     // 自动提交
    check(view.engine.items.last?.kind == .callout, "右边缘提交为注释")

    print("== 方案④：⇧回车换行 · 回车提交 · 内容自适应 ==")
    view.strokeWidth = 4   // 段边界复位（同上）
    check(CalloutLayout.cornerRadius(fontSize: 40) == 10, "圆角固定 10（不随字号跳动）")
    check(CalloutLayout.dotRadius(fontSize: 200) == 3.5 && CalloutLayout.dotRadius(fontSize: 9) >= 2.2,
          "红点半径 [2.2, 3.5] 封顶（约句号大小，不随字号狂涨）")
    // 缩小字号避免拥挤选区内与其他标注重叠，选无遮挡测试点 (150,470)
    clearSelection()
    _ = view.applyToolSelection(.callout)
    view.panelSetWidth(4, live: false)
    view.mouseDown(with: mouse(.leftMouseDown, NSPoint(x: 150, y: 470)))
    view.mouseUp(with: mouse(.leftMouseUp, NSPoint(x: 150, y: 470)))
    guard let edA = view.subviews.compactMap({ $0 as? CalloutEditorView }).first else {
        check(false, "内容自适应编辑器出现（前置）"); exit(1)
    }
    // 宽度随内容横向生长
    edA.string = "短"; edA.onTextChange?()
    let w1 = edA.frame.width
    edA.string = "短文字变长了一些"; edA.onTextChange?()
    let hSingle = edA.frame.height
    check(edA.frame.width > w1, "宽度随内容横向生长（\(Int(w1))→\(Int(edA.frame.width))）")
    // ⇧回车 = 换行（编辑器保持打开），续写第二行 → 高度生长
    let shiftEnter = NSEvent.keyEvent(with: .keyDown, location: NSPoint(x: 0, y: 0),
                                      modifierFlags: [.shift], timestamp: 0,
                                      windowNumber: win.windowNumber, context: nil,
                                      characters: "\r", charactersIgnoringModifiers: "\r",
                                      isARepeat: false, keyCode: 36)!
    edA.keyDown(with: shiftEnter)
    check(edA.string.contains("\n"), "⇧回车=换行（插入换行符，编辑器保持打开）")
    edA.string = "第一行\n第二行内容继续加长一些文字"; edA.onTextChange?()
    check(edA.frame.height > hSingle + 8, "换行后高度生长（\(Int(hSingle))→\(Int(edA.frame.height))）")
    // 回车 = 输入完成（提交落库，编辑器关闭）
    edA.string = "第一行\n方案④提交"; edA.onTextChange?()
    let hBeforeCommit = edA.frame.height
    let commitEnter = NSEvent.keyEvent(with: .keyDown, location: NSPoint(x: 0, y: 0),
                                       modifierFlags: [], timestamp: 0,
                                       windowNumber: win.windowNumber, context: nil,
                                       characters: "\r", charactersIgnoringModifiers: "\r",
                                       isARepeat: false, keyCode: 36)!
    edA.keyDown(with: commitEnter)
    check(view.subviews.compactMap({ $0 as? CalloutEditorView }).isEmpty, "回车=输入完成（编辑器关闭）")
    check(view.engine.items.last?.kind == .callout && view.engine.items.last?.calloutBoxSize != nil,
          "提交落库并冻结实际框尺寸")
    check(abs(view.calloutBoxViewRect(view.engine.items.last!).size.height - hBeforeCommit) < 0.01,
          "提交框高=编辑期框高（所见即所得）")
    check(abs(view.calloutBoxViewRect(view.engine.items.last!).origin.x - edA.frame.origin.x) < 0.01 &&
          abs(view.calloutBoxViewRect(view.engine.items.last!).origin.y - edA.frame.origin.y) < 0.01,
          "提交框位=编辑期框位（points[1]=左上角语义，渲染不偏移）")

    print("== 气泡+红点=整体：单击原位回填 · 拖动整体移动 ==")
    let idxC = view.engine.items.count - 1
    let committedRect0 = view.calloutBoxViewRect(view.engine.items[idxC])
    let center0 = NSPoint(x: committedRect0.midX, y: committedRect0.midY)
    view.mouseDown(with: mouse(.leftMouseDown, center0))
    view.mouseUp(with: mouse(.leftMouseUp, center0))
    if let edB = view.subviews.compactMap({ $0 as? CalloutEditorView }).first {
        check(abs(edB.frame.origin.x - committedRect0.origin.x) < 0.5 &&
              abs(edB.frame.width - committedRect0.width) < 0.5,
              "单击气泡=原位回填编辑（框位零跳位）")
        _ = view.applyToolSelection(.arrow)     // 提交退出编辑
    } else {
        check(false, "单击气泡应进入原位编辑")
    }
    let idxM = view.engine.items.count - 1
    let beforeMove = view.engine.items[idxM]
    let rectM = view.calloutBoxViewRect(beforeMove)
    let startP = NSPoint(x: rectM.midX, y: rectM.midY)
    view.mouseDown(with: mouse(.leftMouseDown, startP))
    view.mouseDragged(with: mouse(.leftMouseDragged, NSPoint(x: startP.x + 40, y: startP.y + 25)))
    view.mouseUp(with: mouse(.leftMouseUp, NSPoint(x: startP.x + 40, y: startP.y + 25)))
    let afterMove = view.engine.items[idxM]
    let ddx = afterMove.points[0].x - beforeMove.points[0].x
    let ddy = afterMove.points[0].y - beforeMove.points[0].y
    check(abs((afterMove.points[1].x - beforeMove.points[1].x) - ddx) < 0.001 &&
          abs((afterMove.points[1].y - beforeMove.points[1].y) - ddy) < 0.001,
          "拖动=气泡+红点整体平移（两点位移一致）")

    print("== 滚轮调字号 → 气泡自动重排 + 一步撤销 ==")
    clearSelection()
    view.selectedIndex = idxM
    let w0 = view.engine.items[idxM].width
    let box0 = view.calloutBoxViewRect(view.engine.items[idxM]).size
    view.scrollWheel(with: scrollEvent(-3))
    let itemR = view.engine.items[idxM]
    check(itemR.width > w0 + 0.01, "滚轮调大字号（\(String(format: "%.1f", w0))→\(String(format: "%.1f", itemR.width))）")
    let box1 = view.calloutBoxViewRect(itemR).size
    check(box1.width > box0.width && box1.height >= box0.height,
          "气泡随字号自动重排（\(Int(box0.width))x\(Int(box0.height))→\(Int(box1.width))x\(Int(box1.height))）")
    view.commitWidthEdit()
    view.undo()
    check(abs(view.engine.items[idxM].width - w0) < 0.01, "一次滚动=一步撤销（宽度还原）")

    print("== 编辑态清空文字提交 = 删除注释 ==")
    let countBeforeClear = view.engine.items.count
    let rectC = view.calloutBoxViewRect(view.engine.items[idxM])
    // 红点中心化后贴边气泡可能贴近选区边界：点击点钳进选区内缩 12px，
    // 避开「选区调整」8px 热区（热区优先级高于元素点击，见 SelectionView.mouseDown ①）
    let safeC = view.confirmedRect!.insetBy(dx: 0, dy: 12)
    let centerC = NSPoint(x: rectC.midX, y: min(max(rectC.midY, safeC.minY), safeC.maxY))
    view.mouseDown(with: mouse(.leftMouseDown, centerC))
    view.mouseUp(with: mouse(.leftMouseUp, centerC))
    if let edC = view.subviews.compactMap({ $0 as? CalloutEditorView }).first {
        edC.string = ""
        edC.onTextChange?()
        _ = view.applyToolSelection(.arrow)
        check(view.engine.items.count == countBeforeClear - 1, "清空文字提交=删除该注释")
        view.undo()
        check(view.engine.items.count == countBeforeClear, "⌘Z 恢复被删注释")
    } else {
        check(false, "清空删除测试前置：单击进入编辑失败")
    }

    print("== 选区调整时标注钉在屏幕像素（2026-09-08 反向移动修复）==")
    view.strokeWidth = 4   // 段边界复位
    clearSelection()
    view.panelSetRectEllipse(true)
    _ = view.applyToolSelection(nil)
    _ = view.applyToolSelection(.rectangle)
    view.mouseDown(with: mouse(.leftMouseDown, NSPoint(x: 200, y: 300)))
    view.mouseDragged(with: mouse(.leftMouseDragged, NSPoint(x: 260, y: 340)))
    view.mouseUp(with: mouse(.leftMouseUp, NSPoint(x: 260, y: 340)))
    guard let rectAnn = view.engine.items.last, view.engine.items.last?.kind == .rectangle else {
        check(false, "选区钉位测试前置：矩形落库")
        return
    }
    // 故意拖北边框（垂直中心位移 d/2）：镜像式 y 重映射会让标注产生 2×(d/2)=d 的虚假位移
    let absBefore = view.viewPoint(fromNormalized: rectAnn.points[0])
    let selRect = view.confirmedRect!
    let northY = selRect.minY + 2, midX = selRect.midX
    view.mouseDown(with: mouse(.leftMouseDown, NSPoint(x: midX, y: northY)))
    view.mouseDragged(with: mouse(.leftMouseDragged, NSPoint(x: midX, y: northY + 40)))
    view.mouseUp(with: mouse(.leftMouseUp, NSPoint(x: midX, y: northY + 40)))
    let absAfter = view.viewPoint(fromNormalized: (view.engine.items.last?.points[0])!)
    check(abs(absAfter.x - absBefore.x) < 0.5 && abs(absAfter.y - absBefore.y) < 0.5,
          "拖北边框缩选区：标注绝对位置钉死不动（\(absBefore) → \(absAfter)）")
    view.panelSetRectEllipse(false)

    print("== F4-12：直线/椭圆形态落库与命中 ==")
    view.strokeWidth = 4   // 段边界复位（同上）
    clearSelection()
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

    print("== 擦除即失效：被橡皮擦擦到的元素不可再选中 ==")
    clearSelection()
    _ = view.applyToolSelection(.arrow)
    view.mouseDown(with: mouse(.leftMouseDown, NSPoint(x: 430, y: 455)))
    view.mouseDragged(with: mouse(.leftMouseDragged, NSPoint(x: 560, y: 455)))
    view.mouseUp(with: mouse(.leftMouseUp, NSPoint(x: 560, y: 455)))
    guard let arrowIdx = view.selectedIndex, view.engine.items.indices.contains(arrowIdx) else {
        check(false, "擦除失效前置：测试箭头画好并自动选中")
        print(failures == 0 ? "\n✅ UIProbe 全部通过" : "\n❌ UIProbe 失败 \(failures) 项")
        exit(1)
    }
    clearSelection()
    _ = view.applyToolSelection(.eraser)                 // 默认框选模式
    view.mouseDown(with: mouse(.leftMouseDown, NSPoint(x: 470, y: 440)))
    view.mouseDragged(with: mouse(.leftMouseDragged, NSPoint(x: 510, y: 470)))
    view.mouseUp(with: mouse(.leftMouseUp, NSPoint(x: 510, y: 470)))
    check(view.selectedIndex == nil, "擦到已选中元素 → 选中立即取消")
    check(view.isErasedByLaterStroke(arrowIdx), "擦除判定：箭头被后续橡皮擦擦到")

    clearSelection()
    _ = view.applyToolSelection(.arrow)
    view.mouseDown(with: mouse(.leftMouseDown, NSPoint(x: 490, y: 455)))
    view.mouseUp(with: mouse(.leftMouseUp, NSPoint(x: 490, y: 455)))
    check(view.selectedIndex == nil, "点击被擦元素不再选中（修复前此处会命中）")

    view.undo()
    check(!view.isErasedByLaterStroke(arrowIdx), "⌘Z 撤销擦除 → 失效判定解除")
    clearSelection()
    view.mouseDown(with: mouse(.leftMouseDown, NSPoint(x: 490, y: 455)))
    view.mouseUp(with: mouse(.leftMouseUp, NSPoint(x: 490, y: 455)))
    check(view.selectedIndex == arrowIdx, "撤销擦除后同一点击重新选中")

    print("== F4-14：跨屏导出目标解析（禁止盲信会话起始视图） ==")
    func cand(_ sel: Bool, _ key: Bool, _ last: Bool) -> ExportTargetPolicy.Candidate {
        ExportTargetPolicy.Candidate(hasSelection: sel, isKeyWindow: key, isLastConfirmed: last)
    }
    check(ExportTargetPolicy.pick(preferred: 0, candidates: [cand(true, false, false), cand(true, false, false)]) == 0,
          "显式来源有选区 → 用显式来源")
    check(ExportTargetPolicy.pick(preferred: 0, candidates: [cand(false, true, false), cand(true, false, true)]) == 1,
          "显式来源无选区 → 退到真正有选区的屏（修复前=静默不写剪贴板）")
    check(ExportTargetPolicy.pick(preferred: nil, candidates: [cand(true, true, false), cand(true, false, true)]) == 1,
          "最近确认选区的视图优先于 key 窗口")
    check(ExportTargetPolicy.pick(preferred: 1, candidates: [cand(true, false, true), cand(false, false, false)]) == 0,
          "工具栏所在屏无选区 → 仍导出确认过选区的那块屏")
    check(ExportTargetPolicy.pick(preferred: 0, candidates: [cand(false, false, false), cand(false, true, false)]) == nil,
          "全都没有选区 → 无导出目标（保留失败日志，不乱写剪贴板）")

    print("== F4-14：选区整块越界时导出不再返回 nil ==")
    let viewOff = SelectionView(frame: NSRect(x: 0, y: 0, width: w, height: h), frozenFrame: frame)
    viewOff.confirmedRect = NSRect(x: 5000, y: 5000, width: 300, height: 200)
    let snapOff = viewOff.exportSnapshot()
    check(snapOff != nil, "越界选区仍产出快照（修复前 return nil → 粘贴上一张）")
    check(snapOff?.base.width == w && snapOff?.base.height == h, "越界兜底=本屏整帧 \(w)x\(h)")
    check(snapOff?.annotations.isEmpty == true, "越界兜底不强行合成相对选区的标注")

    print("== F4-14：正常选区仍按选区裁剪（兜底不越权） ==")
    let viewCrop = SelectionView(frame: NSRect(x: 0, y: 0, width: w, height: h), frozenFrame: frame)
    viewCrop.confirmedRect = NSRect(x: 100, y: 150, width: 500, height: 350)
    let snapCrop = viewCrop.exportSnapshot()
    check(snapCrop?.base.width == 500 && snapCrop?.base.height == 350,
          "正常选区裁剪尺寸 500x350（未被整帧兜底吞掉）")

    print("== 2026-12-07 截图优化回归（气泡不反转/保色 · 文字再编辑 · 微调 · 出屏整窗钳制） ==")
    // 1) 上/下气泡再编辑或滚轮调字号不反转，且不丢失原颜色
    clearSelection()
    view.strokeWidth = 4
    view.panelSetColor(2)   // 绿色（colorIndex=2）
    let topCallout = Annotation(
        kind: .callout,
        points: [CGPoint(x: 0.5, y: 0.6), CGPoint(x: 0.4, y: 0.45)],   // 视图中框中心在锚点上方
        colorIndex: 2, width: 4,
        calloutBoxSize: CGSize(width: 80, height: 32), text: "上方气泡"
    )
    view.engine.perform(AddAnnotationCommand(topCallout))
    let topIdx = view.engine.items.count - 1
    check(view.derivedCalloutSide(of: view.engine.items[topIdx]) == .top,
          "上方气泡 derivedCalloutSide 判定为 .top")
    view.colorIndex = 0   // 切回全局红色，模拟之后再编辑绿色气泡
    let topRect = view.calloutBoxViewRect(view.engine.items[topIdx])
    view.mouseDown(with: mouse(.leftMouseDown, NSPoint(x: topRect.midX, y: topRect.midY)))
    view.mouseUp(with: mouse(.leftMouseUp, NSPoint(x: topRect.midX, y: topRect.midY)))
    _ = view.applyToolSelection(.arrow)   // 自动提交
    if let updatedTop = view.engine.items.first(where: { $0.id == topCallout.id }) {
        check(updatedTop.colorIndex == 2, "再编辑注释气泡不改色时保留原色（colorIndex=2）")
        check(view.derivedCalloutSide(of: updatedTop) == .top, "再编辑后上方气泡仍维持 .top 不下跳")
    } else {
        check(false, "再编辑上方气泡保留在标注栈")
    }

    // 2) 文字标注：提交 → 原位单击再编辑 → 修改文本保持原色与ID（独立干净画布，避免历史标注碰撞）
    let winText = NSWindow(contentRect: NSRect(x: 0, y: 0, width: w, height: h),
                           styleMask: [.borderless], backing: .buffered, defer: false)
    let viewText = SelectionView(frame: NSRect(x: 0, y: 0, width: w, height: h), frozenFrame: frame)
    winText.contentView = viewText
    viewText.debugConfirmAndExport(rect: NSRect(x: 100, y: 150, width: 500, height: 350))
    _ = viewText.applyToolSelection(.text)
    viewText.panelSetColor(1)   // 蓝色
    viewText.mouseDown(with: NSEvent.mouseEvent(with: .leftMouseDown, location: NSPoint(x: 220, y: 260), modifierFlags: [],
                                                timestamp: 0, windowNumber: winText.windowNumber, context: nil,
                                                eventNumber: 0, clickCount: 1, pressure: 1)!)
    viewText.mouseUp(with: NSEvent.mouseEvent(with: .leftMouseUp, location: NSPoint(x: 220, y: 260), modifierFlags: [],
                                              timestamp: 0, windowNumber: winText.windowNumber, context: nil,
                                              eventNumber: 0, clickCount: 1, pressure: 1)!)
    if let ted = viewText.subviews.compactMap({ $0 as? CalloutEditorView }).first {
        ted.string = "初始文本"
        ted.onTextChange?()
        ted.onCommit?()
    }
    if let textItem = viewText.engine.items.last, textItem.kind == .text {
        let countBeforeReedit = viewText.engine.items.count
        viewText.colorIndex = 0   // 全局改红色，测再编辑是否保留蓝色
        let hitPt = viewText.viewPoint(fromNormalized: textItem.points[0])
        let clickPt = NSPoint(x: hitPt.x + 8, y: hitPt.y - 6)
        viewText.mouseDown(with: NSEvent.mouseEvent(with: .leftMouseDown, location: clickPt, modifierFlags: [],
                                                    timestamp: 0, windowNumber: winText.windowNumber, context: nil,
                                                    eventNumber: 0, clickCount: 1, pressure: 1)!)
        viewText.mouseUp(with: NSEvent.mouseEvent(with: .leftMouseUp, location: clickPt, modifierFlags: [],
                                                  timestamp: 0, windowNumber: winText.windowNumber, context: nil,
                                                  eventNumber: 0, clickCount: 1, pressure: 1)!)
        if let ted2 = viewText.subviews.compactMap({ $0 as? CalloutEditorView }).first {
            ted2.string = "已修改文本"
            ted2.onTextChange?()
            ted2.onCommit?()
            check(viewText.engine.items.count == countBeforeReedit, "文字原位再编辑不新增冗余条目")
            if let afterEdit = viewText.engine.items.first(where: { $0.id == textItem.id }) {
                check(afterEdit.text == "已修改文本" && afterEdit.colorIndex == 1,
                      "文字再编辑更新文本且保留原色(colorIndex=1)")
            } else {
                check(false, "文字再编辑保持原条目 ID")
            }
        } else {
            check(false, "单击文字标注应弹出原位再编辑器")
        }
    } else {
        check(false, "文字标注提交落库前置")
    }

    // 3) 方向键 1pt 微调选中标注（可撤销）
    if let arrowIdx2 = view.engine.items.firstIndex(where: { $0.kind == .arrow }) {
        view.selectedIndex = arrowIdx2
        view.selectedID = view.engine.items[arrowIdx2].id
        let xBefore = view.engine.items[arrowIdx2].points[0].x
        let rightArrow = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                          timestamp: 0, windowNumber: win.windowNumber, context: nil,
                                          characters: "", charactersIgnoringModifiers: "",
                                          isARepeat: false, keyCode: 124)!
        view.keyDown(with: rightArrow)
        check(view.engine.items[arrowIdx2].points[0].x > xBefore, "方向键 → 微调选中标注右移")
        view.undo()
        check(abs(view.engine.items[arrowIdx2].points[0].x - xBefore) < 1e-6, "方向键微调可一步撤销")
    }

    // 4) 单击部分出屏窗口时 confirmedRect 自动钳制到 bounds 内（防止标注错位）
    let win2 = NSWindow(contentRect: NSRect(x: 0, y: 0, width: w, height: h),
                        styleMask: [.borderless], backing: .buffered, defer: false)
    let viewClip = SelectionView(frame: NSRect(x: 0, y: 0, width: w, height: h), frozenFrame: frame)
    win2.contentView = viewClip
    viewClip.windows = [WindowInfo(rect: CGRect(x: -100, y: 100, width: 400, height: 300),
                                   title: "出屏窗", ownerName: "Test", ownerPID: 9999, windowID: 1)]
    let hoverPt = NSPoint(x: 50, y: 200)
    viewClip.externalHoverUpdate(globalPoint: hoverPt)
    viewClip.mouseDown(with: NSEvent.mouseEvent(with: .leftMouseDown, location: hoverPt, modifierFlags: [],
                                                timestamp: 0, windowNumber: win2.windowNumber, context: nil,
                                                eventNumber: 0, clickCount: 1, pressure: 1)!)
    viewClip.mouseUp(with: NSEvent.mouseEvent(with: .leftMouseUp, location: hoverPt, modifierFlags: [],
                                              timestamp: 0, windowNumber: win2.windowNumber, context: nil,
                                              eventNumber: 0, clickCount: 1, pressure: 1)!)
    if let cr = viewClip.confirmedRect {
        check(cr.minX >= 0 && cr.maxX <= CGFloat(w) && cr.width == 300,
              "单击部分出屏窗口：confirmedRect 钳制在屏幕 bounds 内（宽=\(Int(cr.width))）")
    } else {
        check(false, "单击部分出屏窗口应确认钳制后选区")
    }

    // 5) 空白引用气泡未输入时，切换工具或 Esc 必须立即清除并触发父视图重绘（杜绝只剩尾巴箭头残影）
    clearSelection()
    _ = view.applyToolSelection(.callout)
    let calloutPt = NSPoint(x: 240, y: 240)
    view.mouseDown(with: mouse(.leftMouseDown, calloutPt))
    check(view.activeCalloutEditor != nil, "引用标注点击后进入编辑态")
    view.needsDisplay = false
    let itemsCountBeforeSwitch = view.engine.items.count
    _ = view.applyToolSelection(.arrow)
    check(view.activeCalloutEditor == nil && view.pendingCalloutAnchor == nil,
          "未输入切换工具时空白气泡编辑器完整退出")
    check(view.engine.items.count == itemsCountBeforeSwitch, "未输入切换工具时不落库空气泡")
    check(view.needsDisplay, "空白气泡切换工具退场必须触发父视图全量重绘（清除尾巴箭头）")

    _ = view.applyToolSelection(.callout)
    view.mouseDown(with: mouse(.leftMouseDown, calloutPt))
    check(view.activeCalloutEditor != nil, "再次点击放置空白引用气泡")
    view.needsDisplay = false
    view.escRequest()
    check(view.activeCalloutEditor == nil && view.pendingCalloutAnchor == nil && view.needsDisplay,
          "未输入 Esc 退出时清除编辑器并触发重绘")

    print("== 截图原位翻译（方案 A）交互探针 ==")
    _ = view.applyToolSelection(.arrow)
    _ = view.enterTranslateLoading()
    check(view.translate.mode == .loading && view.tool == nil, "进入翻译加载态时自动释放当前标注工具")
    view.applyTranslatedBlocks([
        ScreenshotTranslatedBlock(
            id: "tr-0",
            sourceText: "Click translate to show Chinese overlay.",
            translatedText: "点击翻译以显示原位中文覆盖。",
            boundingBox: CGRect(x: 0.12, y: 0.55, width: 0.65, height: 0.14),
            lineCount: 2,
            lineHeight: 0.06,
            lineAnchors: [
                ScreenshotTranslateLineAnchor(text: "Click translate to show", boundingBox: CGRect(x: 0.12, y: 0.63, width: 0.65, height: 0.06), style: nil),
                ScreenshotTranslateLineAnchor(text: "Chinese overlay.", boundingBox: CGRect(x: 0.12, y: 0.55, width: 0.45, height: 0.06), style: nil),
            ],
            blockStyle: ScreenshotTranslateStyle(
                background: ScreenshotTranslateRGB(r: 0.98, g: 0.98, b: 0.98),
                foreground: ScreenshotTranslateRGB(r: 0.11, g: 0.11, b: 0.13),
                isComplexBackground: false
            )
        )
    ])
    check(view.translate.mode == .active && view.translate.blockRects.count == 1,
          "应用译文块后进入激活态并计算原位覆盖矩形")
    if let cr = view.confirmedRect, let blockRect = view.translate.blockRects.first {
        check(cr.contains(blockRect), "译文覆盖矩形钳制在选区范围内不越界")
    }
    let spaceKey = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                    timestamp: 0, windowNumber: win.windowNumber, context: nil,
                                    characters: " ", charactersIgnoringModifiers: " ",
                                    isARepeat: false, keyCode: 49)!
    _ = view.translateHandleKeyDown(with: spaceKey)
    check(view.translate.showOriginal, "按 Space 可切换为显示英文原图对照")
    _ = view.translateHandleKeyDown(with: spaceKey)
    check(!view.translate.showOriginal, "再次按 Space 可切回中文覆盖")
    _ = view.applyToolSelection(.rectangle)
    check(!view.translate.isActiveOrLoading && view.tool == .rectangle, "切换标注工具自动退出翻译模式")
    _ = view.enterTranslateLoading()
    view.applyTranslatedBlocks([
        ScreenshotTranslatedBlock(
            id: "tr-0",
            sourceText: "Exit check",
            translatedText: "退出检查",
            boundingBox: CGRect(x: 0.2, y: 0.4, width: 0.3, height: 0.1),
            lineCount: 1,
            lineHeight: 0.08,
            lineAnchors: [],
            blockStyle: nil
        )
    ])
    view.escRequest()
    check(!view.translate.isActiveOrLoading && view.phase == .annotating, "翻译态下按 Esc 退出翻译但保留截图会话")

    // 流式渐进上屏 + 布局缓存探针
    _ = view.enterTranslateLoading()
    view.applyPartialTranslatedBlocks([
        ScreenshotTranslatedBlock(
            id: "tr-0",
            sourceText: "First paragraph.",
            translatedText: "第一段。",
            boundingBox: CGRect(x: 0.1, y: 0.7, width: 0.5, height: 0.08),
            lineCount: 1,
            lineHeight: 0.06,
            lineAnchors: [
                ScreenshotTranslateLineAnchor(text: "First paragraph.", boundingBox: CGRect(x: 0.1, y: 0.7, width: 0.5, height: 0.08), style: nil)
            ],
            blockStyle: ScreenshotTranslateStyle(
                background: ScreenshotTranslateRGB(r: 1, g: 1, b: 1),
                foreground: ScreenshotTranslateRGB(r: 0.1, g: 0.1, b: 0.12),
                isComplexBackground: false
            )
        )
    ], completedCount: 1, totalCount: 2)
    check(view.translate.mode == .active && view.translate.streamingProgress?.completed == 1
          && view.translate.streamingProgress?.total == 2,
          "流式首段到达即切激活态并记录进度 1/2")
    let cachedVerBefore = view.translate.blocksVersion
    view.applyTranslatedBlocks(view.translate.blocks)
    check(view.translate.streamingProgress == nil && view.translate.blocksVersion > cachedVerBefore,
          "全部译文完成时清零流式进度并刷新布局版本")

    print(failures == 0 ? "\n✅ UIProbe 全部通过" : "\n❌ UIProbe 失败 \(failures) 项")
    exit(failures == 0 ? 0 : 1)
}
