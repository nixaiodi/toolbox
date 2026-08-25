import AppKit

/// 选区覆盖层视图（两阶段）：
/// Phase 1 selecting —— 拖拽出选区（尺寸提示/把手），松手确认后进入标注阶段；
/// Phase 2 annotating —— 工具栏接管工具选择，鼠标在选区内绘制标注，Enter 导出。
/// 渲染纪律：全部由鼠标/键盘事件触发重绘，无任何定时器（铁律①）。
final class SelectionView: NSView, NSTextFieldDelegate {

    enum Phase { case selecting, annotating }

    // MARK: 回调（由 SessionCoordinator 注入）

    var onSelectionConfirmed: ((CGRect) -> Void)?      // 参数=视图坐标选区
    var onRequestFinish: (() -> Void)?                 // Enter：导出
    var onCancel: (() -> Void)?
    var onStateChanged: (() -> Void)?                  // 供工具栏回刷
    var onRequestSaveFile: (() -> Void)?               // 双击暗幕空白：直接保存文件（2026-08-24）
    var onSelectionRectChanged: ((NSRect) -> Void)?    // 选区边框被拖拽调整后回调（视图坐标）
    // MARK: 会话状态

    let frozenFrame: FrozenFrame
    private(set) var phase: Phase = .selecting
    var confirmedRect: NSRect?                         // 视图坐标（y 向下）；几何扩展写入选区
    let engine = UndoEngine()

    /// 当前激活的标注工具。nil = 无工具态（默认）：拖空白移动选区、点元素选中编辑。
    /// （2026-08-24 用户裁定：默认不选任何工具；再次点击同一工具即取消）
    var tool: ToolKind? = nil { didSet { notifyChanged() } }
    /// 马赛克/橡皮三段式状态：首点选中方框默认 → 再点切模式 → 三点取消
    var didCycleSubmode = false
    var colorIndex = 0 { didSet { notifyChanged() } }
    var strokeWidth: CGFloat = 5 { didSet { notifyChanged() } }

    enum MosaicMode { case brush, rect }
    var mosaicMode: MosaicMode = .rect      // 默认方框（用户偏好 2026-08-24）
    enum EraseMode { case brush, rect }
    var eraserMode: EraseMode = .rect       // 默认方框（用户偏好 2026-08-24）

    // MARK: 选区几何手势状态（逻辑在 SelectionGeometry.swift 扩展）
    enum SelHandle { case nw, n, ne, e, se, s, sw, w }
    /// 调整大小手势：起手时快照全部标注（归一化坐标基于 orig 矩形）
    var selResize: (kind: SelHandle, orig: NSRect, start: NSPoint,
                    snapshot: [Annotation])?
    /// 整体移动手势（无工具态、选区内空白按下）
    var selMove: (orig: NSRect, start: NSPoint, snapshot: [Annotation])?


    /// 当前选中的已有标注（点击选中，滚轮调整其大小）
    var selectedIndex: Int?
    var mosaicBase: CGImage? { didSet { overlayDirty = true } }

    // 行内文字编辑（嵌在视图内，随窗口同 firstResponder，杜绝焦点丢失）
    private var activeTextEditor: NSTextField?

    // 窗口识别（M3）：会话开始时由协调器注入一次快照
    var windows: [WindowInfo] = []
    private var hoveredWindow: WindowInfo?
    private var pressPoint: NSPoint?
    static var loggedMove = false

    // 手势状态
    var anchorPoint: NSPoint?                 // internal：SelectionEditor 扩展共用
    private var dragPoint: NSPoint?
    var gestureAnchor: CGPoint?               // 归一化
    var gestureCurrent: CGPoint?
    private var mosaicStroke: [CGPoint] = []
    var eraserStroke: [CGPoint] = []

    // MARK: 标注编辑（选中二次调整；交互逻辑在 SelectionEditor.swift 扩展）

    enum EditHandle: Equatable {
        case endpoint(Int)   // 箭头端点索引（0=尾，最后=头）
        case corner(Int)     // 矩形族角点：0=NW 1=NE 2=SW 3=SE（归一化 y 向下）
        case edgeMid(Int)    // 矩形族边中点：0=N 1=S 2=W 3=E
    }

    /// 一次几何编辑手势：original 为按下瞬间快照，拖拽全程以它为基准做绝对换算（无漂移）
    struct ItemGesture {
        let index: Int
        let original: Annotation
        let startN: CGPoint
        let handle: EditHandle?   // nil = 整体拖动
    }

    var itemGesture: ItemGesture?

    // 绘制缓存
    private lazy var backgroundImage: NSImage = {
        NSImage(cgImage: frozenFrame.image,
                size: NSSize(width: frozenFrame.image.width, height: frozenFrame.image.height))
    }()
    private var cachedCropPixel: CGRect?
    private var cachedCropImage: CGImage?
    /// 标注阶段整图缓存（键=标注身份签名，值=合成结果）
    private var cachedComposed: (sig: String, image: CGImage?)?
    var overlayDirty = true
    /// 文字编辑器是否打开（几何扩展用：编辑中禁用选区手势）
    var isTextEditing: Bool { activeTextEditor != nil }

    init(frame: NSRect, frozenFrame: FrozenFrame) {
        self.frozenFrame = frozenFrame
        super.init(frame: frame)
        wantsLayer = true
        // 光标反馈：悬停选区边框/角点时切换调整光标（inVisibleRect 零手动同步）
        addTrackingArea(NSTrackingArea(rect: .zero,
                                       options: [.activeAlways, .cursorUpdate, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    /// 接管键盘焦点：点击选中标注后，删除键/快捷键稳定路由到本视图
    override public var acceptsFirstResponder: Bool { true }

    // MARK: - 鼠标（事件驱动）

    override public func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        switch phase {
        case .selecting:
            pressPoint = p
            anchorPoint = p; dragPoint = p
        case .annotating:
            // 键盘路由加固：任何点击后把焦点收回覆盖层视图（⌘Z/⌫/数字键随时可用）
            if let win = window, win.firstResponder !== self { win.makeFirstResponder(self) }
            if activeTextEditor != nil { finishTextEditor(committing: true); needsDisplay = true; return }
            // ① 边框/角点起手 → 调整截取范围（热区与元素天然错开，优先级最高）
            if selectionResizeMouseDown(at: p) { needsDisplay = true; return }
            let n = normalized(p)
            // ② 双击空白 → 快捷保存（先于移动起手，防止第二次按下被手势吞掉）
            if event.clickCount >= 2, tool != .text, tool != .counter,
               !hitSelectableItem(atViewPoint: p, normalized: n) {
                onRequestSaveFile?()
                return
            }
            guard let sel = confirmedRect, sel.contains(p) else { return }

            // ③ 无工具态（默认）：按住任意位置（含标注元素上）= 整体移动选区；
            // 标注钉在屏幕像素上绝不跟手（2026-08-24 用户裁定）。
            // 标注自身的选中/拖动微调只在工具激活态可用（④ 分支）。
            if tool == nil {
                if selectedIndex != nil { selectedIndex = nil }   // 顺手取消选中，不拦截移动
                if selectionMoveMouseDown(at: p) { needsDisplay = true; return }
                return
            }

            // ④ 工具态：点选编辑优先 → 取消选中 → 落笔
            if beginItemEditing(at: p, normalized: n) { needsDisplay = true; return }
            if selectedIndex != nil { selectedIndex = nil; needsDisplay = true; return }

            switch tool! {
            case .counter:
                engine.perform(AddAnnotationCommand(Annotation(
                    kind: .counter, points: [n], colorIndex: colorIndex,
                    width: strokeWidth, counterValue: engine.state.nextGapCounter)))
                changed()
            case .text:
                beginInlineTextEditor(at: n)
            case .arrow, .rectangle:
                gestureAnchor = n; gestureCurrent = n
            case .mosaic:
                gestureAnchor = n; gestureCurrent = n; mosaicStroke = [n]
            case .eraser:
                gestureAnchor = n; eraserStroke = [n]
            }
        }
        needsDisplay = true
    }

    /// 选区阶段：光标移动 → 更新窗口悬停高亮（事件驱动，仅会话期）
    override public func mouseMoved(with event: NSEvent) {
        guard phase == .selecting, !windows.isEmpty else { return }
        if !Self.loggedMove { Self.loggedMove = true; NSLog("[FSDBG] mouseMoved delivered, wins=\(windows.count)") }
        let p = convert(event.locationInWindow, from: nil)
        guard let winFrame = window?.frame else { return }
        let global = CGPoint(x: winFrame.origin.x + p.x, y: winFrame.origin.y + p.y)
        let hit = WindowScanner.window(at: global, in: windows)
        if hit?.rect != hoveredWindow?.rect {
            hoveredWindow = hit
            needsDisplay = true
        }
    }

    override public func mouseDragged(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        switch phase {
        case .selecting:
            guard anchorPoint != nil else { return }
            dragPoint = p
        case .annotating:
            // 选区几何手势（调整大小 / 整体移动）：每帧绝对重映射，无累积漂移
            if selectionDragged(to: p) { needsDisplay = true; return }
            if activeTextEditor != nil { return }
            if itemGesture != nil { dragItemGesture(to: normalized(p)); needsDisplay = true; return }
            guard gestureAnchor != nil else { return }
            let n = normalized(p)
            gestureCurrent = n
            if tool == .mosaic {
                if let last = mosaicStroke.last, hypot(n.x - last.x, n.y - last.y) > 0.004 {
                    mosaicStroke.append(n)
                }
            } else if tool == .eraser {
                if let last = eraserStroke.last, hypot(n.x - last.x, n.y - last.y) > 0.002 {
                    eraserStroke.append(n)
                }
            }
        }
        needsDisplay = true
    }

    override public func mouseUp(with event: NSEvent) {
        switch phase {
        case .selecting:
            defer { anchorPoint = nil; dragPoint = nil; pressPoint = nil }
            let p = convert(event.locationInWindow, from: nil)
            // 单击（位移<6px）：若命中窗口则整窗捕获
            let moved = pressPoint.map { hypot(p.x - $0.x, p.y - $0.y) } ?? 999
            if moved < 6, let hw = hoveredWindow, let winFrame = window?.frame {
                let viewRect = NSRect(x: hw.rect.minX - winFrame.origin.x,
                                      y: hw.rect.minY - winFrame.origin.y,
                                      width: hw.rect.width, height: hw.rect.height)
                confirmedRect = viewRect
                phase = .annotating
                overlayDirty = true
                onSelectionConfirmed?(viewRect)
                needsDisplay = true
                return
            }
            guard let sel = selectionRect, sel.width >= 8, sel.height >= 8 else {
                onCancel?()
                return
            }
            confirmedRect = sel
            phase = .annotating
            overlayDirty = true
            onSelectionConfirmed?(sel)
            needsDisplay = true
        case .annotating:
            // 选区几何手势收笔（无位移时静默清理，不污染撤销栈）
            if selectionMouseUp() { needsDisplay = true; return }
            if itemGesture != nil { endItemGesture(); needsDisplay = true; return }
            finishStrokeIfNeeded()
        }
    }

    // MARK: - 键盘（全键盘操作，Flameshot 交互内核）

    override public func keyDown(with event: NSEvent) {
        NSLog("[FSDBG] keyDown keyCode=\(event.keyCode) phase=\(phase == .selecting ? "sel" : "anno")")
        let chars = event.charactersIgnoringModifiers ?? ""

        switch phase {
        case .selecting:
            switch event.keyCode {
            case 53: onCancel?()                                  // Esc
            case 36, 76:                                          // Return
                if let sel = selectionRect, sel.width >= 8, sel.height >= 8 {
                    confirmedRect = sel; phase = .annotating
                    overlayDirty = true
                    onSelectionConfirmed?(sel)
                }
            default: super.keyDown(with: event)
            }

        case .annotating:
            // ⌘Z/⇧⌘Z 必须抢先判定：Z 键 keyCode=6，若先进入下方备用位静默分支，
            // 撤销快捷键会被整体吞掉（2026-08-25 用户报告 ⌘Z 无法撤销的根因）。
            // ⚠ 按住 ⇧ 时 charactersIgnoringModifiers 为大写 "Z"，须同时接纳，
            // 否则 ⇧⌘Z 重做同样失效（同批修复）。
            if event.modifierFlags.contains(.command), chars == "z" || chars == "Z" {
                if event.modifierFlags.contains(.shift) { redo() } else { undo() }
                break
            }
            switch event.keyCode {
            case 53:
                if cancelSelectionGeometryGesture() {             // Esc 先退出几何手势（还原）
                    needsDisplay = true
                }
                else if itemGesture != nil { cancelItemGesture() }
                else if selectedIndex != nil { selectedIndex = nil; needsDisplay = true }
                else if activeTextEditor != nil { finishTextEditor(committing: false) }
                else { onCancel?() }                              // 编辑中 Esc 只关编辑器
            case 36, 76: onRequestFinish?()                       // Enter 导出
            case 51, 117:                                         // ⌫ / ForwardDelete：优先删选中项
                if let idx = selectedIndex, engine.items.indices.contains(idx) {
                    engine.perform(RemoveAnnotationCommand(engine.items[idx]))
                    selectedIndex = nil
                    HUD.show("已删除该标注（⌘Z 可撤销）")
                    changed()
                } else if engine.removeTop() != nil {
                    HUD.show("已删除最后一个标注（可先点击选中目标）")
                    changed()
                }
            case 6, 7, 8, 9, 11:                                  // Z X C V B 静默备用位（防系统提示音；⌘Z 已在上方抢先拦截）
                break
            default:
                if let digit = chars.first, digit.isNumber,
                          let idx = digit.wholeNumberValue, (1...6).contains(idx),
                          let kind = ToolKind.allCases[safe: idx - 1] {
                    _ = applyToolSelection((tool == kind) ? nil : kind)
                } else {
                    super.keyDown(with: event)
                }
            }
        }
        needsDisplay = true
    }

    /// 基准测试专用：模拟框选后立即导出剪贴板
    func debugConfirmAndExport(rect: NSRect) {
        confirmedRect = rect
        phase = .annotating
        overlayDirty = true
        needsDisplay = true
        SessionCoordinator.perfExportStart = CFAbsoluteTime()
        onRequestFinish?()
    }

    // MARK: - 外部事件路由（会话监视器调用，不依赖 key 窗口归属）

    /// 全局鼠标移动 → 更新本视图的窗口悬停高亮
    func externalHoverUpdate(globalPoint: CGPoint) {
        guard phase == .selecting, !windows.isEmpty else { return }
        let hit = WindowScanner.window(at: globalPoint, in: windows)
        if hit?.rect != hoveredWindow?.rect {
            hoveredWindow = hit
            needsDisplay = true
        }
    }

    /// Esc 语义：编辑文字时只关编辑器；选区阶段取消整场；标注阶段退出
    func escRequest() {
        if itemGesture != nil { cancelItemGesture(); return }
        switch phase {
        case .selecting:
            onCancel?()
        case .annotating:
            if activeTextEditor != nil { finishTextEditor(committing: false) }
            else { onCancel?() }
        }
    }

    // MARK: - 供协调器/工具栏调用

    func removeTop() { if engine.removeTop() != nil { changed() } }

    /// 在归一化锚点处弹出内嵌文字输入框（与视图同窗口，焦点天然可靠）
    private func beginInlineTextEditor(at n: CGPoint) {
        finishTextEditor(committing: true)   // 若已有编辑器先提交
        let vp = viewPoint(fromNormalized: n)
        let width = min(280, bounds.width - vp.x - 10)
        guard width > 60 else { return }
        let tf = NSTextField(string: "")
        tf.font = .systemFont(ofSize: max(12, strokeWidth * 3.4), weight: .semibold)
        tf.textColor = NSColor(cgColor: Palette.cgColor(colorIndex)) ?? .white
        tf.drawsBackground = false          // 无底框：所见即所得，字号缩放无框体违和
        tf.isBordered = false
        tf.focusRingType = .none
        let frame = NSRect(x: vp.x, y: max(bounds.minY + 6, vp.y - 30),
                           width: width, height: 28)
        tf.frame = frame
        tf.target = self
        tf.action = #selector(textEditorCommit)
        tf.delegate = self
        addSubview(tf)
        activeTextEditor = tf
        window?.makeFirstResponder(tf)       // 同一窗口内，必然成功
    }

    @objc private func textEditorCommit() { finishTextEditor(committing: true) }

    /// 结束行内编辑：committing=false 丢弃；提交非空文本生成文字标注
    private func finishTextEditor(committing: Bool) {
        guard let tf = activeTextEditor else { return }
        activeTextEditor = nil
        let text = committing ? tf.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        // 反解锚点：输入框左上角即锚点（view 坐标 y 向上 → 归一化 y 向下）
        let origin = tf.frame.origin
        let ref = confirmedRect ?? bounds
        let n = CGPoint(x: (origin.x - ref.minX) / max(ref.width, 1),
                        y: 1 - ((origin.y + tf.frame.height) - ref.minY) / max(ref.height, 1))
        tf.removeFromSuperview()
        if window?.firstResponder is NSText {
            window?.makeFirstResponder(self)   // 归还键盘给覆盖层（快捷键 1-5 立即可用）
        }
        guard committing, !text.isEmpty else { return }
        engine.perform(AddAnnotationCommand(Annotation(
            kind: .text, points: [n], colorIndex: colorIndex,
            width: strokeWidth, text: text)))
        changed()
    }

    /// 导出所需快照（Enter 时由协调器读取）
    struct ExportSnapshot {
        let base: CGImage
        let pixelRectInFrame: CGRect
        let annotations: [Annotation]
        let selectionPointWidth: CGFloat
        let geometry: ScreenGeometry
        let displayID: CGDirectDisplayID
    }
    func exportSnapshot() -> ExportSnapshot? {
        guard let sel = confirmedRect else { return nil }
        let pixel = CoordinateMapper.pixelRect(
            fromViewRect: sel, viewSize: bounds.size,
            imageSize: CGSize(width: frozenFrame.image.width, height: frozenFrame.image.height))
        guard let base = frozenFrame.image.cropping(to: pixel) else { return nil }
        return ExportSnapshot(
            base: base,
            pixelRectInFrame: pixel,
            annotations: engine.items,
            selectionPointWidth: sel.width,
            geometry: frozenFrame.geometry,
            displayID: frozenFrame.displayID
        )
    }

    // MARK: - 绘制

    override public func draw(_ dirtyRect: NSRect) {
        // 1. 冻结帧铺底
        backgroundImage.draw(in: bounds, from: .zero, operation: .copy, fraction: 1)
        // 2. 遮罩
        NSColor.black.withAlphaComponent(phase == .selecting ? 0.30 : 0.22).setFill()
        bounds.fill()

        if phase == .selecting {
            if let sel = selectionRect, anchorPoint != nil {
                drawUndimmed(sel)
                drawBorderAndHandles(sel, showSize: true)
            } else if let hw = hoveredWindow, let winFrame = window?.frame {
                // 悬停 = 该窗口区域从暗幕中「提亮聚焦」（用户反馈：不要蓝框与标签）
                let r = NSRect(x: hw.rect.minX - winFrame.origin.x,
                               y: hw.rect.minY - winFrame.origin.y,
                               width: hw.rect.width, height: hw.rect.height)
                drawUndimmed(r)
                NSColor.white.withAlphaComponent(0.28).setStroke()
                let path = NSBezierPath(rect: r.insetBy(dx: 0.5, dy: 0.5))
                path.lineWidth = 1
                path.stroke()
            }
        } else if let sel = confirmedRect {
            drawComposedPreview(sel)   // 预览=导出同一函数，位级一致（所见即所得）
            drawBorderAndHandles(sel, showSize: false)
            if let idx = selectedIndex { drawSelectionUI(forItemAt: idx) }
            if tool == .eraser { drawEraserFeedback() }
        }
    }

    /// 裁剪底图（缓存；预览与导出共用同一 cropping 结果；几何扩展亦复用）
    @discardableResult
    func cropImage(for sel: NSRect) -> CGImage? {
        let pixel = CoordinateMapper.pixelRect(
            fromViewRect: sel, viewSize: bounds.size,
            imageSize: CGSize(width: frozenFrame.image.width, height: frozenFrame.image.height))
        if pixel != cachedCropPixel {
            cachedCropImage = frozenFrame.image.cropping(to: pixel)
            cachedCropPixel = pixel
        }
        return cachedCropImage
    }

    /// 选区内"去遮罩"：复用导出同款 cropping 路径（AGENTS.md 决策 2026-08-23）
    private func drawUndimmed(_ sel: NSRect) {
        if let sub = cropImage(for: sel) {
            NSImage(cgImage: sub, size: sel.size).draw(in: sel, from: .zero, operation: .copy, fraction: 1)
        }
    }

    /// 标注阶段整图预览：直接调用导出用的 AnnotationRenderer.composite(base:)，
    /// 与最终成图共用同一函数与同一底图，从机制上消灭"预览≠成图"类 bug。
    private func drawComposedPreview(_ sel: NSRect) {
        guard let crop = cropImage(for: sel) else { return }
        let items = engine.items + temporaryAnnotations()
        let sig = Self.identitySignature(items)
            + "|mosaic:\(mosaicBase != nil)|crop:\(cachedCropPixel?.intHash ?? -1)"
        if overlayDirty || cachedComposed?.sig != sig {
            let image = AnnotationRenderer.composite(base: crop,
                                                     annotations: items,
                                                     selectionPointWidth: sel.width,
                                                     mosaicImage: mosaicBase)
            cachedComposed = (sig, image)
            overlayDirty = false
        }
        if let image = cachedComposed?.image {
            NSImage(cgImage: image, size: sel.size).draw(in: sel, from: .zero, operation: .copy, fraction: 1)
        }
    }

    /// 标注身份签名：任何影响渲染的字段变化都会改变签名，触发重合成
    private static func identitySignature(_ items: [Annotation]) -> String {
        items.map { item -> String in
            let tail = item.points.last.map { "\(Int($0.x * 1000)),\(Int($0.y * 1000))" } ?? "-"
            return "\(item.id.uuidString.prefix(8))|\(item.kind)|\(item.colorIndex)|\(item.width)|\(item.points.count)|\(tail)|\(item.eraserRect ? "R" : "B")|\(item.text ?? "")|\(item.counterValue ?? -1)"
        }.joined(separator: ";")
    }

    /// 按住绘制时滚动滚轮（触控板双指）实时调粗细/字号——事件驱动，无定时器
    override public func scrollWheel(with event: NSEvent) {
        guard phase == .annotating else { super.scrollWheel(with: event); return }
        // 选中已有标注 → 滚轮直接调整它（用户主路径）
        if let idx = selectedIndex, engine.items.indices.contains(idx) {
            let d = event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 0.4 : 1.5)
            let cur = engine.items[idx].width
            let nv = min(48, max(2, cur - d))
            guard abs(nv - cur) > 0.01 else { return }
            engine.mutateItem(at: idx) { $0.width = nv }
            needsDisplay = true
            HUD.show("大小 \(Int(nv))")
            onStateChanged?()
            return
        }
        let dragging = gestureAnchor != nil || !mosaicStroke.isEmpty || !eraserStroke.isEmpty
        guard dragging || (tool == .text && activeTextEditor != nil) else {
            super.scrollWheel(with: event); return
        }
        let d = event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 0.4 : 1.5)
        let nv = min(48, max(2, strokeWidth - d))
        guard abs(nv - strokeWidth) > 0.01 else { return }
        strokeWidth = nv
        if tool == .text, let tf = activeTextEditor {
            let nf = NSFont.systemFont(ofSize: max(12, nv * 3.4), weight: .semibold)
            tf.font = nf
            // 框体随文字自适应（顶边锚定；视图坐标 y 向上，顶边=origin.y+height）
            let fitH = ceil(nf.boundingRectForFont.height) + 10
            if abs(tf.frame.height - fitH) > 0.5 {
                var f = tf.frame
                f.origin.y += f.height - fitH
                f.size.height = fitH
                tf.frame = f
            }
        }
        HUD.show("大小 \(Int(nv))")
        needsDisplay = true
        onStateChanged?()
    }

    private func temporaryAnnotations() -> [Annotation] {
        guard let a = gestureAnchor, let c = gestureCurrent, let t = tool else { return [] }
        switch t {
        case .arrow:
            return [Annotation(kind: .arrow, points: [a, c], colorIndex: colorIndex, width: strokeWidth)]
        case .rectangle:
            return [Annotation(kind: .rectangle, points: [a, c], colorIndex: colorIndex, width: strokeWidth)]
        case .mosaic:
            if mosaicMode == .rect {
                return [Annotation(kind: .mosaic, points: [a, c], colorIndex: colorIndex,
                                   width: strokeWidth, mosaicRect: true)]
            }
            return mosaicStroke.count >= 2
                ? [Annotation(kind: .mosaic, points: mosaicStroke, colorIndex: colorIndex, width: strokeWidth)]
                : []
        case .eraser:
            // 像素语义：拖拽轨迹/框选矩形作为一条真实擦除笔画参与实时预览
            if eraserMode == .rect {
                guard let a = gestureAnchor, let c = gestureCurrent else { return [] }
                return [Annotation(kind: .eraser, points: [a, c],
                                   colorIndex: 0, width: strokeWidth, eraserRect: true)]
            }
            guard !eraserStroke.isEmpty else { return [] }
            return [Annotation(kind: .eraser, points: eraserStroke,
                               colorIndex: 0, width: strokeWidth)]
        case .text, .counter:
            return []
        }
    }

    // MARK: - 选区几何（手势实现在 SelectionGeometry.swift 扩展）

    /// 光标悬停反馈：调整热区 / 无工具态可移动暗示
    override public func cursorUpdate(with event: NSEvent) {
        if updateSelectionCursor(at: convert(event.locationInWindow, from: nil)) { return }
        super.cursorUpdate(with: event)
    }

    private func drawBorderAndHandles(_ sel: NSRect, showSize: Bool) {
        NSColor.systemBlue.setStroke()
        let border = NSBezierPath(rect: sel.insetBy(dx: 1, dy: 1))
        border.lineWidth = 2
        border.stroke()
        NSColor.white.setFill()
        NSColor.systemBlue.setStroke()
        for corner in Self.handlePoints(for: sel) {
            NSBezierPath(rect: corner).fill()
            NSBezierPath(rect: corner).stroke()
        }
        if showSize {
            let label = "\(Int(sel.width)) × \(Int(sel.height))"
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
                .foregroundColor: NSColor.white,
                .backgroundColor: NSColor.black.withAlphaComponent(0.55),
            ]
            let size = label.size(withAttributes: attrs)
            var origin = NSPoint(x: sel.minX, y: sel.maxY + 6)
            if origin.y + size.height > bounds.maxY { origin.y = sel.minY - size.height - 4 }
            origin.x = min(origin.x, bounds.maxX - size.width - 4)
            label.draw(at: origin, withAttributes: attrs)
        }
    }

    private static func handlePoints(for sel: NSRect) -> [NSRect] {
        let s: CGFloat = 7
        let xs = [sel.minX - s / 2, sel.midX - s / 2, sel.maxX - s / 2]
        let ys = [sel.minY - s / 2, sel.maxY - s / 2]
        return ys.flatMap { y in xs.map { NSRect(x: $0, y: y, width: s, height: s) } }
    }

    // MARK: - 私有工具

    private var selectionRect: NSRect? {
        guard let a = anchorPoint, let d = dragPoint else { return nil }
        return NSRect(x: min(a.x, d.x), y: min(a.y, d.y),
                      width: abs(d.x - a.x), height: abs(d.y - a.y))
    }

    /// 视图坐标（原点左下、y 向上）→ 归一化坐标（原点左上、y 向下）。
    /// ⚠️ 两条铁律（M1 两次实测教训，见 AGENTS.md 2026-08-23）：
    /// ① 非翻转 NSView 的鼠标 y 自底向上，必须做 1-y 翻转；
    /// ② 标注阶段必须相对【选区】归一化（渲染画布=选区裁剪图），
    ///    相对整屏归一化会让标注严重位移——这正是"圈哪显示都不对"的根因。
    /// internal：SelectionEditor 扩展共用
    func normalized(_ viewPoint: NSPoint) -> CGPoint {
        let ref = (phase == .annotating) ? (confirmedRect ?? bounds) : bounds
        func clamp01(_ v: CGFloat) -> CGFloat { min(1, max(0, v)) }
        guard ref.width > 0, ref.height > 0 else { return .zero }
        return CGPoint(x: clamp01((viewPoint.x - ref.minX) / ref.width),
                       y: clamp01(1 - (viewPoint.y - ref.minY) / ref.height))
    }

    /// 归一化坐标 → 视图坐标（normalized 的逆变换，供文字编辑框定位）
    func viewPoint(fromNormalized n: CGPoint) -> NSPoint {
        let ref = confirmedRect ?? bounds
        return NSPoint(x: ref.minX + n.x * ref.width,
                       y: ref.minY + (1 - n.y) * ref.height)
    }

    /// 橡皮擦收笔：整条轨迹/框选矩形作为一条命令入库（像素语义，见 AnnotationRenderer）。
    /// 撤销一次=恢复一整笔；被擦区域在渲染层 destinationOut 抠洞，不改动任何已有标注。
    private func commitEraserStroke() {
        let isRect = eraserMode == .rect
        var pts: [CGPoint] = []
        if isRect, let a = gestureAnchor, let c = gestureCurrent {
            pts = [a, c]
        } else if !isRect {
            pts = eraserStroke
        }
        guard !pts.isEmpty else { return }
        if isRect {
            let a = pts[0], b = pts[1]
            guard abs(b.x - a.x) > 0.002, abs(b.y - a.y) > 0.002 else { return }  // 忽略误触空框
        }
        engine.perform(AddAnnotationCommand(Annotation(kind: .eraser, points: pts,
                                                       colorIndex: 0, width: strokeWidth,
                                                       eraserRect: isRect)))
        changed()
    }

    /// 命中测试（归一化坐标；rx/ry 为归一化容差）。
    /// 橡皮擦笔画不参与点选（"擦除即事实"），故无对应分支。
    static func hitTest(item: Annotation, point: CGPoint, rx: CGFloat, ry: CGFloat) -> Bool {
        if item.kind == .mosaic && item.mosaicRect {
            let a = item.points[0], b = item.points[1]
            return point.x >= min(a.x,b.x)-rx && point.x <= max(a.x,b.x)+rx &&
                   point.y >= min(a.y,b.y)-ry && point.y <= max(a.y,b.y)+ry
        }
        func near(_ a: CGPoint, _ b: CGPoint) -> Bool {
            hypot(a.x-b.x, a.y-b.y) < max(rx, ry) * 1.6
        }
        func nearSeg(_ p: CGPoint, _ q1: CGPoint, _ q2: CGPoint) -> Bool {
            let dx = q2.x-q1.x, dy = q2.y-q1.y
            let len2 = dx*dx+dy*dy
            let t = len2 == 0 ? 0 : max(0, min(1, ((p.x-q1.x)*dx+(p.y-q1.y)*dy)/len2))
            return near(p, CGPoint(x: q1.x+t*dx, y: q1.y+t*dy))
        }
        switch item.kind {
        case .text, .counter:
            return near(point, item.points[0])
        case .arrow, .mosaic:
            guard item.points.count >= 2 else { return false }
            if item.points.count == 2 { return nearSeg(point, item.points[0], item.points[1]) }
            for i in 1..<item.points.count where nearSeg(point, item.points[i-1], item.points[i]) { return true }
            return false
        case .rectangle:
            let a = item.points[0], b = item.points[1]
            let onEdge = (abs(point.x-a.x)<rx || abs(point.x-b.x)<rx) &&
                         point.y >= min(a.y,b.y)-ry && point.y <= max(a.y,b.y)+ry ||
                         (abs(point.y-a.y)<ry || abs(point.y-b.y)<ry) &&
                         point.x >= min(a.x,b.x)-rx && point.x <= max(a.x,b.x)+rx
            let inBox = point.x > min(a.x,b.x)+rx && point.x < max(a.x,b.x)-rx &&
                        point.y > min(a.y,b.y)+ry && point.y < max(a.y,b.y)-ry
            return onEdge && !inBox
        default: return false
        }
    }

    private func finishStrokeIfNeeded() {
        defer {
            gestureAnchor = nil; gestureCurrent = nil
            mosaicStroke = []; eraserStroke = []
        }
        if tool == .eraser {
            if eraserMode != .rect, let c = gestureCurrent, !eraserStroke.isEmpty {
                eraserStroke.append(c)      // 收笔补上最后一个采样点
            }
            commitEraserStroke()
            return
        }
        guard let a = gestureAnchor, let c = gestureCurrent, let t = tool else { return }
        switch t {
        case .arrow where hypot(c.x - a.x, c.y - a.y) > 0.003:
            engine.perform(AddAnnotationCommand(Annotation(kind: .arrow, points: [a, c],
                                                           colorIndex: colorIndex, width: strokeWidth)))
        case .rectangle where abs(c.x - a.x) > 0.003 || abs(c.y - a.y) > 0.003:
            engine.perform(AddAnnotationCommand(Annotation(kind: .rectangle, points: [a, c],
                                                           colorIndex: colorIndex, width: strokeWidth)))
        case .mosaic where mosaicMode == .rect &&
                (abs(c.x - a.x) > 0.003 || abs(c.y - a.y) > 0.003):
            engine.perform(AddAnnotationCommand(Annotation(kind: .mosaic, points: [a, c],
                                                           colorIndex: colorIndex,
                                                           width: strokeWidth, mosaicRect: true)))
        case .mosaic where mosaicStroke.count >= 2:
            engine.perform(AddAnnotationCommand(Annotation(kind: .mosaic, points: mosaicStroke,
                                                           colorIndex: colorIndex, width: strokeWidth)))
        default:
            break
        }
        changed()
    }

    /// internal：SelectionEditor 扩展共用
    func changed() {
        overlayDirty = true
        needsDisplay = true
        onStateChanged?()
    }

    private func notifyChanged() { onStateChanged?() }

    /// 输入框内按 Esc：丢弃文字（不结束会话）
    public func control(_ control: NSControl, textView: NSTextView,
                        doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.cancelOperation(_:)),
           control === activeTextEditor {
            finishTextEditor(committing: false)
            return true
        }
        return false
    }
}

private extension NSRect {
    var intHash: Int {
        Int(origin.x) &* 31 &+ Int(origin.y) &* 17 &+ Int(size.width) &+ Int(size.height)
    }
}
