import AppKit

/// SelectionView 标注编辑扩展（2026-08-24 细节体验）：
/// 点击已标注元素进入选中态，可整体拖动、把手调整、滚轮粗细/大小、⌫ 删除、Esc 取消。
///
/// 交互矩阵：
///  - 箭头：尾/头两个圆点手柄拖动改端点，杆身拖动整体移动
///  - 矩形 / 框选马赛克 / 框选橡皮擦：4 角 + 4 边中点共 8 把手，内部拖动整体移动
///  - 文字：拖动移动；滚轮缩放字号（渲染字号绑定 width）
///  - 数字：拖动移动；滚轮缩放圆圈
///  - 画笔马赛克 / 画笔橡皮擦：不可选中（涂抹优先），滚轮粗细仍可用
///
/// 撤销纪律：拖拽全程用 UndoEngine.mutateItem 静默修改（不进栈），
/// 收笔时静默还原快照再 perform ReplaceAnnotationCommand —— 撤销/重做完整往返。
extension SelectionView {

    // MARK: - 命中与起手

    /// mouseDown 编辑入口。返回 true 表示事件被编辑路径消费。
    func beginItemEditing(at p: CGPoint, normalized n: CGPoint) -> Bool {
        guard phase == .annotating, let sel = confirmedRect else { return false }

        // 1) 已选中项的把手优先
        if let idx = selectedIndex, engine.items.indices.contains(idx),
           let handle = hitHandle(of: engine.items[idx], atViewPoint: p) {
            itemGesture = ItemGesture(index: idx, original: engine.items[idx],
                                      startN: n, handle: handle)
            return true
        }

        // 2) 自由涂抹工具永不进入选择（橡皮擦 / 画笔马赛克）
        if tool == .eraser || (tool == .mosaic && mosaicMode == .brush) { return false }

        // 3) 点选最上层可选元素：命中即选中并立即起手整体拖动
        if let idx = topmostSelectableItem(atViewPoint: p, normalized: n, in: sel) {
            selectedIndex = idx
            selectedID = engine.items[idx].id
            selectionAutoSelected = false   // F4-11：手动点选恢复原语义（先点空白取消再落笔）
            window?.makeFirstResponder(self)   // 确保删除键/快捷键路由到本视图
            HUD.show("已选中：拖动移动 · 把手调整 · 滚轮大小 · ⌫删除 · Esc取消")
            itemGesture = ItemGesture(index: idx, original: engine.items[idx],
                                      startN: n, handle: nil)
            return true
        }
        return false
    }

    /// 只读判定：该点是否落在可选标注元素（或已选项的把手）上。
    /// 供「双击空白=保存」做空白判定——命中即非空白，双击让位给编辑语义。
    /// 与 beginItemEditing 的区别：零副作用，不改选中态、不起手势。
    func hitSelectableItem(atViewPoint p: CGPoint, normalized n: CGPoint) -> Bool {
        guard phase == .annotating, let sel = confirmedRect else { return false }
        if let idx = selectedIndex, engine.items.indices.contains(idx),
           hitHandle(of: engine.items[idx], atViewPoint: p) != nil {
            return true
        }
        if tool == .eraser || (tool == .mosaic && mosaicMode == .brush) { return false }
        return topmostSelectableItem(atViewPoint: p, normalized: n, in: sel) != nil
    }

    /// 可选中判定（2026-08-24 用户裁定）：橡皮擦笔画「擦除即事实」，落笔后不可
    /// 再选中/调整——含框选模式。附带收益：隐形擦除区域不再拦截后续点击。
    /// 画笔马赛克同理不可选（涂抹优先）。
    /// internal：F4-11「画完即选中」的 autoSelectJustDrawn 复用同一判定。
    func isSelectable(_ ann: Annotation) -> Bool {
        switch ann.kind {
        case .arrow, .rectangle, .text, .counter, .callout:
            return true
        case .mosaic:
            return ann.mosaicRect      // 框选马赛克可调，画笔不可
        case .eraser:
            return false               // 擦除即事实：不参与点选与二次调整
        }
    }

    // MARK: - 擦除即失效（2026-09-03 用户裁定：被橡皮擦擦到一点的元素不可再选中）

    /// 元素是否被栈序更晚的橡皮擦笔画擦到任意部分。
    /// 与渲染器同款时序栈语义（橡皮擦只影响它之前绘制的内容）：
    /// 纯函数按当前标注栈即时计算——撤销/重做橡皮擦后，选中资格自动恢复/再失效。
    func isErasedByLaterStroke(_ idx: Int) -> Bool {
        guard engine.items.indices.contains(idx), let sel = confirmedRect else { return false }
        let ann = engine.items[idx]
        let rx = 8 / max(sel.width, 1), ry = 8 / max(sel.height, 1)
        for j in (idx + 1)..<engine.items.count {
            let e = engine.items[j]
            guard e.kind == .eraser else { continue }
            if eraserStroke(e, touches: ann, rx: rx, ry: ry) { return true }
        }
        return false
    }

    /// 单条橡皮擦笔画是否擦到元素（覆盖几何与渲染一致：框选=填充矩形，画笔=圆帽折线通道）。
    private func eraserStroke(_ e: Annotation, touches ann: Annotation,
                              rx: CGFloat, ry: CGFloat) -> Bool {
        let brushR = max(e.width * 2.2, 8) / 2        // 渲染器 brushLineWidth 的一半（点）
        // 框选/画笔快速 AABB 预筛：不相交直接跳过 1600 点采样循环
        let annBounds = elementRoughBounds(ann)
        if !annBounds.isEmpty, let eraseBounds = eraserRoughBounds(e, expandPt: e.eraserRect ? 0 : brushR),
           !eraseBounds.intersects(annBounds) {
            return false
        }
        // 快路径：框选模式且元素粗包围盒整体落在擦除矩形内 → 必然被擦（免采样）
        if e.eraserRect, e.points.count >= 2 {
            let a = viewPoint(fromNormalized: e.points[0])
            let b = viewPoint(fromNormalized: e.points[1])
            let eraseRect = NSRect(x: min(a.x, b.x), y: min(a.y, b.y),
                                   width: abs(b.x - a.x), height: abs(b.y - a.y))
            if eraseRect.contains(annBounds) { return true }
        }
        let rPt = e.eraserRect ? 0 : brushR           // 框选为填充区域采样，不外扩；画笔按通道半径外扩
        for p in eraserCoverageSamples(e) {
            if sample(p, touches: ann, rx: rx, ry: ry, expandPt: rPt) { return true }
        }
        return false
    }

    /// 橡皮擦覆盖区采样（视图点）：框选=自适应网格（步长≤容差带保证命中），
    /// 画笔=沿折线按半径/2 步进（顶点必采，圆帽通道）。
    private func eraserCoverageSamples(_ e: Annotation) -> [NSPoint] {
        var pts: [NSPoint] = []
        if e.eraserRect {
            guard e.points.count >= 2 else { return pts }
            let a = viewPoint(fromNormalized: e.points[0])
            let b = viewPoint(fromNormalized: e.points[1])
            let w = abs(b.x - a.x), h = abs(b.y - a.y)
            guard w > 0.5, h > 0.5 else { return pts }
            let step = max(4, sqrt(max(w * h, 1) / 1600))   // 4pt 步长保命中 ±8pt 容差带；上限 1600 样本
            let nx = max(2, Int(w / step) + 1), ny = max(2, Int(h / step) + 1)
            let x0 = min(a.x, b.x), y0 = min(a.y, b.y)
            for iy in 0..<ny {
                let py = y0 + min(CGFloat(iy) * step, h)
                for ix in 0..<nx {
                    pts.append(NSPoint(x: x0 + min(CGFloat(ix) * step, w), y: py))
                }
            }
        } else {
            guard let first = e.points.first else { return pts }
            let stepPt = max(max(e.width * 2.2, 8) / 4, 2)
            var prev = viewPoint(fromNormalized: first)
            pts.append(prev)
            for k in 1..<e.points.count {
                let cur = viewPoint(fromNormalized: e.points[k])
                let dx = cur.x - prev.x, dy = cur.y - prev.y
                let len = hypot(dx, dy)
                if len <= stepPt {
                    pts.append(cur)
                } else {
                    let n = Int(ceil(len / stepPt))
                    for s in 1...n {
                        let t = CGFloat(s) / CGFloat(n)
                        pts.append(NSPoint(x: prev.x + dx * t, y: prev.y + dy * t))
                    }
                }
                prev = cur
            }
        }
        return pts
    }

    /// 单个覆盖采样点是否命中元素。盒类元素用包围盒外扩画笔半径；
    /// 线/框类复用归一化 hitTest，容差外扩画笔半径（归一化）。
    private func sample(_ p: NSPoint, touches ann: Annotation,
                        rx: CGFloat, ry: CGFloat, expandPt: CGFloat) -> Bool {
        switch ann.kind {
        case .text:
            return textHitBox(ann).insetBy(dx: -expandPt, dy: -expandPt).contains(p)
        case .counter:
            return counterHitCircle(ann).insetBy(dx: -expandPt, dy: -expandPt).contains(p)
        case .callout:
            if calloutBoxViewRect(ann).insetBy(dx: -expandPt, dy: -expandPt).contains(p) { return true }
            if let a = ann.points.first {
                return calloutAnchorDotViewRect(a).insetBy(dx: -expandPt, dy: -expandPt).contains(p)
            }
            return false
        default:
            let n = normalized(p)
            guard let sel = confirmedRect else { return false }
            return SelectionView.hitTest(item: ann, point: n,
                                         rx: rx + expandPt / max(sel.width, 1),
                                         ry: ry + expandPt / max(sel.height, 1))
        }
    }

    /// 橡皮擦自身粗包围盒（视图点），用于相交预筛
    private func eraserRoughBounds(_ e: Annotation, expandPt: CGFloat) -> NSRect? {
        guard !e.points.isEmpty else { return nil }
        let vs = e.points.map { viewPoint(fromNormalized: $0) }
        var minX = vs[0].x, maxX = vs[0].x, minY = vs[0].y, maxY = vs[0].y
        for p in vs {
            minX = min(minX, p.x); maxX = max(maxX, p.x)
            minY = min(minY, p.y); maxY = max(maxY, p.y)
        }
        let pad = expandPt + 8
        return NSRect(x: minX - pad, y: minY - pad,
                      width: maxX - minX + pad * 2, height: maxY - minY + pad * 2)
    }

    /// 元素粗包围盒（视图点）：供框选快路径的"整体在擦除矩形内"判定。
    private func elementRoughBounds(_ ann: Annotation) -> NSRect {
        switch ann.kind {
        case .text: return textHitBox(ann)
        case .counter: return counterHitCircle(ann)
        case .callout:
            let box = calloutBoxViewRect(ann)
            guard let a = ann.points.first else { return box }
            return box.union(calloutAnchorDotViewRect(a))
        default:
            guard !ann.points.isEmpty else { return .zero }
            let vs = ann.points.map { viewPoint(fromNormalized: $0) }
            var minX = vs[0].x, maxX = vs[0].x, minY = vs[0].y, maxY = vs[0].y
            for p in vs {
                minX = min(minX, p.x); maxX = max(maxX, p.x)
                minY = min(minY, p.y); maxY = max(maxY, p.y)
            }
            return NSRect(x: minX - 10, y: minY - 10,
                          width: maxX - minX + 20, height: maxY - minY + 20)
        }
    }

    /// 自后向前找最上层命中元素。矩形族用归一化 hitTest；
    /// 文字/数字在视图空间做包围盒/圆形近似命中（更符合直觉）。
    private func topmostSelectableItem(atViewPoint p: CGPoint,
                                       normalized n: CGPoint,
                                       in ref: NSRect) -> Int? {
        let rx = 8 / max(ref.width, 1), ry = 8 / max(ref.height, 1)
        for (offset, ann) in engine.items.reversed().enumerated() {
            let idx = engine.items.count - 1 - offset
            guard isSelectable(ann) else { continue }
            guard !isErasedByLaterStroke(idx) else { continue }   // 擦除即失效：被擦到的元素不再可选
            switch ann.kind {
            case .text:
                if textHitBox(ann).contains(p) { return idx }
            case .counter:
                if counterHitCircle(ann).contains(p) { return idx }
            case .callout:
                // F4-9：框体或锚点色点命中均可（拖动整体移动，原地点击进编辑）
                if calloutBoxViewRect(ann).contains(p) { return idx }
                if let anchor = ann.points.first,
                   calloutAnchorDotViewRect(anchor).contains(p) { return idx }
            default:
                if SelectionView.hitTest(item: ann, point: n, rx: rx, ry: ry) { return idx }
            }
        }
        return nil
    }

    /// 文字包围盒精确计算（视图点）：复用 CalloutLayout.textSize 与渲染器同源测量
    private func textHitBox(_ ann: Annotation) -> NSRect {
        guard let anchor = ann.points.first else { return .zero }
        let fs = max(9, ann.width * 3.6)
        let text = ann.text ?? ""
        let measured = CalloutLayout.textSize(text: text.isEmpty ? " " : text,
                                              fontSize: fs,
                                              maxWidth: .greatestFiniteMagnitude)
        let w = max(fs * 0.8, measured.width)
        let h = max(fs * 1.25, measured.height)
        let origin = viewPoint(fromNormalized: anchor)
        return NSRect(x: origin.x - 4, y: origin.y - h - 2,
                      width: w + 8, height: h + 4)
    }

    /// 数字圆圈命中（视图点）：半径取渲染半径的视图近似值
    private func counterHitCircle(_ ann: Annotation) -> NSRect {
        guard let center = ann.points.first else { return .zero }
        let r = max(11, ann.width * 2.4 * 0.62) + 5
        let c = viewPoint(fromNormalized: center)
        return NSRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)
    }

    // MARK: - 把手几何

    /// 元素的可调把手列表（橡皮擦笔画不可选中，永远为空）
    func editHandles(for ann: Annotation) -> [EditHandle] {
        switch ann.kind {
        case .arrow:
            return [.endpoint(0), .endpoint(max(0, ann.points.count - 1))]
        case .rectangle, .mosaic:
            let isRectFamily = (ann.kind == .rectangle)
                || (ann.kind == .mosaic && ann.mosaicRect)
            guard isRectFamily, ann.points.count >= 2 else { return [] }
            return [.corner(0), .corner(1), .corner(2), .corner(3),
                    .edgeMid(0), .edgeMid(1), .edgeMid(2), .edgeMid(3)]
        case .eraser, .text, .counter, .callout:
            // 注释（2026-08-29）：气泡+红点=一个整体，无独立把手；拖动任一处=整体移动，
            // 原地单击=回编辑。尾巴方向由放置时智能选边一次定死，不支持单独改指向。
            return []
        }
    }

    /// 把手的归一化坐标
    func handleLocation(for ann: Annotation, _ h: EditHandle) -> CGPoint? {
        switch h {
        case .endpoint(let i):
            guard ann.points.indices.contains(i) else { return nil }
            return ann.points[i]
        case .corner(let c), .edgeMid(let c):
            guard ann.points.count >= 2 else { return nil }
            let a = ann.points[0], b = ann.points[1]
            let minX = min(a.x, b.x), maxX = max(a.x, b.x)
            let minY = min(a.y, b.y), maxY = max(a.y, b.y)
            let midX = (minX + maxX) / 2, midY = (minY + maxY) / 2
            switch (h, c) {
            case (.corner, 0): return CGPoint(x: minX, y: minY)   // NW
            case (.corner, 1): return CGPoint(x: maxX, y: minY)   // NE
            case (.corner, 2): return CGPoint(x: minX, y: maxY)   // SW
            case (.corner, 3): return CGPoint(x: maxX, y: maxY)   // SE
            case (.edgeMid, 0): return CGPoint(x: midX, y: minY)  // N
            case (.edgeMid, 1): return CGPoint(x: midX, y: maxY)  // S
            case (.edgeMid, 2): return CGPoint(x: minX, y: midY)  // W
            case (.edgeMid, 3): return CGPoint(x: maxX, y: midY)  // E
            default: return nil
            }
        }
    }

    /// 把手命中：视图空间 10pt 容差
    func hitHandle(of ann: Annotation, atViewPoint p: CGPoint) -> EditHandle? {
        for h in editHandles(for: ann) {
            guard let loc = handleLocation(for: ann, h) else { continue }
            let v = viewPoint(fromNormalized: loc)
            if hypot(p.x - v.x, p.y - v.y) <= 10 { return h }
        }
        return nil
    }

    // MARK: - 拖拽应用

    /// 拖拽帧驱动：以按下瞬间快照为基准做绝对换算，杜绝增量累积漂移
    func dragItemGesture(to n: CGPoint) {
        guard let g = itemGesture, engine.items.indices.contains(g.index) else { return }
        let dx = n.x - g.startN.x, dy = n.y - g.startN.y
        engine.mutateItem(at: g.index) { item in
            Self.applyItemEdit(original: g.original, handle: g.handle,
                               dx: dx, dy: dy, to: &item)
        }
        changed()
    }

    /// 收笔：有实际变化才入撤销栈（先静默还原快照，再以命令形式落新值）
    func endItemGesture() {
        guard let g = itemGesture else { return }
        itemGesture = nil
        guard engine.items.indices.contains(g.index) else { return }
        let final = engine.items[g.index]
        guard final != g.original else { return }
        engine.mutateItem(at: g.index) { $0 = g.original }
        engine.perform(ReplaceAnnotationCommand(old: g.original, new: final))
        changed()
    }

    /// Esc 取消进行中的编辑手势：还原快照
    func cancelItemGesture() {
        guard let g = itemGesture else { return }
        itemGesture = nil
        if engine.items.indices.contains(g.index) {
            engine.mutateItem(at: g.index) { $0 = g.original }
        }
        changed()
    }

    /// 几何变换核心：nil=平移；endpoint=改端点；corner/edgeMid=改矩形对角点对。
    /// 归一化坐标 y 向下，全部在同一坐标系内运算。
    static func applyItemEdit(original: Annotation, handle: EditHandle?,
                              dx: CGFloat, dy: CGFloat, to item: inout Annotation) {
        func clamped(_ v: CGPoint) -> CGPoint {
            CGPoint(x: min(1, max(0, v.x)), y: min(1, max(0, v.y)))
        }
        var pts = original.points

        switch handle {
        case nil:
            for i in pts.indices { pts[i].x += dx; pts[i].y += dy }

        case .endpoint(let i):
            guard pts.indices.contains(i) else { break }
            pts[i] = clamped(CGPoint(x: pts[i].x + dx, y: pts[i].y + dy))

        case .edgeMid(let e):
            guard pts.count >= 2 else { break }
            var a = pts[0], b = pts[1]
            let aIsLeft = a.x <= b.x, aIsTop = a.y <= b.y
            switch e {
            case 0: if aIsTop { a.y += dy } else { b.y += dy }       // N 边
            case 1: if aIsTop { b.y += dy } else { a.y += dy }       // S 边
            case 2: if aIsLeft { a.x += dx } else { b.x += dx }      // W 边
            default: if aIsLeft { b.x += dx } else { a.x += dx }     // E 边
            }
            pts = [a, b]

        case .corner(let c):
            guard pts.count >= 2 else { break }
            var a = pts[0], b = pts[1]
            let aIsLeft = a.x <= b.x, aIsTop = a.y <= b.y
            let useMinX = (c == 0 || c == 2), useMinY = (c == 0 || c == 1)
            let nx = (useMinX ? min(a.x, b.x) : max(a.x, b.x)) + dx
            let ny = (useMinY ? min(a.y, b.y) : max(a.y, b.y)) + dy
            if useMinX == aIsLeft { a.x = nx } else { b.x = nx }
            if useMinY == aIsTop { a.y = ny } else { b.y = ny }
            pts = [a, b]
        }

        item.points = pts
    }

    // MARK: - 选中态 UI

    /// 选中元素的把手/轮廓绘制（视图层 UI，不进渲染管线）
    func drawSelectionUI(forItemAt idx: Int) {
        guard engine.items.indices.contains(idx) else { return }
        let ann = engine.items[idx]
        let accent = NSColor.controlAccentColor

        // 矩形族：形状虚线框
        let isRectFamily = ann.kind == .rectangle
            || (ann.kind == .mosaic && ann.mosaicRect)
        if isRectFamily, ann.points.count >= 2 {
            let p0 = viewPoint(fromNormalized: ann.points[0])
            let p1 = viewPoint(fromNormalized: ann.points[1])
            let r = CGRect(x: min(p0.x, p1.x), y: min(p0.y, p1.y),
                           width: abs(p1.x - p0.x), height: abs(p1.y - p0.y))
            let dash = NSBezierPath(rect: r.insetBy(dx: -3, dy: -3))
            dash.setLineDash([4, 4], count: 2, phase: 0)
            accent.setStroke()
            dash.lineWidth = 1
            dash.stroke()
        }

        // 文字选中虚线框（补齐零提示环境下的选中可见性）
        if ann.kind == .text, !isTextEditing {
            let r = textHitBox(ann)
            let dash = NSBezierPath(roundedRect: r, xRadius: 4, yRadius: 4)
            dash.setLineDash([4, 4], count: 2, phase: 0)
            accent.setStroke()
            dash.lineWidth = 1
            dash.stroke()
        }

        // 数字序号选中外圈
        if ann.kind == .counter, let center = ann.points.first {
            let c = viewPoint(fromNormalized: center)
            let r = max(9, ann.width * 2.4) + 4
            let ring = NSBezierPath(ovalIn: NSRect(x: c.x - r, y: c.y - r,
                                                   width: r * 2, height: r * 2))
            ring.setLineDash([4, 3], count: 2, phase: 0)
            accent.setStroke()
            ring.lineWidth = 1.2
            ring.stroke()
        }

        // 注释（F4-9）：框体虚线框 + 锚点小圈（无把手，整体拖动；圈径随红点实际尺寸）
        // 行内编辑中不画（2026-09-07 用户规格）：深色编辑器本体即视觉，
        // 虚线叠在气泡上且与生长中的框错位，反而破坏美观
        if ann.kind == .callout, isEditingCallout(at: idx) {
            // 跳过（编辑器就是选中态的视觉本体）
        } else if ann.kind == .callout, ann.points.count >= 2 {
            let r = calloutBoxViewRect(ann).insetBy(dx: -3, dy: -3)
            let dash = NSBezierPath(roundedRect: r, xRadius: 5, yRadius: 5)
            dash.setLineDash([4, 4], count: 2, phase: 0)
            accent.setStroke()
            dash.lineWidth = 1
            dash.stroke()
            let c = viewPoint(fromNormalized: ann.points[0])
            let ringR = CalloutLayout.dotRadius(
                fontSize: CalloutLayout.fontSize(strokeWidth: ann.width)) + 4
            let ring = NSBezierPath(ovalIn: NSRect(x: c.x - ringR, y: c.y - ringR,
                                                   width: ringR * 2, height: ringR * 2))
            accent.setStroke()
            ring.lineWidth = 1
            ring.stroke()
        }

        // 把手
        for h in editHandles(for: ann) {
            guard let loc = handleLocation(for: ann, h) else { continue }
            let v = viewPoint(fromNormalized: loc)
            switch h {
            case .endpoint:
                let ring = NSBezierPath(ovalIn: CGRect(x: v.x - 5.5, y: v.y - 5.5,
                                                       width: 11, height: 11))
                NSColor.white.setFill(); ring.fill()
                accent.setStroke(); ring.lineWidth = 1.5; ring.stroke()
            default:
                let s = CGRect(x: v.x - 3.5, y: v.y - 3.5, width: 7, height: 7)
                NSColor.white.setFill()
                NSBezierPath(rect: s).fill()
                accent.setStroke()
                NSBezierPath(rect: s).stroke()
            }
        }
    }

    // MARK: - 橡皮擦拖拽反馈

    /// 橡皮擦拖拽反馈（纯 UI，不进渲染管线）：
    /// 画笔=光标指示环；框选=暗色蒙层预填 + 黑白双描边虚线框 + 四角把手 + 尺寸标签，
    /// 保证在任何背景上都能看清将要擦除的范围。
    func drawEraserFeedback() {
        let dragging = gestureAnchor != nil || !eraserStroke.isEmpty
        guard dragging else { return }

        if eraserMode == .rect, let a = gestureAnchor, let c = gestureCurrent {
            let p0 = viewPoint(fromNormalized: a)
            let p1 = viewPoint(fromNormalized: c)
            let r = CGRect(x: min(p0.x, p1.x), y: min(p0.y, p1.y),
                           width: abs(p1.x - p0.x), height: abs(p1.y - p0.y))
            guard r.width > 1, r.height > 1 else { return }

            // 蒙层预告：该区域将被擦除（露出原图）
            NSColor.black.withAlphaComponent(0.25).setFill()
            NSBezierPath(rect: r).fill()

            // 双描边虚线：黑底白面，任何背景可见
            for (inset, color, width) in [(1.5 as CGFloat, NSColor.black.withAlphaComponent(0.55), 2.6 as CGFloat),
                                          (0.0 as CGFloat, NSColor.white.withAlphaComponent(0.95), 1.2 as CGFloat)] {
                let border = NSBezierPath(rect: r.insetBy(dx: -inset, dy: -inset))
                border.setLineDash([5, 4], count: 2, phase: 0)
                color.setStroke()
                border.lineWidth = width
                border.stroke()
            }

            // 四角把手
            for corner in [r.origin,
                           CGPoint(x: r.maxX, y: r.minY),
                           CGPoint(x: r.minX, y: r.maxY),
                           CGPoint(x: r.maxX, y: r.maxY)] {
                let s = CGRect(x: corner.x - 3.5, y: corner.y - 3.5, width: 7, height: 7)
                NSColor.white.setFill()
                NSBezierPath(rect: s).fill()
                NSColor.controlAccentColor.setStroke()
                NSBezierPath(rect: s).stroke()
            }

            // 尺寸标签（复用选区阶段样式）
            let label = "\(Int(r.width)) × \(Int(r.height))"
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
                .foregroundColor: NSColor.white,
                .backgroundColor: NSColor.black.withAlphaComponent(0.55),
            ]
            let size = label.size(withAttributes: attrs)
            var origin = NSPoint(x: r.minX, y: r.maxY + 6)
            if origin.y + size.height > bounds.maxY { origin.y = r.minY - size.height - 4 }
            origin.x = min(origin.x, bounds.maxX - size.width - 4)
            label.draw(at: origin, withAttributes: attrs)
        }

        // 光标指示环（两种模式都显示）
        let cur: CGPoint? = eraserMode == .rect
            ? gestureCurrent.flatMap { viewPoint(fromNormalized: $0) }
            : eraserStroke.last.map { viewPoint(fromNormalized: $0) }
        guard let c = cur else { return }
        let r = max(strokeWidth * 1.1, 4)   // 与 AnnotationRenderer.brushLineWidth 半径同基准
        NSColor.white.withAlphaComponent(0.95).setStroke()
        NSBezierPath(ovalIn: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)).stroke()
        NSColor.black.withAlphaComponent(0.55).setStroke()
        NSBezierPath(ovalIn: CGRect(x: c.x - r - 1.2, y: c.y - r - 1.2,
                                    width: r * 2 + 2.4, height: r * 2 + 2.4)).stroke()
    }
}
