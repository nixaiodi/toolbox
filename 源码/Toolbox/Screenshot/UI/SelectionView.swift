import AppKit

/// 选区覆盖层视图（两阶段）：
/// Phase 1 selecting —— 拖拽出选区（尺寸提示/把手），松手确认后进入标注阶段；
/// Phase 2 annotating —— 工具栏接管工具选择，鼠标在选区内绘制标注，Enter 导出。
/// 渲染纪律：全部由鼠标/键盘事件触发重绘，无任何定时器（铁律①）。
final class SelectionView: NSView {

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
    let ocr = SelectionOCRController()
    let translate = SelectionTranslateController()

    /// 当前激活的标注工具。nil = 无工具态（默认）：拖空白移动选区、点元素选中编辑。
    /// （2026-08-24 用户裁定：默认不选任何工具；再次点击同一工具即取消）
    var tool: ToolKind? = nil { didSet { notifyChanged() } }
    var colorIndex = 0 {
        didSet {
            // F4-9 反馈②：注释编辑中的文字颜色跟色板实时联动
            if let ed = activeCalloutEditor {
                editingCalloutColorIndex = colorIndex
                let c = CalloutLayout.textColor(paletteIndex: colorIndex)
                ed.textColor = c
                ed.insertionPointColor = c
                var attrs = ed.typingAttributes
                attrs[.foregroundColor] = c
                ed.typingAttributes = attrs
                needsDisplay = true
            }
            // F4-12：文字编辑器同样跟面板颜色实时联动
            if let tf = activeTextEditor {
                editingTextColorIndex = colorIndex
                let c = NSColor(cgColor: Palette.cgColor(colorIndex)) ?? tf.textColor ?? .white
                tf.textColor = c
                tf.insertionPointColor = c
            }
            notifyChanged()
        }
    }
    /// 初始粗细 4（2026-09-07 用户再修订：滑条区间 2–24，默认 4）。
    /// 会话级全局粗细（2026-09-07 用户裁定，取代决策#6/#8 的每工具粗细槽位）：
    /// 调一次全部工具生效（方框/箭头/马赛克/橡皮擦/文字/注释/数字），下次截图回默认。
    var strokeWidth: CGFloat = 4 { didSet { notifyChanged() } }

    enum MosaicMode { case brush, rect }
    var mosaicMode: MosaicMode = .rect      // 默认方框（用户偏好 2026-08-24）
    var mosaicStyle: MosaicStyle = .pixel
    enum EraseMode { case brush, rect }
    var eraserMode: EraseMode = .rect       // 默认方框（用户偏好 2026-08-24）

    // MARK: - F4-12 每工具会话参数与二级选项面板（docs/F4-12 方案 §4）

    /// 每工具颜色槽位（决策#6/#8 修订 2026-09-07：仅存颜色；粗细改会话级全局
    /// ——用户裁定「调一次全部工具统一生效，本次截图有效，下次截图回默认」）
    struct ToolDefaults {
        var colorIndex: Int = 0
    }
    var toolDefaults: [ToolKind: ToolDefaults] = [:]

    /// 工具形态开关（面板切换，只影响后续新画——方案 §4.4）
    var arrowAsLine = false       // 箭头面板：true = 直线
    var rectAsEllipse = false     // 方框面板：true = 圆形

    /// 工具激活/取消回调（协调器据此展开/收起对应二级选项面板；快捷键与工具钮同路汇聚）
    var onToolActivated: ((ToolKind?) -> Void)?

    /// 行内编辑器（文字/注释气泡）打开/关闭 或 拖拽绘制进行中 回调（2026-09-07 用户规格：
    /// 在截图区域内使用工具时二级选项面板自动隐藏，不遮挡视线；用完/编辑结束恢复）
    var onInlineEditingChanged: ((Bool) -> Void)?
    private var lastInlineEditing = false
    /// 面板收起判定沿边沿触发（去重）：编辑器开着，或正在拖拽绘制
    /// （箭头/矩形/马赛克/橡皮擦共用 gestureAnchor/笔画缓冲，其余工具无手势态）
    func notifyInlineEditing() {
        let now = isTextEditing || gestureAnchor != nil
            || !mosaicStroke.isEmpty || !eraserStroke.isEmpty
        guard now != lastInlineEditing else { return }
        lastInlineEditing = now
        onInlineEditingChanged?(now)
    }

    /// 滑条调整选中标注的进行中编辑（拖动开始快照 → 松手落一条 Replace = 一次拖动一步撤销）
    var widthEdit: (index: Int, original: Annotation)?

    // MARK: 选区几何手势状态（逻辑在 SelectionGeometry.swift 扩展）
    enum SelHandle { case nw, n, ne, e, se, s, sw, w }
    /// 调整大小手势：起手时快照全部标注（归一化坐标基于 orig 矩形）
    var selResize: (kind: SelHandle, orig: NSRect, start: NSPoint,
                    snapshot: [Annotation])?
    /// 整体移动手势（无工具态、选区内空白按下）
    var selMove: (orig: NSRect, start: NSPoint, snapshot: [Annotation])?


    /// 当前选中的已有标注（点击选中，滚轮调整其大小）。
    /// selectedID 与 selectedIndex 成对维护：下标会因删除/撤销/重做位移，
    /// 失效校验必须按 id 比对，否则选中/微调会落到别的标注上（数据丢失根因）。
    var selectedIndex: Int? {
        didSet { if selectedIndex == nil { selectedID = nil } }
    }
    var selectedID: UUID?
    /// 「画完即选中」标记（F4-11）：true = 该选中来自刚收笔/提交的标注，
    /// 下一次空白处落笔直接开画下一笔（不被"点空白取消选中"吞掉）；手动点选恢复原语义。
    var selectionAutoSelected = false
    /// 按样式缓存已生成的马赛克底图（用到哪种样式按需计算哪种，零白算）
    var mosaicCache: [MosaicStyle: CGImage] = [:] {
        didSet { overlayDirty = true; needsDisplay = true }
    }
    var mosaicBase: CGImage? {
        get { mosaicCache[mosaicStyle] ?? mosaicCache[.pixel] }
        set {
            if let v = newValue { mosaicCache[mosaicStyle] = v }
            else { mosaicCache.removeAll() }
        }
    }

    // 行内文字编辑（2026-09-07 重做，拆分至 SelectionTextEditor.swift）
    var activeTextEditor: CalloutEditorView?
    var editingTextID: UUID?
    var editingTextColorIndex: Int?

    // 注释气泡行内编辑（F4-9，拆分至 SelectionTextEditor.swift）
    var activeCalloutEditor: CalloutEditorView?
    var pendingCalloutAnchor: CGPoint?              // 放置中：归一化锚点
    var pendingCalloutSide: CalloutLayout.Side = .right   // 放置瞬间选边一次定死
    var editingCalloutIndex: Int?                   // 编辑已有注释时记录（视觉用；提交按 editingCalloutID 定位）
    var editingCalloutID: UUID?                     // 编辑中注释的身份：提交/删除按 id 定位
    var editingCalloutColorIndex: Int?              // 编辑中注释保持原色（未改色时不被全局 colorIndex 覆盖）
    private var calloutResizeTimer: Timer?          // 滚轮调字号后延迟落撤销栈（一次滚动=一步撤销）
    private var itemPressPoint: NSPoint?            // 选中起手点：位移判别「点击=编辑 / 拖动=移动」

    // 窗口识别（M3）：会话开始时由协调器注入一次快照
    var windows: [WindowInfo] = []
    private var hoveredWindow: WindowInfo?
    private var pressPoint: NSPoint?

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
    // F-8（2026-09-16）：NSImage 尺寸必须声明为**点尺寸**（像素 ÷ 实际比例），
    // 让系统把冻结帧当作 2x 表现绘制到点 bounds → 1:1 像素映射、无重采样。
    // 原来直接用像素尺寸，AppKit 视其为 1x 图再缩放进 bounds，2x 屏上发虚。
    private lazy var backgroundImage: NSImage = {
        let scale = frozenFrame.actualScale(viewSize: bounds.size)
        return NSImage(cgImage: frozenFrame.image,
                size: NSSize(width: CGFloat(frozenFrame.image.width) / scale,
                             height: CGFloat(frozenFrame.image.height) / scale))
    }()
    var cachedCropPixel: CGRect?
    private var cachedCropImage: CGImage?
    /// 标注阶段整图缓存（键=标注身份签名，值=合成结果）
    private var cachedComposed: (sig: String, image: CGImage?)?
    var overlayDirty = true
    /// 文字编辑器是否打开（几何扩展用：编辑中禁用选区手势）
    var isTextEditing: Bool { activeTextEditor != nil || activeCalloutEditor != nil }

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

    deinit {
        calloutResizeTimer?.invalidate()
    }

    // MARK: - 跨屏渲染倍率（坑#4 复现修复，F-8 的另一半）
    // layer-backed 视图的 layer 在首次 display 时才由 AppKit 建，且可能用错误倍率
    // 初始化（实测 1x 外接屏建出 contentsScale=2.0）——presentOverlays 里
    // WindowBackingScale.apply 调用时 layer 尚不存在，设不进去。
    // 必须在 layer 真正存在之后（首帧 draw / 跨屏切换）按所在屏 backingScale 补同步，
    // 否则整屏冻结帧按 2x 渲染再缩回 1x → 外接屏选区画面发虚。
    override public func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        syncLayerContentsScale()
    }

    private func syncLayerContentsScale() {
        guard let layer, let scale = window?.backingScaleFactor, scale > 0,
              layer.contentsScale != scale else { return }
        layer.contentsScale = scale
    }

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
            if ocrHandleMouseDown(with: event, at: p) { return }
            if translateHandleMouseDown(with: event, at: p) { return }
            // F4-9 注释编辑期点击分流：框内点击由编辑器自身 mouseDown 处理（空文本=翻转），
            // 这里兜住锚点色点点击（空文本=翻转）与其余点击（先提交，与文字工具同语义）。
            // ⚠ 必须先于下方「焦点回收」执行：回收会把 firstResponder 从编辑器夺走，
            // 翻转后光标丢失、无法直接输入（2026-09-XX 用户报告的翻转丢光标根因）。
            if let ed = activeCalloutEditor {
                let typed = ed.string.trimmingCharacters(in: .whitespacesAndNewlines)
                if typed.isEmpty, let anchor = pendingCalloutAnchor,
                   ed.frame.contains(p) || calloutAnchorDotViewRect(anchor).contains(p) {
                    flipPendingCallout()   // 内部会把焦点还给编辑器，光标不丢
                    needsDisplay = true
                    return
                }
                finishCalloutEditor(committing: true)
                needsDisplay = true
                return
            }
            // 键盘路由加固：任何点击后把焦点收回覆盖层视图（⌘Z/⌫/数字键随时可用）
            if let win = window, win.firstResponder !== self { win.makeFirstResponder(self) }
            if activeTextEditor != nil { finishTextEditor(committing: true); needsDisplay = true; return }
            // ① 边框/角点起手 → 调整截取范围（热区与元素天然错开，优先级最高）
            if selectionResizeMouseDown(at: p) { needsDisplay = true; return }
            let n = normalized(p)
            // ② 双击空白 → 快捷保存（先于移动起手，防止第二次按下被手势吞掉）
            if event.clickCount >= 2, tool != .text, tool != .counter, tool != .callout,
               !hitSelectableItem(atViewPoint: p, normalized: n) {
                onRequestSaveFile?()
                return
            }
            guard let sel = confirmedRect, sel.contains(p) else { return }

            // ③ 无工具态（默认）：按住任意位置（含标注元素上）= 整体移动选区；
            // 标注钉在屏幕像素上绝不跟手（2026-08-24 用户裁定）。
            // 标注自身的选中/拖动微调只在工具激活态可用（④ 分支）。
            if tool == nil {
                if selectedIndex != nil {
                    commitWidthEdit()
                    selectedIndex = nil; selectionAutoSelected = false
                }   // 顺手取消选中，不拦截移动
                if selectionMoveMouseDown(at: p) { needsDisplay = true; return }
                return
            }

            // ④ 工具态：点选编辑优先 → 取消选中 → 落笔
            if beginItemEditing(at: p, normalized: n) {
                itemPressPoint = p                // F4-9：记录起手点，mouseUp 位移判别点击/拖动
                needsDisplay = true; return
            }
            // F4-11「画完即选中」：自动选中的第一次落笔不吞——直接开画下一笔；
            // 手动点选中的仍维持原语义（先点空白取消选中，再落笔）。
            if selectedIndex != nil, !selectionAutoSelected {
                commitWidthEdit()
                selectedIndex = nil; needsDisplay = true; return
            }
            commitWidthEdit()
            selectionAutoSelected = false
            selectedIndex = nil   // 开新笔：旧选中让位，收笔后自动选中新标注

            switch tool! {
            case .counter:
                engine.perform(AddAnnotationCommand(Annotation(
                    kind: .counter, points: [n], colorIndex: colorIndex,
                    width: strokeWidth, counterValue: engine.state.nextGapCounter)))
                autoSelectJustDrawn()   // F4-11：数字放好即选中，滚轮调圈号立即可用
                changed()
            case .text:
                beginInlineTextEditor(at: n)
            case .callout:
                beginCalloutPlacement(at: n)
            case .arrow, .rectangle:
                gestureAnchor = n; gestureCurrent = n
            case .mosaic:
                gestureAnchor = n; gestureCurrent = n; mosaicStroke = [n]
            case .eraser:
                gestureAnchor = n; eraserStroke = [n]
            }
        }
        notifyInlineEditing()   // 拖拽绘制起手 → 面板自动收起（与行内编辑同路）
        needsDisplay = true
    }

    /// 选区阶段：光标移动 → 更新窗口悬停高亮（事件驱动，仅会话期）
    override public func mouseMoved(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if ocrHandleMouseMoved(at: p) { return }
        if translateHandleMouseMoved(at: p) { return }
        guard phase == .selecting, !windows.isEmpty else { return }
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
            if ocrHandleMouseDragged(at: p) { return }
            if translateHandleMouseDragged(at: p) { return }
            // 选区几何手势（调整大小 / 整体移动）：每帧绝对重映射，无累积漂移
            if selectionDragged(to: p) { needsDisplay = true; return }
            if activeTextEditor != nil { return }
            if activeCalloutEditor != nil { return }   // F4-9：编辑中不响应拖拽手势
            if itemGesture != nil { dragItemGesture(to: normalized(p)); needsDisplay = true; return }
            guard let anchor = gestureAnchor else { return }
            var n = normalized(p)
            // F4-12 决策#7 ⇧ 约束：箭头/直线锁水平垂直；方框圆形态锁正圆
            if event.modifierFlags.contains(.shift) {
                if tool == .arrow {
                    if abs(n.x - anchor.x) >= abs(n.y - anchor.y) { n.y = anchor.y } else { n.x = anchor.x }
                } else if tool == .rectangle, rectAsEllipse {
                    let dx = n.x - anchor.x, dy = n.y - anchor.y
                    let m = max(abs(dx), abs(dy))
                    n = CGPoint(x: anchor.x + (dx < 0 ? -m : m), y: anchor.y + (dy < 0 ? -m : m))
                }
            }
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
                let rawViewRect = NSRect(x: hw.rect.minX - winFrame.origin.x,
                                         y: hw.rect.minY - winFrame.origin.y,
                                         width: hw.rect.width, height: hw.rect.height)
                // 与当前屏幕 bounds 求交集钳制：防止出屏/跨屏窗口使 confirmedRect 大于冻结帧引发标注整体偏移
                let clamped = rawViewRect.intersection(bounds)
                if !clamped.isNull, clamped.width >= 8, clamped.height >= 8 {
                    confirmedRect = clamped
                    phase = .annotating
                    overlayDirty = true
                    onSelectionConfirmed?(clamped)
                    needsDisplay = true
                    return
                }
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
            if ocrHandleMouseUp() { return }
            if translateHandleMouseUp() { return }
            let p = convert(event.locationInWindow, from: nil)
            // 选区几何手势收笔（无位移时静默清理，不污染撤销栈）
            if selectionMouseUp() { needsDisplay = true; return }
            if itemGesture != nil {
                // F4-9：注释/文字元素「原地点击（<4px）= 原位再编辑」，拖动 = 移动
                if let idx = itemGesture?.index, engine.items.indices.contains(idx),
                   let press = itemPressPoint, hypot(p.x - press.x, p.y - press.y) < 4 {
                    let kind = engine.items[idx].kind
                    if kind == .callout {
                        cancelItemGesture()
                        itemPressPoint = nil
                        beginCalloutEdit(index: idx)
                        needsDisplay = true
                        return
                    }
                    if kind == .text {
                        cancelItemGesture()
                        itemPressPoint = nil
                        beginTextEdit(index: idx)
                        needsDisplay = true
                        return
                    }
                }
                itemPressPoint = nil
                endItemGesture(); needsDisplay = true; return
            }
            itemPressPoint = nil
            finishStrokeIfNeeded()
        }
        notifyInlineEditing()   // 收笔 → 面板恢复（沿边去重：无手势则零动作）
    }

    // MARK: - 键盘（全键盘操作，Flameshot 交互内核）

    override public func keyDown(with event: NSEvent) {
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
            case 8 where event.modifierFlags.contains(.command):   // ⌘C：直接复制选区
                // 2026-10-19 用户报修「截图后粘贴的是上一个截图」：覆盖层此前把 C
                // 当静默备用位吞掉（见 .annotating 的 6/7/8/9/11 分支），用户按
                // 习惯「框选 → ⌘C」时毫无反应，剪贴板仍是上一张 → 粘贴自然粘到旧图。
                if let sel = selectionRect, sel.width >= 8, sel.height >= 8 {
                    confirmedRect = sel; phase = .annotating
                    onRequestFinish?()
                }
            default: super.keyDown(with: event)
            }

        case .annotating:
            if ocrHandleKeyDown(with: event) { return }
            if translateHandleKeyDown(with: event) { return }
            // ⌘Z/⇧⌘Z 必须抢先判定：Z 键 keyCode=6，若先进入下方备用位静默分支，
            // 撤销快捷键会被整体吞掉（2026-08-25 用户报告 ⌘Z 无法撤销的根因）。
            // ⚠ 按住 ⇧ 时 charactersIgnoringModifiers 为大写 "Z"，须同时接纳，
            // 否则 ⇧⌘Z 重做同样失效（同批修复）。
            if event.modifierFlags.contains(.command), chars == "z" || chars == "Z" {
                if event.modifierFlags.contains(.shift) { redo() } else { undo() }
                break
            }
            // ⌘C：复制到剪贴板（2026-10-19）。必须与 ⌘Z 一样抢在 6/7/8/9/11
            // 静默备用位之前——否则 C 被整颗吞掉，用户以为复制了，实际剪贴板
            // 还停在上一次的截图（用户报修「粘贴的是上一个截图」的成因之一）。
            if event.modifierFlags.contains(.command), chars == "c" || chars == "C" {
                onRequestFinish?()
                break
            }
            switch event.keyCode {
            case 53:
                if cancelSelectionGeometryGesture() {             // Esc 先退出几何手势（还原）
                    needsDisplay = true
                }
                else if itemGesture != nil { cancelItemGesture() }
                else if selectedIndex != nil { selectedIndex = nil; selectionAutoSelected = false; needsDisplay = true }
                else if activeCalloutEditor != nil { finishCalloutEditor(committing: false) }
                else if activeTextEditor != nil { finishTextEditor(committing: false) }
                else { onCancel?() }                              // 编辑中 Esc 只关编辑器
            case 36, 76: onRequestFinish?()                       // Enter 导出
            case 51, 117:                                         // ⌫ / ForwardDelete：优先删选中项
                deleteSelectedOrTop()   // F4-12 优化#3：与监视器路由共用同一逻辑
            case 123, 124, 125, 126:                              // 方向键：1pt（⇧ 10pt）精细微调标注或选区位置
                let step: CGFloat = event.modifierFlags.contains(.shift) ? 10 : 1
                if !nudgeByArrowKey(keyCode: event.keyCode, step: step) {
                    super.keyDown(with: event)
                }
            case 6, 7, 8, 9, 11:                                  // Z X C V B 静默备用位（防系统提示音；⌘Z 已在上方抢先拦截）
                break
            default:
                if let digit = chars.first, digit.isNumber,
                          let idx = digit.wholeNumberValue, (1...7).contains(idx),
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
        SessionCoordinator.perfExportStart = CFAbsoluteTimeGetCurrent()
        onRequestFinish?()
    }

    // MARK: - 外部事件路由（会话监视器调用，不依赖 key 窗口归属）

    /// 全局鼠标移动 → 更新本视图的窗口悬停高亮
    func externalHoverUpdate(globalPoint: CGPoint) {
        if ocr.mode == .active, let winFrame = window?.frame {
            let p = NSPoint(x: globalPoint.x - winFrame.origin.x, y: globalPoint.y - winFrame.origin.y)
            _ = ocrHandleMouseMoved(at: p)
            return
        }
        guard phase == .selecting, !windows.isEmpty else { return }
        let hit = WindowScanner.window(at: globalPoint, in: windows)
        if hit?.rect != hoveredWindow?.rect {
            hoveredWindow = hit
            needsDisplay = true
        }
    }

    /// 跨屏移出本屏幕时清空旧窗口悬停高亮，避免多屏同时残影
    func clearHoverWindow() {
        guard hoveredWindow != nil else { return }
        hoveredWindow = nil
        needsDisplay = true
    }

    /// Esc 语义：编辑文字时只关编辑器；选区阶段取消整场；标注阶段退出
    func escRequest() {
        if itemGesture != nil { cancelItemGesture(); return }
        switch phase {
        case .selecting:
            onCancel?()
        case .annotating:
            if ocr.isActiveOrLoading {
                if ocr.selectionRange != nil {
                    ocr.selectionRange = nil
                    needsDisplay = true
                } else {
                    exitOCRMode()
                }
            }
            else if translate.isActiveOrLoading { exitTranslateMode() }
            else if activeCalloutEditor != nil { finishCalloutEditor(committing: false) }
            else if activeTextEditor != nil { finishTextEditor(committing: false) }
            else { onCancel?() }
        }
    }

    // MARK: - 供协调器/工具栏调用

    func removeTop() { if engine.removeTop() != nil { changed() } }

    /// 方向键微调（仅在非文字编辑中生效）：有选中标注时微调该标注；无工具态且无选中时微调选区位置。
    private func nudgeByArrowKey(keyCode: UInt16, step: CGFloat) -> Bool {
        guard !isTextEditing, let sel = confirmedRect else { return false }
        let dx: CGFloat
        let dy: CGFloat
        switch keyCode {
        case 123: dx = -step; dy = 0
        case 124: dx = step; dy = 0
        case 125: dx = 0; dy = -step
        case 126: dx = 0; dy = step
        default: return false
        }
        if let idx = selectedIndex, engine.items.indices.contains(idx),
           engine.items[idx].id == selectedID {
            let orig = engine.items[idx]
            var updated = orig
            let dnx = dx / max(sel.width, 1)
            let dny = -dy / max(sel.height, 1)   // 视图 y 向上 → 归一化 y 向下
            Self.applyItemEdit(original: orig, handle: nil, dx: dnx, dy: dny, to: &updated)
            guard updated != orig else { return true }
            engine.perform(ReplaceAnnotationCommand(old: orig, new: updated))
            changed()
            return true
        }
        guard tool == nil else { return false }
        var newR = sel.offsetBy(dx: dx, dy: dy)
        newR.origin.x = max(bounds.minX, min(newR.origin.x, bounds.maxX - newR.width))
        newR.origin.y = max(bounds.minY, min(newR.origin.y, bounds.maxY - newR.height))
        guard newR != sel else { return true }
        let snapshot = engine.items
        confirmedRect = newR
        let mapped = Self.remapped(snapshot, from: sel, to: newR, snapScale: pixelSnapScale)
        if mapped.count == snapshot.count, !mapped.isEmpty {
            engine.perform(ReplaceAllItemsCommand(old: snapshot, new: mapped))
        }
        overlayDirty = true
        changed()
        onSelectionRectChanged?(newR)
        return true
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
    /// 是否已确认选区（F4-14：协调器据此在多屏间解析导出目标）
    var hasConfirmedSelection: Bool { confirmedRect != nil }

    /// 导出/失败诊断摘要（只在导出与失败时拼一次字符串，零常驻开销）
    var diagnosticSummary: String {
        let sel = confirmedRect.map {
            "\(Int($0.width))x\(Int($0.height))@\(Int($0.minX)),\(Int($0.minY))"
        } ?? "nil"
        let phaseText = phase == .selecting ? "selecting" : "annotating"
        return "displayID=\(frozenFrame.displayID) 视图=\(Int(bounds.width))x\(Int(bounds.height)) "
            + "冻结帧=\(frozenFrame.image.width)x\(frozenFrame.image.height)px "
            + "confirmed=\(sel) phase=\(phaseText)"
    }

    func exportSnapshot() -> ExportSnapshot? {
        commitWidthEdit()
        // F4-9：未提交的注释随导出落库（工具栏保存不经过画布点击）；F4-11：静默选中，不弹 HUD
        // F-2：行内文字编辑器一并提交——工具栏是独立子窗口，点击保存不经过本视图的
        // mouseDown（那里只兜住了画布内点击的提交），编辑器开着直接点 💾/复制/贴图
        // 时未落库的文字标注会被 exportSnapshot 漏掉（用户报告"保存后文字标注丢失"根因）。
        finishTextEditor(committing: true, announceSelection: false)
        finishCalloutEditor(committing: true, announceSelection: false)
        guard let sel = confirmedRect else { return nil }
        // BUG-2g：出屏/跨屏拖拽时 sel 可能越出本屏冻结帧（实测 pixel=(3930,-638)），
        // 导出路径复用 cropImage 的 intersection 钳制，避免 cropping 越界产生静默失败
        if let base = cropImage(for: sel), let pixel = cachedCropPixel {
            return ExportSnapshot(
                base: base,
                pixelRectInFrame: pixel,
                annotations: engine.items,
                selectionPointWidth: sel.width,
                geometry: frozenFrame.geometry,
                displayID: frozenFrame.displayID
            )
        }
        // F4-14：选区整块落在冻结帧之外（单击整窗捕获到本屏外的窗口、全屏窗口边框越界）
        // 时不再返回 nil——旧行为=静默不写剪贴板，用户粘贴到的还是上一张。
        // 兜底退回本屏整帧；标注坐标是相对选区的，换成整帧后位置不再成立，故一并放弃，
        // 并在日志里写明（宁可多截一圈，也绝不把「这一张」丢掉）。
        // 兜底退回本屏整帧；同步清空旧局部像素缓存避免 OCR/预览误用过时裁剪框
        cachedCropPixel = nil
        Logger.warning("截图导出：选区裁剪越界（sel=\(Int(sel.width))x\(Int(sel.height))@\(Int(sel.minX)),\(Int(sel.minY))，冻结帧=\(frozenFrame.image.width)x\(frozenFrame.image.height)px）→ 退回本屏整帧，本次标注不参与合成", module: "Screenshot")
        return ExportSnapshot(
            base: frozenFrame.image,
            pixelRectInFrame: CGRect(x: 0, y: 0,
                                     width: frozenFrame.image.width,
                                     height: frozenFrame.image.height),
            annotations: [],
            selectionPointWidth: bounds.width,
            geometry: frozenFrame.geometry,
            displayID: frozenFrame.displayID
        )
    }

    // MARK: - 绘制

    override public func draw(_ dirtyRect: NSRect) {
        // 首帧 display 时 layer 才真正存在：在此补同步渲染倍率（外接屏模糊根因）
        syncLayerContentsScale()
        // 1. 冻结帧铺底
        backgroundImage.draw(in: bounds, from: .zero, operation: .copy, fraction: 1)
        // 2. 遮罩
        NSColor.black.withAlphaComponent(phase == .selecting ? 0.30 : 0.22).setFill()
        bounds.fill()

        if phase == .selecting {
            if let sel = selectionRect, anchorPoint != nil {
                drawUndimmed(sel)
                drawBorderAndHandles(sel, showSize: true)
                if let drag = dragPoint {
                    drawMagnifier(around: drag, selectionRect: sel)
                }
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
            drawCalloutTailPreview(in: sel)   // 方案④：统一绘制液态玻璃框体+尾巴+红点（编辑层透明无接缝）
            if let idx = selectedIndex { drawSelectionUI(forItemAt: idx) }
            if tool == .eraser { drawEraserFeedback() }
            drawOCROverlay(in: sel)
            drawTranslateOverlay(in: sel)
        }
    }

    override public func menu(for event: NSEvent) -> NSMenu? {
        let p = convert(event.locationInWindow, from: nil)
        if let menu = ocrContextMenu(at: p) {
            return menu
        }
        if let menu = translateContextMenu(at: p) {
            return menu
        }
        return super.menu(for: event)
    }

    /// 选区拖拽阶段局部放大镜（纯事件驱动绘制，最近邻 4x 放大辅助 1px 对齐）
    private func drawMagnifier(around pt: NSPoint, selectionRect sel: NSRect) {
        guard bounds.width > 0, bounds.height > 0 else { return }
        let magSize: CGFloat = 104
        let sampleViewSize: CGFloat = 26   // 4x 放大
        let sampleRectView = NSRect(x: pt.x - sampleViewSize / 2,
                                    y: pt.y - sampleViewSize / 2,
                                    width: sampleViewSize,
                                    height: sampleViewSize)
        var pixel = CoordinateMapper.pixelRect(
            fromViewRect: sampleRectView,
            viewSize: bounds.size,
            imageSize: CGSize(width: frozenFrame.image.width, height: frozenFrame.image.height))
        pixel = pixel.intersection(CGRect(x: 0, y: 0,
                                          width: frozenFrame.image.width,
                                          height: frozenFrame.image.height))
        guard !pixel.isNull, pixel.width >= 1, pixel.height >= 1,
              let patch = frozenFrame.image.cropping(to: pixel),
              let ctx = NSGraphicsContext.current?.cgContext else { return }

        // 自动避让屏幕边界，默认置于光标右下方
        var origin = NSPoint(x: pt.x + 20, y: pt.y - magSize - 20)
        if origin.x + magSize > bounds.maxX - 8 { origin.x = pt.x - magSize - 20 }
        if origin.y < bounds.minY + 8 { origin.y = pt.y + 20 }
        origin.x = max(bounds.minX + 8, min(origin.x, bounds.maxX - magSize - 8))
        origin.y = max(bounds.minY + 8, min(origin.y, bounds.maxY - magSize - 8))
        let box = NSRect(origin: origin, size: NSSize(width: magSize, height: magSize))

        ctx.saveGState()
        let clipPath = CGPath(roundedRect: box, cornerWidth: 12, cornerHeight: 12, transform: nil)
        ctx.addPath(clipPath)
        ctx.clip()
        ctx.interpolationQuality = .none
        ctx.draw(patch, in: box)
        // 中心十字准星
        ctx.setStrokeColor(NSColor.systemBlue.withAlphaComponent(0.9).cgColor)
        ctx.setLineWidth(1)
        ctx.move(to: CGPoint(x: box.midX, y: box.minY))
        ctx.addLine(to: CGPoint(x: box.midX, y: box.maxY))
        ctx.move(to: CGPoint(x: box.minX, y: box.midY))
        ctx.addLine(to: CGPoint(x: box.maxX, y: box.midY))
        ctx.strokePath()
        ctx.restoreGState()

        let border = NSBezierPath(roundedRect: box, xRadius: 12, yRadius: 12)
        NSColor.black.withAlphaComponent(0.45).setStroke()
        border.lineWidth = 2.5
        border.stroke()
        NSColor.white.withAlphaComponent(0.92).setStroke()
        border.lineWidth = 1
        border.stroke()

        // 坐标小胶囊
        let pxX = Int(max(0, min(pt.x, bounds.width)) * frozenFrame.actualScale(viewSize: bounds.size))
        let pxY = Int(max(0, bounds.height - min(pt.y, bounds.height)) * frozenFrame.actualScale(viewSize: bounds.size))
        let coordText = "(\(pxX), \(pxY))"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .medium),
            .foregroundColor: NSColor.white,
        ]
        let tSize = coordText.size(withAttributes: attrs)
        let pillRect = NSRect(x: box.midX - tSize.width / 2 - 5, y: box.minY + 4,
                              width: tSize.width + 10, height: tSize.height + 3)
        let pillPath = NSBezierPath(roundedRect: pillRect, xRadius: 5, yRadius: 5)
        NSColor(srgbRed: 0.086, green: 0.086, blue: 0.114, alpha: 0.78).setFill()
        pillPath.fill()
        NSColor.white.withAlphaComponent(0.18).setStroke()
        pillPath.lineWidth = 0.8
        pillPath.stroke()
        coordText.draw(at: NSPoint(x: pillRect.minX + 5, y: pillRect.minY + 1.5), withAttributes: attrs)
    }

    /// 注释编辑中的液态玻璃框体+尾巴+锚点实时预览（方案④迷你圆头尾）。
    /// 与导出渲染共用 `AnnotationRenderer.drawCalloutBubble`，编辑器层本身透明，彻底消除
    /// 框体与尾巴交界处接缝暗块，并保证所见即所得。
    private func drawCalloutTailPreview(in sel: NSRect) {
        guard let ed = activeCalloutEditor, let anchorN = pendingCalloutAnchor,
              let ctx = NSGraphicsContext.current?.cgContext else { return }
        ensureGlassBackdropIfNeeded()
        let fontSize = CalloutLayout.fontSize(strokeWidth: ed.baseDriveWidth)
        let anchorView = viewPoint(fromNormalized: anchorN)
        let boxRect = ed.frame

        let glassBackdrop: CGImage?
        let backdropRect: CGRect
        if let crop = cropImage(for: sel), let pixel = cachedCropPixel,
           let blur = mosaicCache[.blur],
           blur.width == crop.width, blur.height == crop.height {
            glassBackdrop = blur
            backdropRect = pixelExactRect(for: pixel)
        } else {
            glassBackdrop = nil
            backdropRect = .zero
        }

        ctx.saveGState()
        ctx.clip(to: sel)
        AnnotationRenderer.drawCalloutBubble(
            in: ctx,
            box: boxRect,
            anchor: anchorView,
            scale: 1.0,
            glassBackdrop: glassBackdrop,
            backdropRect: backdropRect
        )
        ctx.restoreGState()

        // 锚点红点（色板色 + 白描边；尺寸封顶约一个句号，不随字号狂涨）
        let dotR = CalloutLayout.dotRadius(fontSize: fontSize)
        let dot = NSBezierPath(ovalIn: NSRect(x: anchorView.x - dotR, y: anchorView.y - dotR,
                                              width: dotR * 2, height: dotR * 2))
        let dotColorIdx = editingCalloutColorIndex ?? colorIndex
        NSColor(cgColor: Palette.cgColor(dotColorIdx))?.setFill()
        dot.fill()
        NSColor.white.withAlphaComponent(0.95).setStroke()
        dot.lineWidth = 1.2
        dot.stroke()
    }

    /// 裁剪底图（缓存；预览与导出共用同一 cropping 结果；几何扩展亦复用）
    @discardableResult
    func cropImage(for sel: NSRect) -> CGImage? {
        var pixel = CoordinateMapper.pixelRect(
            fromViewRect: sel, viewSize: bounds.size,
            imageSize: CGSize(width: frozenFrame.image.width, height: frozenFrame.image.height))
        // 钳制到图像范围：跨屏拖拽/悬停时 sel 可能越出本屏冻结帧
        // （实测 pixel=(3930,-638) 越界，cropping 返回填充垃圾图 = 画面模糊）
        pixel = pixel.intersection(CGRect(x: 0, y: 0, width: frozenFrame.image.width,
                                          height: frozenFrame.image.height))
        guard !pixel.isNull, pixel.width >= 1, pixel.height >= 1 else { return nil }
        if pixel != cachedCropPixel {
            cachedCropImage = frozenFrame.image.cropping(to: pixel)
            cachedCropPixel = pixel
        }
        return cachedCropImage
    }

    /// 裁剪图的像素精确目标矩形：由取整后的像素矩形反解回点空间，
    /// 保证「N 像素 → N×scale 像素」严格 1:1，无每帧重采样（框选画面模糊/游动根因）。
    func pixelExactRect(for pixel: CGRect) -> NSRect {
        let sx = CGFloat(frozenFrame.image.width) / max(bounds.width, 1)
        let sy = CGFloat(frozenFrame.image.height) / max(bounds.height, 1)
        return NSRect(x: CGFloat(pixel.minX) / sx,
                      y: bounds.height - CGFloat(pixel.maxY) / sy,
                      width: CGFloat(pixel.width) / sx,
                      height: CGFloat(pixel.height) / sy)
    }

    /// 选区内"去遮罩"：像素精确 1:1 绘制（不进 NSImage 双线性重采样）
    private func drawUndimmed(_ sel: NSRect) {
        guard let sub = cropImage(for: sel), let pixel = cachedCropPixel,
              let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.interpolationQuality = .none
        ctx.draw(sub, in: pixelExactRect(for: pixel))
    }

    /// 按需生成当前马赛克样式的底图
    func ensureMosaicBaseIfNeeded() {
        guard let sel = confirmedRect, let crop = cropImage(for: sel) else { return }
        ensureMosaicStyleIfNeeded(mosaicStyle, crop: crop)
    }

    /// 引用气泡激活或存在时按需预热毛玻璃折射底图（与工具栏一致质感）
    func ensureGlassBackdropIfNeeded() {
        guard let sel = confirmedRect, let crop = cropImage(for: sel) else { return }
        ensureMosaicStyleIfNeeded(.blur, crop: crop)
    }

    func ensureMosaicStyleIfNeeded(_ style: MosaicStyle, crop: CGImage) {
        if let existing = mosaicCache[style],
           existing.width == crop.width, existing.height == crop.height {
            return
        }
        let targetSize = CGSize(width: crop.width, height: crop.height)
        Task.detached(priority: .userInitiated) { [weak self] in
            let generated = AnnotationRenderer.styledMosaic(crop, style: style)
            await MainActor.run { [weak self] in
                guard let self,
                      let currentSel = self.confirmedRect,
                      let currentCrop = self.cropImage(for: currentSel),
                      CGSize(width: currentCrop.width, height: currentCrop.height) == targetSize,
                      let generated else { return }
                self.mosaicCache[style] = generated
            }
        }
    }

    /// 标注阶段整图预览：
    /// - 已提交标注 `engine.items` 缓存为一张静态合成图 `cachedComposed`（仅在标注栈或底图变化时重算）；
    /// - 非橡皮擦临时笔画直接在屏幕视图上下文矢量叠加绘制（复用 `AnnotationRenderer.drawAnnotations`，
    ///   零大尺寸位图分配，消除 4K/5K 拖拽掉帧）。
    private func drawComposedPreview(_ sel: NSRect) {
        guard let crop = cropImage(for: sel), let pixel = cachedCropPixel else { return }
        let validMosaics = mosaicCache.filter {
            $0.value.width == crop.width && $0.value.height == crop.height
        }
        let fallbackMosaic = validMosaics[mosaicStyle] ?? validMosaics.values.first
        let mosaicKeySig = validMosaics.keys.map(\.rawValue).sorted().map(String.init).joined(separator: ",")
        let temp = temporaryAnnotations()

        // 橡皮擦实时笔画必须与历史标注同走 destinationOut 两通道合成
        if temp.contains(where: { $0.kind == .eraser }) {
            let items = engine.items + temp
            let sig = Self.identitySignature(items)
                + "|mosaics:\(mosaicKeySig)|crop:\(pixel.intHash)"
            if overlayDirty || cachedComposed?.sig != sig {
                let image = AnnotationRenderer.composite(base: crop,
                                                         annotations: items,
                                                         selectionPointWidth: sel.width,
                                                         mosaicImage: fallbackMosaic,
                                                         mosaicImages: validMosaics)
                cachedComposed = (sig, image)
                overlayDirty = false
            }
            if let image = cachedComposed?.image,
               let ctx = NSGraphicsContext.current?.cgContext {
                ctx.interpolationQuality = .none
                ctx.draw(image, in: pixelExactRect(for: pixel))
            }
            return
        }

        // 静态已提交层缓存：拖动画新箭头/框/圆/马赛克时此处直接命中缓存，零重新合成
        // 原位再编辑文字或气泡时隐去底层旧标注，杜绝与半透明编辑器重影
        let hiddenEditID = editingTextID ?? editingCalloutID
        let committedItems = hiddenEditID.map { id in
            engine.items.filter { $0.id != id }
        } ?? engine.items
        if committedItems.contains(where: { $0.kind == .callout }) {
            ensureGlassBackdropIfNeeded()
        }
        let committedSig = Self.identitySignature(committedItems)
            + "|mosaics:\(mosaicKeySig)|crop:\(pixel.intHash)"
        if overlayDirty || cachedComposed?.sig != committedSig {
            let image = AnnotationRenderer.composite(base: crop,
                                                     annotations: committedItems,
                                                     selectionPointWidth: sel.width,
                                                     mosaicImage: fallbackMosaic,
                                                     mosaicImages: validMosaics)
            cachedComposed = (committedSig, image)
            overlayDirty = false
        }
        let destRect = pixelExactRect(for: pixel)
        if let image = cachedComposed?.image,
           let ctx = NSGraphicsContext.current?.cgContext {
            ctx.interpolationQuality = .none
            ctx.draw(image, in: destRect)
            if !temp.isEmpty {
                ctx.saveGState()
                ctx.clip(to: destRect)
                // 视图上下文已含窗口 backingScale，pointToPixel 传 1.0 即与导出像素 1:1 对齐
                AnnotationRenderer.drawAnnotations(items: temp,
                                                 in: ctx,
                                                 canvasRect: destRect,
                                                 pointToPixel: 1.0,
                                                 mosaicImage: fallbackMosaic,
                                                 mosaicImages: validMosaics)
                ctx.restoreGState()
            }
        }
    }

    /// 标注身份签名：任何影响渲染的字段变化都会改变签名，触发重合成
    private static func identitySignature(_ items: [Annotation]) -> String {
        items.map { item -> String in
            let tail = item.points.last.map { "\(Int($0.x * 1000)),\(Int($0.y * 1000))" } ?? "-"
            return "\(item.id.uuidString.prefix(8))|\(item.kind)|\(item.colorIndex)|\(item.width)|\(item.mosaicStyle.rawValue)|\(item.points.count)|\(tail)|\(item.eraserRect ? "R" : "B")|\(item.text ?? "")|\(item.counterValue ?? -1)|\(item.arrowAsLine ? "L" : "A")|\(item.rectAsEllipse ? "E" : "R")|\(item.calloutBoxSize.map { "\(Int($0.width))x\(Int($0.height))" } ?? "-")"
        }.joined(separator: ";")
    }

    /// 按住绘制时滚动滚轮（触控板双指）实时调粗细/字号——事件驱动，无定时器
    override public func scrollWheel(with event: NSEvent) {
        guard phase == .annotating, !ocr.isActiveOrLoading, !translate.isActiveOrLoading else { super.scrollWheel(with: event); return }
        // 选中已有标注 → 滚轮直接调整它（用户主路径）
        if let idx = selectedIndex, engine.items.indices.contains(idx) {
            // 框选马赛克的 width 无视觉意义：滚轮跳过（防无感改动全局粗细）
            if engine.items[idx].kind == .mosaic, engine.items[idx].mosaicRect {
                super.scrollWheel(with: event); return
            }
            let d = event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 0.4 : 1.5)
            let cur = engine.items[idx].width
            let nv = min(24, max(2, cur - d))
            guard abs(nv - cur) > 0.01 else { return }
            strokeWidth = nv   // 会话级全局同步（2026-09-07 用户规格：调一次全部工具生效）
            // 快照只在手势首次事件记"调整前"状态（一次手势=一步撤销）；live 事件只更新值并重启防抖。
            // ⚠ 新交互开始时若残留的是**另一个条目**的上一交互快照，必须先收尾再记新快照——
            // 否则陈旧快照会顶替本次调整进撤销栈、本次调整完全不进撤销
            //（UIProbe「滑条一次拖动=一步撤销」实测回归，2026-09-20）。
            // 同条目则保留现有快照（防抖窗口内的连续调整 = 一步撤销，不跨手势污染）。
            if let e = widthEdit, e.index != idx { commitWidthEdit() }
            if widthEdit == nil { widthEdit = (idx, engine.items[idx]) }
            if engine.items[idx].kind == .callout {
                refitCalloutSelection(at: idx, width: nv)   // 注释=字号驱动，气泡自动重排
                scheduleCalloutResizeCommit()               // 防抖到期才落栈（0.45s 无新事件）
            } else {
                engine.mutateItem(at: idx) { $0.width = nv }
                scheduleCalloutResizeCommit()               // 其他标注同样防抖落栈
            }
            needsDisplay = true
            HUD.show("大小 \(Int(nv))")
            onStateChanged?()
            return
        }
        // 框选模式（马赛克/橡皮擦）无大小概念：拖拽中滚轮不调粗细（2026-09-07 用户规格）
        let rectMode = (tool == .mosaic && mosaicMode == .rect)
            || (tool == .eraser && eraserMode == .rect)
        let dragging = (gestureAnchor != nil || !mosaicStroke.isEmpty || !eraserStroke.isEmpty)
            && !rectMode
        guard dragging || (tool == .text && activeTextEditor != nil)
            || (tool == .callout && activeCalloutEditor != nil) else {
            super.scrollWheel(with: event); return
        }
        let d = event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 0.4 : 1.5)
        let nv = min(24, max(2, strokeWidth - d))
        guard abs(nv - strokeWidth) > 0.01 else { return }
        strokeWidth = nv
        applyStrokeWidthPreview(nv)   // 文字/注释编辑器实时跟字号（F4-12 与面板滑条同路径）
        HUD.show("大小 \(Int(nv))")
        needsDisplay = true
        onStateChanged?()
    }

    /// 滚轮/滑条调已提交注释字号 → 气泡按新字号自动重排（2026-08-29 用户规格；
    /// 2026-09-08 升级为红点中心化：生长轴以红点为心对称伸缩，越界降级单侧延伸）。
    /// （internal：UIProbe 门禁直测）
    func refitCalloutSelection(at idx: Int, width nv: CGFloat) {
        guard engine.items.indices.contains(idx) else { return }
        let item = engine.items[idx]
        // 同滚轮/滑条路径：残留另一条目的快照先收尾（BUG-2f 回归修复）
        if let e = widthEdit, e.index != idx { commitWidthEdit() }
        if widthEdit == nil { widthEdit = (idx, item) }   // 一次手势=一步撤销
        guard item.kind == .callout, item.points.count >= 2,
              let sel = confirmedRect, let text = item.text else {
            engine.mutateItem(at: idx) { $0.width = nv }
            return
        }
        let anchorV = viewPoint(fromNormalized: item.points[0])
        let side = derivedCalloutSide(of: item)
        let localSel = NSRect(x: 0, y: 0, width: sel.width, height: sel.height)
        let anchorLocal = CGPoint(x: anchorV.x - sel.minX, y: sel.height - (anchorV.y - sel.minY))
        let fs = CalloutLayout.fontSize(strokeWidth: nv)
        let size = CalloutLayout.boxSize(
            text: text, fontSize: fs,
            maxWidth: CalloutLayout.availableWidth(for: side, anchorView: anchorV,
                                                   selectionBounds: sel))
        let originLocal = CalloutLayout.dotCenteredOrigin(size: size, side: side,
                                                          anchorView: anchorLocal,
                                                          selectionBounds: localSel)
        let originView = CGPoint(x: originLocal.x + sel.minX,
                                 y: sel.minY + sel.height - originLocal.y - size.height)
        // points[1] 契约 = 框视觉左上角（归一化 y 向下）：视图左下 origin + 高度 = 左上
        let topLeftView = CGPoint(x: originView.x, y: originView.y + size.height)
        var newAnn = item
        newAnn.width = nv
        newAnn.points = [item.points[0], normalized(topLeftView)]
        newAnn.calloutBoxSize = size
        engine.mutateItem(at: idx) { $0 = newAnn }
    }

    /// 滚轮连滚结束（0.45s 无新事件）才把 widthEdit 落成一条 Replace——一次滚动=一步撤销
    private func scheduleCalloutResizeCommit() {
        calloutResizeTimer?.invalidate()
        calloutResizeTimer = Timer.scheduledTimer(withTimeInterval: 0.45, repeats: false) { [weak self] _ in
            guard let self, self.window != nil else { return }
            self.commitWidthEdit()
        }
    }

    private func temporaryAnnotations() -> [Annotation] {
        guard let a = gestureAnchor, let c = gestureCurrent, let t = tool else { return [] }
        switch t {
        case .arrow:
            return [Annotation(kind: .arrow, points: [a, c], colorIndex: colorIndex, width: strokeWidth,
                               arrowAsLine: arrowAsLine)]
        case .rectangle:
            return [Annotation(kind: .rectangle, points: [a, c], colorIndex: colorIndex, width: strokeWidth,
                               rectAsEllipse: rectAsEllipse)]
        case .mosaic:
            if mosaicMode == .rect {
                return [Annotation(kind: .mosaic, points: [a, c], colorIndex: colorIndex,
                                   width: strokeWidth, mosaicRect: true, mosaicStyle: mosaicStyle)]
            }
            return mosaicStroke.count >= 2
                ? [Annotation(kind: .mosaic, points: mosaicStroke, colorIndex: colorIndex,
                              width: strokeWidth, mosaicStyle: mosaicStyle)]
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
        case .text, .counter, .callout:
            return []
        }
    }

    // MARK: - 选区几何（手势实现在 SelectionGeometry.swift 扩展）

    /// 光标悬停反馈：调整热区 / 无工具态可移动暗示
    override public func cursorUpdate(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if ocrHandleMouseMoved(at: p) { return }
        if translateHandleMouseMoved(at: p) { return }
        if updateSelectionCursor(at: p) { return }
        super.cursorUpdate(with: event)
    }

    private func drawBorderAndHandles(_ sel: NSRect, showSize: Bool) {
        let accent = NSColor(srgbRed: 0.04, green: 0.52, blue: 1.00, alpha: 1)
        accent.setStroke()
        let border = NSBezierPath(rect: sel.insetBy(dx: 1, dy: 1))
        border.lineWidth = 2
        border.stroke()
        for corner in Self.handlePoints(for: sel) {
            let hp = NSBezierPath(roundedRect: corner, xRadius: 2, yRadius: 2)
            NSColor.white.setFill()
            hp.fill()
            accent.setStroke()
            hp.stroke()
        }
        if showSize {
            drawGlassSizePill(for: sel)
        }
    }

    /// 深空液态胶囊尺寸徽章（选区与框选橡皮擦共用）
    func drawGlassSizePill(for rect: NSRect) {
        let label = "\(Int(rect.width)) × \(Int(rect.height))"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold),
            .foregroundColor: NSColor.white,
        ]
        let textSize = label.size(withAttributes: attrs)
        let padX: CGFloat = 8, padY: CGFloat = 3.5
        let pillW = textSize.width + padX * 2
        let pillH = textSize.height + padY * 2
        var origin = NSPoint(x: rect.minX, y: rect.maxY + 6)
        if origin.y + pillH > bounds.maxY - 4 { origin.y = rect.minY - pillH - 6 }
        if origin.y < bounds.minY + 4 { origin.y = rect.minY + 6 }
        origin.x = max(bounds.minX + 4, min(origin.x, bounds.maxX - pillW - 4))
        let pillRect = NSRect(origin: origin, size: NSSize(width: pillW, height: pillH))
        let pillPath = NSBezierPath(roundedRect: pillRect, xRadius: 7, yRadius: 7)
        NSColor(srgbRed: 0.086, green: 0.086, blue: 0.114, alpha: 0.78).setFill()
        pillPath.fill()
        NSColor.white.withAlphaComponent(0.18).setStroke()
        pillPath.lineWidth = 0.9
        pillPath.stroke()
        label.draw(at: NSPoint(x: pillRect.minX + padX, y: pillRect.minY + padY), withAttributes: attrs)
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
        // 擦除即失效（2026-09-03）：若当前选中的元素被本笔擦到，立即取消选中
        // （虚线框随之消失）；撤销本笔后元素自动恢复可选（判定为纯函数，无状态残留）。
        if let i = selectedIndex, engine.items.indices.contains(i), isErasedByLaterStroke(i) {
            selectedIndex = nil
            selectionAutoSelected = false
            HUD.show("已擦除：被擦到的标注不再可选中（⌘Z 可撤销擦除）")
        }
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
            if item.rectAsEllipse {
                // F4-12 椭圆环判定：内外两个相似椭圆夹出边缘带（与矩形 ±rx/±ry 容差同语义）；
                // 仅边缘可选、内部穿透落笔（与矩形 onEdge && !inBox 同交互）
                let cx = (a.x + b.x) / 2, cy = (a.y + b.y) / 2
                let rx0 = abs(b.x - a.x) / 2, ry0 = abs(b.y - a.y) / 2
                guard rx0 > 1e-6, ry0 > 1e-6 else { return false }
                let rt = max(rx, ry)
                func sq(_ d: CGFloat, _ radius: CGFloat) -> CGFloat {
                    let t = d / max(radius, 1e-6)
                    return t * t
                }
                let vOut = sq(point.x - cx, rx0 + rt) + sq(point.y - cy, ry0 + rt)
                let vIn = sq(point.x - cx, max(rx0 - rt, 1e-6)) + sq(point.y - cy, max(ry0 - rt, 1e-6))
                return vOut <= 1 && vIn >= 1
            }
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
        let countBefore = engine.items.count   // F4-11：判定本笔是否真实落库（过小笔画不入库不选中）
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
                                                           colorIndex: colorIndex, width: strokeWidth,
                                                           arrowAsLine: arrowAsLine)))
        case .rectangle where abs(c.x - a.x) > 0.003 || abs(c.y - a.y) > 0.003:
            engine.perform(AddAnnotationCommand(Annotation(kind: .rectangle, points: [a, c],
                                                           colorIndex: colorIndex, width: strokeWidth,
                                                           rectAsEllipse: rectAsEllipse)))
        case .mosaic where mosaicMode == .rect &&
                (abs(c.x - a.x) > 0.003 || abs(c.y - a.y) > 0.003):
            engine.perform(AddAnnotationCommand(Annotation(kind: .mosaic, points: [a, c],
                                                           colorIndex: colorIndex,
                                                           width: strokeWidth,
                                                           mosaicRect: true,
                                                           mosaicStyle: mosaicStyle)))
        case .mosaic where mosaicStroke.count >= 2:
            engine.perform(AddAnnotationCommand(Annotation(kind: .mosaic, points: mosaicStroke,
                                                           colorIndex: colorIndex,
                                                           width: strokeWidth,
                                                           mosaicStyle: mosaicStyle)))
        default:
            break
        }
        // F4-11「画完即选中」：本笔确实落库才自动选中（画笔马赛克/橡皮擦不可选，helper 内部跳过）
        if engine.items.count > countBefore { autoSelectJustDrawn() }
        changed()
    }

    // MARK: - 画完即选中（F4-11）

    /// 收笔/提交后自动选中新标注：滚轮调粗细字号、拖动微调、⌫ 删除立即可用，
    /// 省掉「画完必须再点一下才能调整」的断点。
    /// 只选可选中类型（箭头/矩形/框选马赛克/文字/数字/注释）；
    /// 画笔马赛克与橡皮擦「擦除即事实」不可选，维持原语义。
    func autoSelectJustDrawn(announce: Bool = true) {
        guard let last = engine.items.last, isSelectable(last) else { return }
        selectedIndex = engine.items.count - 1
        selectedID = last.id
        selectionAutoSelected = true
        window?.makeFirstResponder(self)   // ⌫/Esc 快捷键立即路由到视图
        if announce { HUD.show("已画好并选中：滚轮调大小 · 拖动移动 · ⌫删除") }
    }

    /// 删除选中项；无选中则删除最顶层。keyDown 与协调器监视器双路复用（F4-12 优化#3）。
    /// 删除按 id 校验：下标会因删除/撤销位移，stale 下标会删错对象——
    /// id 不匹配（选中已失效）时清选中并返回，不落入「删最顶层」分支误删别的标注。
    @discardableResult
    func deleteSelectedOrTop() -> Bool {
        if let idx = selectedIndex, engine.items.indices.contains(idx) {
            guard engine.items[idx].id == selectedID else {
                selectedIndex = nil   // 选中已失效：先清选中，本次 ⌫ 不动作
                return false
            }
            engine.perform(RemoveAnnotationCommand(engine.items[idx]))
            selectedIndex = nil
            selectionAutoSelected = false
            HUD.show("已删除该标注（⌘Z 可撤销）")
            changed()
            return true
        }
        if engine.removeTop() != nil {
            HUD.show("已删除最后一个标注（可先点击选中目标）")
            changed()
            return true
        }
        return false
    }

    /// 撤销/重做后清理失效选中（下标位移或被删项 id 不再匹配则清，防误操作别的标注）；
    /// 擦除即失效（2026-09-03）：选中项被（重做回来的）橡皮擦擦到时同样取消选中
    func clearSelectionIfInvalidated() {
        if let i = selectedIndex {
            let idMatches = engine.items.indices.contains(i) && engine.items[i].id == selectedID
            if !idMatches || isErasedByLaterStroke(i) {
                selectedIndex = nil
                selectionAutoSelected = false
            }
        }
    }

    // MARK: - F4-12 二级选项面板 → 视图（作用目标判定见方案 §4.4）

    /// 面板参数作用目标：有同类选中标注 → 调它（index 非 nil）；否则调工具默认。
    /// 选中按 id 双校验：下标会因删除/撤销位移，只查下标会把参数调到别的标注上。
    private func panelTarget(for k: ToolKind) -> (colorIndex: Int, width: CGFloat, index: Int?) {
        if let idx = selectedIndex, engine.items.indices.contains(idx),
           engine.items[idx].id == selectedID,
           engine.items[idx].kind == k {
            return (engine.items[idx].colorIndex, engine.items[idx].width, idx)
        }
        let d = toolDefaults[k] ?? ToolDefaults()
        return (d.colorIndex, strokeWidth, nil)   // 粗细=会话级全局，不按工具分槽
    }

    /// 面板展开瞬间的状态快照（ToolbarView 经协调器取用）
    func panelState(for k: ToolKind) -> ToolPanelState {
        let t = panelTarget(for: k)
        let selectedMosaicStyle = t.index.flatMap {
            engine.items[$0].kind == .mosaic ? engine.items[$0].mosaicStyle : nil
        } ?? mosaicStyle
        return ToolPanelState(colorIndex: t.colorIndex, width: t.width,
                              arrowLine: arrowAsLine, rectEllipse: rectAsEllipse,
                              mosaicRect: mosaicMode == .rect,
                              mosaicStyle: selectedMosaicStyle,
                              eraserRect: eraserMode == .rect)
    }

    /// 工具栏 refresh 的显示值：选中同类标注时显示它的值（滚轮调整后面板同步跟随）
    func panelDisplayValues() -> (colorIndex: Int, width: CGFloat) {
        guard let k = tool else { return (colorIndex, strokeWidth) }
        let t = panelTarget(for: k)
        return (t.colorIndex, t.width)
    }

    /// 颜色：同类选中 → 改它（Replace 落栈，一步撤销）；否则改该工具默认
    func panelSetColor(_ idx: Int) {
        guard let k = tool else { return }
        if let i = panelTarget(for: k).index {
            var item = engine.items[i]
            if activeCalloutEditor != nil, editingCalloutID == item.id {
                editingCalloutColorIndex = idx
                if let ed = activeCalloutEditor {
                    let c = CalloutLayout.textColor(paletteIndex: idx)
                    ed.textColor = c
                    ed.insertionPointColor = c
                }
            }
            if activeTextEditor != nil, editingTextID == item.id {
                editingTextColorIndex = idx
                if let tf = activeTextEditor {
                    let c = NSColor(cgColor: Palette.cgColor(idx)) ?? tf.textColor ?? .white
                    tf.textColor = c
                    tf.insertionPointColor = c
                }
            }
            guard item.colorIndex != idx else { return }
            item.colorIndex = idx
            engine.perform(ReplaceAnnotationCommand(old: engine.items[i], new: item))
            changed()
        } else {
            colorIndex = idx
            toolDefaults[k] = ToolDefaults(colorIndex: idx)
        }
        HUD.show("颜色：\(Palette.colors[max(0, min(idx, Palette.colors.count - 1))].name)")
    }

    /// 大小滑条：live=拖动中实时应用并重启防抖；非 live（松手/键盘）= 应用并立即落栈。
    /// 快照只在手势首次事件记"调整前"状态（BUG-2f：一次拖动=一步撤销，不再逐事件落栈）。
    /// 无同类选中时只改工具默认（不进撤销栈）。
    func panelSetWidth(_ v: CGFloat, live: Bool) {
        let nv = min(24, max(2, v))
        guard let k = tool else { return }
        if let i = panelTarget(for: k).index {
            // 首次事件记快照；残留**另一个条目**的快照时先收尾（理由同滚轮路径，BUG-2f 回归修复）
            if let e = widthEdit, e.index != i { commitWidthEdit() }
            if widthEdit == nil { widthEdit = (i, engine.items[i]) }
            if engine.items[i].kind == .callout {
                refitCalloutSelection(at: i, width: nv)   // 注释=字号驱动，气泡自动重排
            } else {
                engine.mutateItem(at: i) { $0.width = nv }
            }
            strokeWidth = nv   // 选中项调整同样记入会话全局（后续新画统一用这个值）
            overlayDirty = true
            needsDisplay = true
            if live {
                scheduleCalloutResizeCommit()   // 拖动中：重启 0.45s 防抖，到期统一收尾
            } else {
                calloutResizeTimer?.invalidate()   // 松手/键盘：取消防抖立即落栈
                commitWidthEdit()
            }
        } else {
            strokeWidth = nv
            applyStrokeWidthPreview(nv)   // 文字/注释编辑器开着时实时跟字号
        }
        HUD.show("大小 \(Int(nv))")
        onStateChanged?()
    }

    /// 滑条拖动收尾：有实际变化才落一条 Replace（一次拖动 = 一步撤销）。
    /// 快照按 id 校验：下标会因删除/撤销位移，stale 快照还原会污染别的标注。
    func commitWidthEdit() {
        calloutResizeTimer?.invalidate()
        calloutResizeTimer = nil
        guard let e = widthEdit else { return }
        widthEdit = nil
        guard engine.items.indices.contains(e.index),
              engine.items[e.index].id == e.original.id else { return }
        let final = engine.items[e.index]
        guard final != e.original else { return }
        engine.mutateItem(at: e.index) { $0 = e.original }
        engine.perform(ReplaceAnnotationCommand(old: e.original, new: final))
        changed()
    }

    /// 工具默认粗细变化时，打开中的文字/注释编辑器实时跟字号（与滚轮同路径，防双份实现漂移）
    func applyStrokeWidthPreview(_ nv: CGFloat) {
        if tool == .text, let ed = activeTextEditor {
            let nf = NSFont.systemFont(ofSize: max(9, nv * 3.6), weight: .semibold)   // 与渲染公式同源
            ed.font = nf
            ed.typingAttributes = [.font: nf, .foregroundColor: ed.textColor ?? .white]
            autoFitTextEditor()   // 字号变了：宽度/高度一并自适应（top 锚定，与框体生长同路）
        }
        if tool == .callout, let ed = activeCalloutEditor {
            ed.baseDriveWidth = nv
            ed.font = .systemFont(ofSize: CalloutLayout.fontSize(strokeWidth: nv), weight: .semibold)
            ed.typingAttributes = [.font: ed.font!, .foregroundColor: ed.textColor ?? .white]
            autoFitCalloutEditor()
        }
    }

    /// 形态/模式切换（只影响后续新画；HUD 反馈即文档）
    func panelSetArrowLine(_ line: Bool) {
        arrowAsLine = line
        HUD.show(line ? "直线：拖拽绘制（⇧ 锁水平/垂直）" : "箭头：拖拽绘制指向箭头")
    }
    func panelSetRectEllipse(_ ellipse: Bool) {
        rectAsEllipse = ellipse
        HUD.show(ellipse ? "圆形：拖拽绘制（⇧ 正圆）" : "方框：拖拽绘制")
    }
    func panelSetMosaic(rect: Bool) {
        mosaicMode = rect ? .rect : .brush
        ensureMosaicBaseIfNeeded()
        overlayDirty = true
        needsDisplay = true
        HUD.show(rect ? "马赛克 · 方框遮盖" : "马赛克 · 画笔涂抹")
        onStateChanged?()
    }
    func panelSetMosaicStyle(_ style: MosaicStyle) {
        mosaicStyle = style
        ensureMosaicBaseIfNeeded()
        if let i = panelTarget(for: .mosaic).index {
            var item = engine.items[i]
            if item.mosaicStyle != style {
                item.mosaicStyle = style
                engine.perform(ReplaceAnnotationCommand(old: engine.items[i], new: item))
            }
        }
        changed()
    }
    func panelSetEraser(rect: Bool) {
        eraserMode = rect ? .rect : .brush
        HUD.show(rect ? "橡皮擦 · 框选擦除" : "橡皮擦 · 画笔擦除")
        onStateChanged?()
    }

    /// internal：SelectionEditor 扩展共用
    func changed() {
        overlayDirty = true
        needsDisplay = true
        onStateChanged?()
    }

    private func notifyChanged() { onStateChanged?() }

}

private extension NSRect {
    var intHash: Int {
        Int(origin.x) &* 31 &+ Int(origin.y) &* 17 &+ Int(size.width) &+ Int(size.height)
    }
}
