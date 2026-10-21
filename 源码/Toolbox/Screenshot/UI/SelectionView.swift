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

    /// 当前激活的标注工具。nil = 无工具态（默认）：拖空白移动选区、点元素选中编辑。
    /// （2026-08-24 用户裁定：默认不选任何工具；再次点击同一工具即取消）
    var tool: ToolKind? = nil { didSet { notifyChanged() } }
    var colorIndex = 0 {
        didSet {
            // F4-9 反馈②：注释编辑中的文字颜色跟色板实时联动
            if let ed = activeCalloutEditor {
                let c = CalloutLayout.textColor(paletteIndex: colorIndex)
                ed.textColor = c
                ed.insertionPointColor = c
            }
            // F4-12：文字编辑器同样跟面板颜色实时联动
            if let tf = activeTextEditor {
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
    private func notifyInlineEditing() {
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
    var mosaicBase: CGImage? { didSet { overlayDirty = true } }

    // 行内文字编辑（2026-09-07 重做）：复用引用标注编辑器本体 CalloutEditorView（单行模式）。
    // 旧实现 NSTextField 隔着窗口共享 field editor，IME 组字期间通知链路不可靠，
    // 输入中框体不扩展（用户多轮实测）；NSTextView 自己就是编辑器，didChangeText
    // 组字中实时到达——文字与引用标注从此共用同一条输入→自适应代码路径。
    private var activeTextEditor: CalloutEditorView?

    // 注释气泡行内编辑（F4-9）：多行 NSTextView，自带深色圆角底=框体所见即所得
    private var activeCalloutEditor: CalloutEditorView?
    private var pendingCalloutAnchor: CGPoint?      // 放置中：归一化锚点
    private var pendingCalloutSide: CalloutLayout.Side = .right   // 放置瞬间选边一次定死
    private var editingCalloutIndex: Int?           // 编辑已有注释时记录（视觉用；提交按 editingCalloutID 定位）
    private var editingCalloutID: UUID?             // 编辑中注释的身份：提交/删除按 id 定位（stale 下标会覆盖别的标注）
    private var calloutResizeTimer: Timer?          // 滚轮调字号后延迟落撤销栈（一次滚动=一步撤销）
    private var itemPressPoint: NSPoint?            // 选中起手点：位移判别「点击=编辑 / 拖动=移动」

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
    // F-8（2026-09-16）：NSImage 尺寸必须声明为**点尺寸**（像素 ÷ 实际比例），
    // 让系统把冻结帧当作 2x 表现绘制到点 bounds → 1:1 像素映射、无重采样。
    // 原来直接用像素尺寸，AppKit 视其为 1x 图再缩放进 bounds，2x 屏上发虚。
    private lazy var backgroundImage: NSImage = {
        let scale = frozenFrame.actualScale(viewSize: bounds.size)
        return NSImage(cgImage: frozenFrame.image,
                size: NSSize(width: CGFloat(frozenFrame.image.width) / scale,
                             height: CGFloat(frozenFrame.image.height) / scale))
    }()
    private var cachedCropPixel: CGRect?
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
                if selectedIndex != nil { selectedIndex = nil; selectionAutoSelected = false }   // 顺手取消选中，不拦截移动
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
                selectedIndex = nil; needsDisplay = true; return
            }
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
        guard phase == .selecting, !windows.isEmpty else { return }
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
            let p = convert(event.locationInWindow, from: nil)
            // 选区几何手势收笔（无位移时静默清理，不污染撤销栈）
            if selectionMouseUp() { needsDisplay = true; return }
            if itemGesture != nil {
                // F4-9：注释元素「原地点击（<4px）= 编辑文字」，拖动 = 移动
                if let idx = itemGesture?.index, engine.items.indices.contains(idx),
                   engine.items[idx].kind == .callout,
                   let press = itemPressPoint, hypot(p.x - press.x, p.y - press.y) < 4 {
                    cancelItemGesture()
                    itemPressPoint = nil
                    beginCalloutEdit(index: idx)
                    needsDisplay = true
                    return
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
            if activeCalloutEditor != nil { finishCalloutEditor(committing: false) }
            else if activeTextEditor != nil { finishTextEditor(committing: false) }
            else { onCancel?() }
        }
    }

    // MARK: - 供协调器/工具栏调用

    func removeTop() { if engine.removeTop() != nil { changed() } }

    /// 在归一化锚点处弹出内嵌文字输入框（2026-09-07 重做：复用引用标注编辑器本体）。
    /// CalloutEditorView(单行模式)：键入/组字走自身 didChangeText → autoFitTextEditor，
    /// 与引用标注同一条代码路径，IME 组字中框体实时扩展（field editor 方案的顽疾根治）。
    private func beginInlineTextEditor(at n: CGPoint) {
        finishTextEditor(committing: true)   // 若已有编辑器先提交
        finishCalloutEditor(committing: true)
        let vp = viewPoint(fromNormalized: n)
        let width = min(280, bounds.width - vp.x - 10)
        guard width > 60 else { return }
        let fontSize = max(9, strokeWidth * 3.6)   // 与渲染公式同源（优化#1 字体统一）
        let font = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
        let textColor = NSColor(cgColor: Palette.cgColor(colorIndex)) ?? .white
        let ed = CalloutEditorView(frame: NSRect(x: vp.x, y: max(bounds.minY + 6, vp.y - 30),
                                                 width: width, height: 28))
        ed.singleLineMode = true             // 文字标注=单行（渲染器按单行 CTLine 绘制）
        ed.font = font
        ed.textColor = textColor
        ed.insertionPointColor = textColor
        ed.isRichText = false
        ed.drawsBackground = false           // 无底框：所见即所得，字号缩放无框体违和
        ed.typingAttributes = [.font: font, .foregroundColor: textColor]
        ed.textContainerInset = NSSize(width: 2, height: 2)
        ed.textContainer?.lineFragmentPadding = 0
        ed.onCommit = { [weak self] in self?.finishTextEditor(committing: true) }
        ed.onCancel = { [weak self] in self?.finishTextEditor(committing: false) }
        ed.onTextChange = { [weak self] in self?.autoFitTextEditor() }
        addSubview(ed)
        activeTextEditor = ed
        window?.makeFirstResponder(ed)       // 自己即编辑器，无 field editor 中转
        autoFitTextEditor()
        notifyInlineEditing()
    }

    /// 文字编辑框内容自适应：与引用标注同一套机制——
    /// 测量 = CalloutLayout.textSize（Core Text，与成图渲染同引擎）；
    /// 高度 = 行盒公式（同 CalloutLayout.fitHeight）；锚定【左上角】生长
    /// （与 finishTextEditor 的锚点反解 origin=左上 一致），top 不动 = 锚点不动。
    private func autoFitTextEditor() {
        guard let ed = activeTextEditor, let font = ed.font else { return }
        let live = ed.string                 // NSTextView 自身文本，IME 组字中直接可见
        let fs = font.pointSize
        var f = ed.frame
        // 宽度：CT 单行测量（不限宽）+ 内边距，钳在选区右缘内；空文本保持最小可点击宽度
        let maxW = max(60, bounds.width - f.minX - 10)
        let t = CalloutLayout.textSize(text: live.isEmpty ? " " : live,
                                       fontSize: fs, maxWidth: .greatestFiniteMagnitude)
        let insetW = ed.textContainerInset.width * 2
        let newW = min(maxW, max(40, ceil(t.width) + insetW + 4))
        if abs(newW - f.width) > 0.5 { f.size.width = newW }
        // 高度：行盒公式（同 fitHeight：行盒冗余盖过 CT 的整行丢弃阈值）+ 内边距
        let lineBox = max(1.02 * fs, fs + max(fs * 0.14, 1))
        let insetH = ed.textContainerInset.height * 2
        let fitH = max(ceil(t.height), ceil(lineBox)) + insetH + 2
        if abs(fitH - f.height) > 0.5 {
            f.origin.y += f.height - fitH    // top = origin.y + height 保持不变
            f.size.height = fitH
        }
        ed.frame = f
        ed.minSize = f.size
        ed.maxSize = f.size
    }

    /// 结束行内编辑：committing=false 丢弃；提交非空文本生成文字标注
    /// （internal：F4-12 优化#2 切工具自动提交，SelectionTools 扩展跨文件调用；
    /// F-2：导出路径传 announceSelection=false，静默提交不弹选中 HUD——同注释导出口径）
    func finishTextEditor(committing: Bool, announceSelection: Bool = true) {
        guard let ed = activeTextEditor else { return }
        activeTextEditor = nil
        notifyInlineEditing()
        let text = committing ? ed.string.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        // 反解锚点：输入框左上角即锚点（view 坐标 y 向上 → 归一化 y 向下）
        let origin = ed.frame.origin
        let ref = confirmedRect ?? bounds
        let n = CGPoint(x: (origin.x - ref.minX) / max(ref.width, 1),
                        y: 1 - ((origin.y + ed.frame.height) - ref.minY) / max(ref.height, 1))
        ed.removeFromSuperview()
        if window?.firstResponder === ed {
            window?.makeFirstResponder(self)   // 归还键盘给覆盖层（快捷键 1-5 立即可用）
        }
        guard committing, !text.isEmpty else { return }
        engine.perform(AddAnnotationCommand(Annotation(
            kind: .text, points: [n], colorIndex: colorIndex,
            width: strokeWidth, text: text)))
        autoSelectJustDrawn(announce: announceSelection)   // F4-11：文字提交即选中（导出路径静默）
        changed()
    }

    /// 行内编辑器是否正占据 idx 引用标注的视觉（选中虚线让位给编辑器本体）
    /// editingCalloutIndex == nil = 放置中（新气泡，编辑器即视觉）；== idx 且 id 匹配 = 原位编辑中
    func isEditingCallout(at idx: Int) -> Bool {
        guard activeCalloutEditor != nil else { return false }
        if editingCalloutIndex == nil { return true }   // 放置中
        // 原位编辑中：下标与身份双校验（栈位移后 stale 下标不再误判）
        return editingCalloutIndex == idx
            && engine.items.indices.contains(idx)
            && engine.items[idx].id == editingCalloutID
    }

    // MARK: 注释气泡行内编辑（F4-9；2026-08-29 方案④小尾巴+内容自适应重做）

    /// 放置模式：点击锚点 → 智能选边（右优先，不够翻左/上/下）一次定死；
    /// 气泡大小全程内容自适应（贴锚侧焊死），空文本点框体仍可翻转（right⇄left / top⇄bottom）。
    private func beginCalloutPlacement(at n: CGPoint) {
        finishCalloutEditor(committing: true)   // 已有编辑器先提交
        finishTextEditor(committing: true)
        guard let sel = confirmedRect else { return }
        pendingCalloutAnchor = n
        // 用占位框估算选边：常见文字长度有足够空间即可
        let fontSize = CalloutLayout.fontSize(strokeWidth: strokeWidth)
        let anchorV = viewPoint(fromNormalized: n)
        let probe = CalloutLayout.boxSize(text: "批注内容示例",
                                          fontSize: fontSize,
                                          maxWidth: max(120, sel.width * 0.45))
        pendingCalloutSide = CalloutLayout.smartSide(anchorView: anchorV,
                                                     boxSize: probe, selectionBounds: sel)
        editingCalloutIndex = nil
        spawnCalloutEditor(anchor: n, text: "")
    }

    /// 编辑模式：原位回填——编辑器直接落在冻结的框位上，绝不重算跳位。
    /// 方位由存量几何推导（仅决定后续生长方向），文字/字号沿用注释自身参数。
    private func beginCalloutEdit(index: Int) {
        finishCalloutEditor(committing: true)
        finishTextEditor(committing: true)
        guard engine.items.indices.contains(index), engine.items[index].kind == .callout,
              engine.items[index].points.count >= 2 else { return }
        let ann = engine.items[index]
        pendingCalloutAnchor = ann.points[0]
        pendingCalloutSide = derivedCalloutSide(of: ann)
        editingCalloutIndex = index
        editingCalloutID = ann.id   // 提交按 id 定位：下标会因删除/撤销位移，stale 下标会覆盖别的标注
        selectedIndex = index
        selectedID = ann.id
        selectionAutoSelected = false   // F4-11：手动进入注释编辑，恢复原选中语义
        spawnCalloutEditor(anchor: ann.points[0], text: ann.text ?? "",
                           initialFrame: calloutBoxViewRect(ann), baseWidth: ann.width)
    }

    /// 由存量几何推导尾巴方位（框中心相对锚点），仅用于生长方向，不用于重定位。
    func derivedCalloutSide(of ann: Annotation) -> CalloutLayout.Side {
        guard ann.points.count >= 2 else { return .right }
        let boxRect = calloutBoxViewRect(ann)
        let anchorV = viewPoint(fromNormalized: ann.points[0])
        let dx = boxRect.midX - anchorV.x, dy = boxRect.midY - anchorV.y
        return abs(dx) >= abs(dy)
            ? (dx > 0 ? .right : .left)
            : (dy > 0 ? .bottom : .top)
    }

    /// 生成编辑器（框体即编辑器底色，所见即所得）。
    /// initialFrame != nil = 原位回填（再编辑）；nil = 新放置（焊接定位）。
    private func spawnCalloutEditor(anchor: CGPoint, text: String,
                                    initialFrame: NSRect? = nil, baseWidth: CGFloat? = nil) {
        guard let sel = confirmedRect else { return }
        let drive = baseWidth ?? strokeWidth
        let fontSize = CalloutLayout.fontSize(strokeWidth: drive)
        let anchorV = viewPoint(fromNormalized: anchor)
        let side = pendingCalloutSide
        let maxW = CalloutLayout.availableWidth(for: side, anchorView: anchorV, selectionBounds: sel)
        // 新放置的初始框：空内容最小框，贴锚居中（y 向下局部空间焊接）
        let initSize = CalloutLayout.boxSize(text: text, fontSize: fontSize, maxWidth: maxW)
        let localSel = NSRect(x: 0, y: 0, width: sel.width, height: sel.height)
        let anchorLocal = CGPoint(x: anchorV.x - sel.minX, y: sel.height - (anchorV.y - sel.minY))
        let initOriginLocal = CalloutLayout.dotCenteredOrigin(size: initSize, side: side,
                                                              anchorView: anchorLocal,
                                                              selectionBounds: localSel)
        let initOrigin = CGPoint(x: initOriginLocal.x + sel.minX,
                                 y: sel.minY + sel.height - initOriginLocal.y - initSize.height)
        let frame = initialFrame ?? NSRect(origin: initOrigin, size: initSize)

        let ed = CalloutEditorView(frame: frame)
        ed.baseDriveWidth = drive
        ed.font = .systemFont(ofSize: fontSize, weight: .semibold)
        // 编辑器承载文字+深色圆角底；尾巴/锚点由视图层画在其下
        let textColor = CalloutLayout.textColor(paletteIndex: colorIndex)
        ed.textColor = textColor
        ed.insertionPointColor = textColor
        ed.isRichText = false
        ed.drawsBackground = false
        ed.typingAttributes = [.font: ed.font!, .foregroundColor: textColor]   // 键入字形与字号/颜色同源
        ed.wantsLayer = true
        ed.layer?.backgroundColor = NSColor(cgColor: Palette.cgColor(5).copy(alpha: 0.96)!)?.cgColor
        ed.layer?.cornerRadius = CalloutLayout.boxCornerRadius
        ed.layer?.masksToBounds = false
        ed.textContainerInset = NSSize(width: CalloutLayout.hPadding(fontSize: fontSize),
                                       height: CalloutLayout.vPadding(fontSize: fontSize))
        ed.textContainer?.lineFragmentPadding = 0
        ed.textContainer?.widthTracksTextView = false
        ed.isVerticallyResizable = false
        ed.isHorizontallyResizable = false
        ed.minSize = ed.frame.size
        ed.maxSize = ed.frame.size
        ed.string = text   // 原位回填已有文字（修复旧版再编辑器为空的缺陷）
        if !text.isEmpty {
            ed.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
        }
        ed.onCommit = { [weak self] in self?.finishCalloutEditor(committing: true) }
        ed.onCancel = { [weak self] in self?.finishCalloutEditor(committing: false) }
        ed.onTextChange = { [weak self] in self?.autoFitCalloutEditor() }
        ed.onEmptyBoxClick = { [weak self] in self?.flipPendingCallout() }
        addSubview(ed)
        activeCalloutEditor = ed
        autoFitCalloutEditor()   // 回填时按当前文字/字号重测（内容未变则零位移）
        window?.makeFirstResponder(ed)
        notifyInlineEditing()
        needsDisplay = true
    }

    /// 内容自适应（2026-08-29 用户规格；2026-09-08 红点中心化升级）：宽度随单行文字生长，
    /// 达侧向可用宽度换行转纵向；生长轴以红点为中心对称伸缩，越界降级单侧延伸，钳在选区内。
    /// 框尺寸以 Core Text 测量为唯一真源（与成图渲染同引擎同函数）——TextKit usedRect 在
    /// 真实键入（IME/typingAttributes 路径）下会虚胖数倍（实测 "111" 被量出整行宽），
    /// 导致"字小框大"；改 CT 后框永远贴合文字，TextKit 仅负责显示与换行容器。
    private func autoFitCalloutEditor() {
        guard let ed = activeCalloutEditor, let anchorN = pendingCalloutAnchor,
              let sel = confirmedRect else { return }
        let fontSize = CalloutLayout.fontSize(strokeWidth: ed.baseDriveWidth)
        let anchorV = viewPoint(fromNormalized: anchorN)
        let side = pendingCalloutSide
        let maxW = CalloutLayout.availableWidth(for: side, anchorView: anchorV, selectionBounds: sel)
        let hPad = CalloutLayout.hPadding(fontSize: fontSize)
        let vPad = CalloutLayout.vPadding(fontSize: fontSize)
        guard let tc = ed.textContainer, let lm = ed.layoutManager else { return }
        // CT 测量 = 与渲染器同一真源
        let ctSize = CalloutLayout.boxSize(text: ed.string, fontSize: fontSize, maxWidth: maxW)
        tc.containerSize = NSSize(width: max(24, ctSize.width - hPad * 2), height: .greatestFiniteMagnitude)
        lm.ensureLayout(for: tc)
        // 高度以 CT 测量为唯一真源（与成图渲染同引擎），TextKit usedRect 仅作下限参考。
        // ⚠ TextKit usedRect 在真实键入/IME 路径会虚胖数倍（同头注释的宽度侧问题）：
        // 旧钳制容许「+一个行盒」冗余，字号大时冗余本身就接近一行高，
        // 单字符"1"仍被拉高近两倍（2026-09-07 用户二报）→ 冗余收紧为固定 8px，
        // 只吸收两套引擎的舍入/行距亚像素差，绝不容一行。
        let usedH = lm.usedRect(for: tc).height
        var h = max(ctSize.height, min(ceil(usedH) + vPad * 2 + 1, ctSize.height + 8))
        h = min(h, max(30, sel.height - CalloutLayout.boundsInset * 2))
        let size = CGSize(width: ctSize.width, height: h)
        // 红点中心化定位（2026-09-08 用户规格，v4 模拟定稿）：生长轴以红点为中心对称伸缩，
        // 越界自动降级为单侧延伸（weldOrigin 的 clamp）；横向仍背向红点焊接 → 输入不跳位
        let localSel = NSRect(x: 0, y: 0, width: sel.width, height: sel.height)
        let anchorLocal = CGPoint(x: anchorV.x - sel.minX, y: sel.height - (anchorV.y - sel.minY))
        let originLocal = CalloutLayout.dotCenteredOrigin(size: size, side: side,
                                                          anchorView: anchorLocal,
                                                          selectionBounds: localSel)
        ed.frame = NSRect(origin: CGPoint(x: originLocal.x + sel.minX,
                                          y: sel.minY + sel.height - originLocal.y - size.height),
                          size: size)
        ed.minSize = ed.frame.size
        ed.maxSize = ed.frame.size
        needsDisplay = true
    }

    /// 翻转待放置/编辑中注释的方位（框移到锚点另一侧，输入与焦点不动）。
    /// 水平侧 right⇄left，垂直侧 top⇄bottom（前缘语义不变：水平侧=顶边，垂直侧=左边）。
    private func flipPendingCallout() {
        guard activeCalloutEditor != nil else { return }
        switch pendingCalloutSide {
        case .right:    pendingCalloutSide = .left
        case .left:     pendingCalloutSide = .right
        case .top:      pendingCalloutSide = .bottom
        case .bottom:   pendingCalloutSide = .top
        }
        autoFitCalloutEditor()
        // 翻转后光标不丢（用户规格）：立即把焦点还给编辑器并保持插入点，
        // 翻转后可直接键入，无需再点一次（「再点=再翻转」的恶性循环由此斩断）。
        if let ed = activeCalloutEditor {
            window?.makeFirstResponder(ed)
            ed.setSelectedRange(NSRange(location: (ed.string as NSString).length, length: 0))
        }
        switch pendingCalloutSide {
        case .right:  HUD.show("尾巴朝左")
        case .left:   HUD.show("尾巴朝右")
        case .top:    HUD.show("气泡在上方")
        case .bottom: HUD.show("气泡在下方")
        }
    }

    /// 结束注释编辑：committing=false 丢弃；提交非空文本入库（放置=Add，编辑=Replace）。
    /// 编辑态清空文字提交 = 删除该注释（2026-08-29 用户规格）。
    /// announceSelection=false 供导出路径静默提交（成图瞬间不弹提示）。
    /// （internal：F4-12 优化#2 切工具自动提交，SelectionTools 扩展跨文件调用）
    @discardableResult
    func finishCalloutEditor(committing: Bool, announceSelection: Bool = true) -> Bool {
        guard let ed = activeCalloutEditor else { return false }
        activeCalloutEditor = nil
        notifyInlineEditing()
        let text = ed.string.trimmingCharacters(in: .whitespacesAndNewlines)
        let anchor = pendingCalloutAnchor
        let editID = editingCalloutID
        pendingCalloutAnchor = nil
        pendingCalloutSide = .right
        editingCalloutIndex = nil
        editingCalloutID = nil
        ed.removeFromSuperview()
        if window?.firstResponder === ed { window?.makeFirstResponder(self) }
        guard committing, let anchor else { return true }
        // WYSIWYG——提交时直接采用编辑器当前 frame（所见即所得，杜绝提交后二次重排）
        // ⚠ points[1] 契约 = 框【视觉左上角】（归一化 y 向下）。NSRect.origin 是左下角（视图 y 向上），
        // 必须换算成左上角再归一化——旧版直接存 origin 导致渲染器把框整体画低一个框高
        // （"提交后跑到下面去/虚线框与气泡对不上"的总根源，2026-08-29 实证修复）。
        let boxSize = ed.frame.size
        let topLeftView = NSPoint(x: ed.frame.origin.x, y: ed.frame.origin.y + ed.frame.height)
        let originN = normalized(topLeftView)
        // 编辑态按 id 定位：编辑期间标注栈可能增删（⌫/撤销），stale 下标会指向
        // 别的标注——Replace 会把别的标注覆盖掉（2026-09-18 用户报告数据丢失根因）。
        // id 已不存在（编辑中该注释被删）→ 丢弃提交，不复活已删除的标注。
        if let idx = editID.flatMap({ id in engine.items.firstIndex { $0.id == id } }) {
            if text.isEmpty {
                engine.perform(RemoveAnnotationCommand(engine.items[idx]))
                HUD.show("已删除注释（⌘Z 可撤销）")
                changed()
                return true
            }
            var newAnn = engine.items[idx]
            newAnn.points = [anchor, originN]
            newAnn.text = text
            newAnn.colorIndex = colorIndex
            newAnn.width = ed.baseDriveWidth
            newAnn.calloutBoxSize = boxSize          // 冻结编辑期实际框尺寸
            engine.perform(ReplaceAnnotationCommand(old: engine.items[idx], new: newAnn))
            HUD.show("注释已更新")
        } else {
            guard !text.isEmpty else { return true }
            engine.perform(AddAnnotationCommand(Annotation(
                kind: .callout, points: [anchor, originN], colorIndex: colorIndex,
                width: ed.baseDriveWidth, calloutBoxSize: boxSize, text: text)))
            autoSelectJustDrawn(announce: announceSelection)   // F4-11：注释提交即选中
        }
        changed()
        return true
    }

    /// 锚点红点中心（视图坐标）
    func calloutAnchorViewPoint(_ anchorN: CGPoint) -> NSPoint {
        viewPoint(fromNormalized: anchorN)
    }

    /// 锚点红点的点击判定区（视觉点很小，热区放宽方便点中/翻转）
    func calloutAnchorDotViewRect(_ anchorN: CGPoint, fontSize: CGFloat = 18) -> NSRect {
        let c = calloutAnchorViewPoint(anchorN)
        let r = CalloutLayout.dotRadius(fontSize: fontSize) + 5
        return NSRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)
    }

    /// 注释框视图矩形（internal：SelectionEditor 命中测试共用；优先沿用编辑期冻结尺寸）
    func calloutBoxViewRect(_ ann: Annotation) -> NSRect {
        guard ann.points.count >= 2 else { return .zero }
        let size: CGSize
        if let stored = ann.calloutBoxSize {
            size = stored
        } else {
            let fontSize = CalloutLayout.fontSize(strokeWidth: ann.width)
            let side = derivedCalloutSide(of: ann)
            let maxW = CalloutLayout.availableWidth(for: side,
                                                    anchorView: viewPoint(fromNormalized: ann.points[0]),
                                                    selectionBounds: confirmedRect ?? bounds)
            size = CalloutLayout.boxSize(text: ann.text ?? " ", fontSize: fontSize, maxWidth: maxW)
        }
        // points[1] = 框视觉左上角（归一化 y 向下）；NSRect 需要 origin=左下角（视图 y 向上）
        let topLeft = viewPoint(fromNormalized: ann.points[1])
        return NSRect(x: topLeft.x, y: topLeft.y - size.height, width: size.width, height: size.height)
    }

    private func calloutBoxSize(_ ann: Annotation) -> CGSize {
        calloutBoxViewRect(ann).size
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
            drawCalloutTailPreview()   // 方案④：编辑期只补画尾巴+红点（框体=编辑器深色圆角底）
            if let idx = selectedIndex { drawSelectionUI(forItemAt: idx) }
            if tool == .eraser { drawEraserFeedback() }
        }
    }

    /// 注释编辑中的尾巴+锚点实时预览（方案④迷你圆头尾）。
    /// 框体由编辑器自身 layer 绘制（所见即所得），本函数只画框外部分：
    /// 尾巴（同色圆角描边实现尖端圆角，底边塞进框下遮缝）+ 色板色红点。
    /// 尾巴函数为纯相对几何，直接在视图空间计算。子视图（编辑器）合成在视图自绘之上。
    private func drawCalloutTailPreview() {
        guard let ed = activeCalloutEditor, let anchorN = pendingCalloutAnchor else { return }
        let fontSize = CalloutLayout.fontSize(strokeWidth: ed.baseDriveWidth)
        let anchorView = viewPoint(fromNormalized: anchorN)
        let boxRect = ed.frame
        let dark = NSColor(cgColor: Palette.cgColor(5).copy(alpha: 0.96)!) ?? .darkGray
        let attach = CalloutLayout.tailAttach(dot: anchorView, boxRect: boxRect)
        let swoosh = CalloutLayout.tailSwoosh(attach: attach, dot: anchorView)
        let path = NSBezierPath()
        path.move(to: swoosh.base1)
        path.curve(to: swoosh.tip,
                   controlPoint1: swoosh.ctrl1, controlPoint2: swoosh.ctrl1)
        path.curve(to: swoosh.base2,
                   controlPoint1: swoosh.ctrl2, controlPoint2: swoosh.ctrl2)
        path.close()
        dark.setFill()
        path.fill()
        dark.setStroke()
        path.lineWidth = CalloutLayout.tailRounding * 2
        path.lineJoinStyle = .round
        path.stroke()
        // 锚点红点（色板色 + 白描边；尺寸封顶约一个句号，不随字号狂涨）
        let dotR = CalloutLayout.dotRadius(fontSize: fontSize)
        let dot = NSBezierPath(ovalIn: NSRect(x: anchorView.x - dotR, y: anchorView.y - dotR,
                                              width: dotR * 2, height: dotR * 2))
        NSColor(cgColor: Palette.cgColor(colorIndex))?.setFill()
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
    private func pixelExactRect(for pixel: CGRect) -> NSRect {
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
        if let image = cachedComposed?.image, let pixel = cachedCropPixel,
           let ctx = NSGraphicsContext.current?.cgContext {
            ctx.interpolationQuality = .none
            ctx.draw(image, in: pixelExactRect(for: pixel))
        }
    }

    /// 标注身份签名：任何影响渲染的字段变化都会改变签名，触发重合成
    private static func identitySignature(_ items: [Annotation]) -> String {
        items.map { item -> String in
            let tail = item.points.last.map { "\(Int($0.x * 1000)),\(Int($0.y * 1000))" } ?? "-"
            return "\(item.id.uuidString.prefix(8))|\(item.kind)|\(item.colorIndex)|\(item.width)|\(item.points.count)|\(tail)|\(item.eraserRect ? "R" : "B")|\(item.text ?? "")|\(item.counterValue ?? -1)|\(item.arrowAsLine ? "L" : "A")|\(item.rectAsEllipse ? "E" : "R")|\(item.calloutBoxSize.map { "\(Int($0.width))x\(Int($0.height))" } ?? "-")"
        }.joined(separator: ";")
    }

    /// 按住绘制时滚动滚轮（触控板双指）实时调粗细/字号——事件驱动，无定时器
    override public func scrollWheel(with event: NSEvent) {
        guard phase == .annotating else { super.scrollWheel(with: event); return }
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
        case .text, .counter, .callout:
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
                                                           width: strokeWidth, mosaicRect: true)))
        case .mosaic where mosaicStroke.count >= 2:
            engine.perform(AddAnnotationCommand(Annotation(kind: .mosaic, points: mosaicStroke,
                                                           colorIndex: colorIndex, width: strokeWidth)))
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
        return ToolPanelState(colorIndex: t.colorIndex, width: t.width,
                              arrowLine: arrowAsLine, rectEllipse: rectAsEllipse,
                              mosaicRect: mosaicMode == .rect, eraserRect: eraserMode == .rect)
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
        overlayDirty = true
        needsDisplay = true
        HUD.show(rect ? "马赛克 · 方框遮盖" : "马赛克 · 画笔涂抹")
        onStateChanged?()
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

/// 注释气泡行内编辑器（F4-9；2026-08-29 重做）：多行 NSTextView，
/// 深色圆角 layer 底=气泡框体（所见即所得）；大小由宿主 autoFit 内容自适应驱动。
/// 按键规格（2026-08-29 用户裁定）：回车/⌘回车=输入完成提交，⇧回车=换行，Esc=放弃；
/// IME 组字中（hasMarkedText）按键全部交还输入法，杜绝中文输入误提交/误换行；
/// 空文本时点击框体 = 翻转尾巴（编辑器是子视图，框内点击到不了宿主视图，必须自采）。
final class CalloutEditorView: NSTextView {
    var onCommit: (() -> Void)?
    var onCancel: (() -> Void)?
    var onTextChange: (() -> Void)?
    var onEmptyBoxClick: (() -> Void)?
    /// 单行模式（文字标注复用本编辑器，2026-09-07）：⇧回车不换行而是提交；
    /// 粘贴/输入带换行时自动剥掉（渲染器按单行 CTLine 绘制，文字标注不允许多行）
    var singleLineMode = false
    /// 字号驱动线宽（编辑中随滑条/滚轮联动；提交时写回 Annotation.width）
    var baseDriveWidth: CGFloat = 4

    override func keyDown(with event: NSEvent) {
        if hasMarkedText() { super.keyDown(with: event); return }   // IME 组字中不劫持
        switch event.keyCode {
        case 36, 76:
            if event.modifierFlags.contains(.shift), !singleLineMode {
                insertNewlineIgnoringFieldEditor(nil)               // ⇧回车 = 换行（多行气泡）
            } else {
                onCommit?()                                         // 回车/⌘回车 = 输入完成（单行模式 ⇧回车同提交）
            }
        case 53: onCancel?()          // Esc
        default: super.keyDown(with: event)
        }
    }

    override func mouseDown(with event: NSEvent) {
        // 空文本点击的宿主钩子（引用标注=翻转尾巴）仅在宿主注册时接管；
        // 文字标注无钩子 → 走原生光标定位，空框内点击也能放置插入点
        if string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let handler = onEmptyBoxClick {
            handler()                 // 未输入任何信息：点框体 = 翻转尾巴方向
            return
        }
        super.mouseDown(with: event)  // 已有文字/无钩子：正常光标定位/选择
    }

    override func didChangeText() {
        super.didChangeText()
        if singleLineMode {
            let s = string
            if s.contains("\n") || s.contains("\r") {
                let cleaned = s.components(separatedBy: CharacterSet.newlines).joined()
                string = cleaned   // 再触发一次 didChangeText（cleaned 无换行即止）
                setSelectedRange(NSRange(location: (cleaned as NSString).length, length: 0))
            }
        }
        onTextChange?()
    }
}

private extension NSRect {
    var intHash: Int {
        Int(origin.x) &* 31 &+ Int(origin.y) &* 17 &+ Int(size.width) &+ Int(size.height)
    }
}
