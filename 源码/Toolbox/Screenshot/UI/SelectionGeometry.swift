import AppKit

/// 选区几何手势扩展（2026-08-24）：确认后的二次调整——拖边框/角改大小、
/// 无工具态拖空白整体移动。与 SelectionEditor 同拆分纪律（主文件 ≤800 行）。
///
/// 核心语义：标注钉在冻结帧像素上——矩形变化时归一化坐标按新旧矩形**绝对重映射**
/// （每帧从「原始矩形+快照」推导，零累积漂移）；收笔统一走
/// 「还原快照 → perform ReplaceAllItemsCommand」，撤销完整往返。
extension SelectionView {

    // MARK: - 命中检测

    /// 命中检测：角点容差 10pt（优先）、边框容差 5pt。仅 annotating 阶段生效。
    func selectionResizeHandle(at p: CGPoint) -> SelHandle? {
        guard phase == .annotating, let r = confirmedRect,
              !isTextEditing else { return nil }
        let cTol: CGFloat = 10, eTol: CGFloat = 5
        if  abs(p.x - r.minX) <= cTol && abs(p.y - r.minY) <= cTol { return .nw }
        if  abs(p.x - r.maxX) <= cTol && abs(p.y - r.minY) <= cTol { return .ne }
        if  abs(p.x - r.minX) <= cTol && abs(p.y - r.maxY) <= cTol { return .sw }
        if  abs(p.x - r.maxX) <= cTol && abs(p.y - r.maxY) <= cTol { return .se }
        let west  = abs(p.x - r.minX) <= eTol, east  = abs(p.x - r.maxX) <= eTol
        let north = abs(p.y - r.minY) <= eTol, south = abs(p.y - r.maxY) <= eTol
        if north && p.x > r.minX && p.x < r.maxX { return .n }
        if south && p.x > r.minX && p.x < r.maxX { return .s }
        if west  && p.y > r.minY && p.y < r.maxY { return .w }
        if east  && p.y > r.minY && p.y < r.maxY { return .e }
        return nil
    }

    /// 由原矩形 + 把手方向 + 拖拽位移推导新矩形：不允许翻转、钳制视图边界、最小 24pt。
    private func updatedSelectionRect(orig: NSRect, kind: SelHandle,
                                      start: NSPoint, now: NSPoint) -> NSRect {
        let dx = now.x - start.x, dy = now.y - start.y
        var minX = orig.minX, maxX = orig.maxX, minY = orig.minY, maxY = orig.maxY
        if kind == .nw || kind == .w || kind == .sw { minX = orig.minX + dx }
        if kind == .ne || kind == .e || kind == .se { maxX = orig.maxX + dx }
        if kind == .nw || kind == .n || kind == .ne { minY = orig.minY + dy }
        if kind == .sw || kind == .s || kind == .se { maxY = orig.maxY + dy }
        let minS: CGFloat = 24
        minX = max(bounds.minX, min(minX, orig.maxX - minS))
        maxX = min(bounds.maxX, max(maxX, orig.minX + minS))
        minY = max(bounds.minY, min(minY, orig.maxY - minS))
        maxY = min(bounds.maxY, max(maxY, orig.minY + minS))
        return NSRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    // MARK: - 手势入口（返回 true 表示事件被消费）

    /// 边框/角点起手 → 调整大小
    func selectionResizeMouseDown(at p: CGPoint) -> Bool {
        guard let kind = selectionResizeHandle(at: p), let sel = confirmedRect else { return false }
        selResize = (kind, sel, p, engine.items)
        return true
    }

    /// 无工具态按下 → 整体移动选区（含标注元素上方：标注不参与无工具态交互，
    /// 2026-08-24 用户裁定「标注的信息不能移动」）
    func selectionMoveMouseDown(at p: CGPoint) -> Bool {
        guard phase == .annotating, tool == nil, !isTextEditing,
              let sel = confirmedRect, sel.contains(p),
              selectionResizeHandle(at: p) == nil else { return false }
        selMove = (sel, p, engine.items)
        NSCursor.closedHand.push()
        return true
    }

    /// 拖拽步进：resize / move 共用（每帧绝对重映射）
    func selectionDragged(to p: CGPoint) -> Bool {
        if let g = selResize {
            applyGeometry(g.snapshot, orig: g.orig,
                          to: updatedSelectionRect(orig: g.orig, kind: g.kind,
                                                   start: g.start, now: p))
            return true
        }
        if let g = selMove {
            let dx = p.x - g.start.x, dy = p.y - g.start.y
            var newR = g.orig.offsetBy(dx: dx, dy: dy)
            newR.origin.x = max(bounds.minX, min(newR.origin.x, bounds.maxX - newR.width))
            newR.origin.y = max(bounds.minY, min(newR.origin.y, bounds.maxY - newR.height))
            applyGeometry(g.snapshot, orig: g.orig, to: newR)
            return true
        }
        return false
    }

    /// 收笔：几何无变化则静默清理（防误入撤销栈）；有变化才落批量替换命令
    func selectionMouseUp() -> Bool {
        if let g = selResize {
            selResize = nil
            NSCursor.pop()
            finishGeometry(snapshot: g.snapshot, orig: g.orig)
            return true
        }
        if let g = selMove {
            selMove = nil
            NSCursor.pop()
            finishGeometry(snapshot: g.snapshot, orig: g.orig)
            return true
        }
        return false
    }

    /// Esc 退出几何手势：还原原始矩形与快照
    func cancelSelectionGeometryGesture() -> Bool {
        guard let g = selResize ?? selMove.map({ (kind: SelHandle.nw, orig: $0.orig,
                                                  start: $0.start, snapshot: $0.snapshot) })
        else { return false }
        selResize = nil
        selMove = nil
        NSCursor.pop()
        applyGeometry(g.snapshot, orig: g.orig, to: g.orig)
        onSelectionRectChanged?(g.orig)   // 还原后工具栏归位
        return true
    }

    // MARK: - 几何应用与收笔

    /// 静默套用重映射结果（不进撤销栈；数量恒等，下标安全）
    private func applyGeometry(_ base: [Annotation], orig: NSRect, to newR: NSRect) {
        confirmedRect = newR
        let mapped = Self.remapped(base, from: orig, to: newR, snapScale: pixelSnapScale)
        guard mapped.count == engine.items.count else { return }
        for i in engine.items.indices { engine.mutateItem(at: i) { $0 = mapped[i] } }
        overlayDirty = true
        // 注意：拖动中不通知工具栏（用户裁定：松手后一次性吸附，避免实时乱跳）
        needsDisplay = true
    }

    /// 冻结帧像素网格（点 → 像素的吸附比例）：标注重映射时按它吸附，每帧落点恒定
    var pixelSnapScale: CGSize {
        CGSize(width: CGFloat(frozenFrame.image.width) / max(bounds.width, 1),
               height: CGFloat(frozenFrame.image.height) / max(bounds.height, 1))
    }

    /// 收笔：还原快照 → perform 批量替换（撤销完整往返）→ 重生成马赛克底图。
    /// 数量对账：拖拽期间标注栈发生变化（新增/删除/撤销）时放弃整表替换——
    /// ReplaceAllItemsCommand 是无 id 对账的整表赋值，会把中途落库的标注整个吞掉。
    private func finishGeometry(snapshot: [Annotation], orig: NSRect) {
        let newR = confirmedRect ?? orig
        guard engine.items.count == snapshot.count else {
            overlayDirty = true
            changed()
            regenerateMosaicBase()
            onSelectionRectChanged?(newR)
            needsDisplay = true
            return
        }
        applySilently(snapshot, from: orig, to: newR)
        let mapped = Self.remapped(snapshot, from: orig, to: newR, snapScale: pixelSnapScale)
        if !mapped.isEmpty, newR != orig {
            engine.perform(ReplaceAllItemsCommand(old: snapshot, new: mapped))
        }
        overlayDirty = true
        changed()
        regenerateMosaicBase()
        onSelectionRectChanged?(newR)
        if newR != orig {
            HUD.show("选区已调整 \(Int(newR.width)) × \(Int(newR.height))")
        }
        needsDisplay = true
    }

    /// 归一化坐标跨矩形重映射（静态纯函数）。
    /// 语义 = 标注钉在屏幕像素上（2026-08-24 用户裁定；2026-09-08 用户实锤修复）：
    /// 归一化契约是 y 向下（见 SelectionView.normalized 铁律），重映射必须先经
    /// (1 - y) 翻转还原为视图绝对 y、钉住不动、再翻回新矩形的 y 向下归一化。
    /// 旧实现漏了翻转（ay = minY + y·height，把 y 向下当 y 向上用），端到端效果
    /// = 标注垂直位移 2×选区中心位移 → 拖边框时标注 1:1 跟着边走（用户看到的
    /// 「标注反向移动」）；此前测试只验证两点相对位移一致，镜像不破坏相对关系故未拦截。
    ///
    /// snapScale != nil 时把绝对坐标吸附到冻结帧像素网格（2026-09-18 用户反馈）：
    /// 调整选区大小时每帧反算的绝对坐标落在小数点上，合成图栅格化量化到不同
    /// 像素 → 标注亚像素抖动。吸附后每帧落点恒为整数像素，零抖动（偏差 ≤ 半像素）。
    static func remapped(_ items: [Annotation], from old: NSRect,
                         to new: NSRect, snapScale: CGSize? = nil) -> [Annotation] {
        guard old.width > 0, old.height > 0, new.width > 0, new.height > 0 else { return [] }
        func snap(_ v: CGFloat, scale: CGFloat) -> CGFloat {
            scale > 0 ? (v * scale).rounded() / scale : v
        }
        return items.map { item in
            var it = item
            it.points = item.points.map { pt in
                var ax = old.minX + pt.x * old.width
                var ay = old.minY + (1 - pt.y) * old.height
                if let s = snapScale {
                    ax = snap(ax, scale: s.width)
                    ay = snap(ay, scale: s.height)
                }
                return CGPoint(x: (ax - new.minX) / new.width,
                               y: 1 - (ay - new.minY) / new.height)
            }
            return it
        }
    }

    /// 静默套用（供收笔前的还原动作）
    func applySilently(_ base: [Annotation], from old: NSRect, to new: NSRect) {
        let mapped = Self.remapped(base, from: old, to: new, snapScale: pixelSnapScale)
        guard mapped.count == engine.items.count else { return }
        for i in engine.items.indices { engine.mutateItem(at: i) { $0 = mapped[i] } }
    }

    /// 选区变化后按需重建马赛克底图：仅当选用了马赛克工具或已有马赛克标注时才算，否则直接清空节省 CPU/内存
    func regenerateMosaicBase() {
        guard let sel = confirmedRect, let crop = cropImage(for: sel) else { return }
        guard tool == .mosaic || engine.items.contains(where: { $0.kind == .mosaic }) else {
            mosaicBase = nil
            return
        }
        let targetSize = CGSize(width: crop.width, height: crop.height)
        Task.detached(priority: .userInitiated) { [weak self] in
            let mosaic = AnnotationRenderer.pixelated(crop)
            await MainActor.run { [weak self] in
                guard let self,
                      let currentSel = self.confirmedRect,
                      let currentCrop = self.cropImage(for: currentSel),
                      CGSize(width: currentCrop.width, height: currentCrop.height) == targetSize else { return }
                self.mosaicBase = mosaic   // 仅当选区尺寸未再次变化时落位，防错位拉伸
            }
        }
    }

    // MARK: - 光标反馈

    /// 返回 true 表示已设置专用光标（调用方跳过 super）
    func updateSelectionCursor(at p: CGPoint) -> Bool {
        if selMove != nil { NSCursor.closedHand.set(); return true }
        if selResize != nil { NSCursor.crosshair.set(); return true }
        switch selectionResizeHandle(at: p) {
        case .n, .s: NSCursor.resizeUpDown.set(); return true
        case .e, .w: NSCursor.resizeLeftRight.set(); return true
        case .nw, .ne, .sw, .se: NSCursor.crosshair.set(); return true
        case nil: break
        }
        // 无工具态：选区内任意位置 = 可整体移动（张开手掌暗示）
        if tool == nil, let r = confirmedRect, r.contains(p) {
            NSCursor.openHand.set()
            return true
        }
        return false
    }
}
