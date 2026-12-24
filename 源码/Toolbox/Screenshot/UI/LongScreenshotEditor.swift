// Copyright 2026 Toolbox. All rights reserved.
//
// LongScreenshotEditor.swift
// 长截图完成后无缝编辑态：
// - 100% 复用现有工具箱资产（ToolbarPanel / ToolOptionsPanel / UndoEngine / AnnotationRenderer
//   / CalloutEditorView / ScreenshotOCRService / ScreenshotTranslateService / PinController）
// - 零侵入 SelectionView（不破坏 89 条 SelfTest 与 UIProbe）
// - 支持「适应全图 / 原宽滚动」双视图模式：超长图也能看清细节并精准标注
// - 导出（复制 / 保存 / 贴图）永远基于原始全分辨率长图合成，画质零损失。

import AppKit
import CoreGraphics
import Darwin

enum LongScreenshotEditorMode {
    case fit          // 默认：等比完整呈现整张长图
    case scrollWidth  // 原宽滚动：1:1 逻辑宽度，滚轮上下滚动标注细节
}

/// 长图编辑全屏背景面板
private final class LongScreenshotEditorPanel: NSPanel {
    var onKeyEvent: ((NSEvent) -> Bool)?

    init(frame: CGRect) {
        super.init(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        self.level = .screenSaver
        self.isOpaque = false
        self.backgroundColor = NSColor(white: 0.06, alpha: 0.78)
        self.hasShadow = false
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        self.worksWhenModal = true
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func keyDown(with event: NSEvent) {
        if onKeyEvent?(event) == true { return }
        super.keyDown(with: event)
    }
}

/// 长图编辑画布（y 向下坐标系，与 Annotation 归一化坐标直接对齐）
private final class LongScreenshotCanvasView: NSView {

    let result: LongScreenshotResult
    let engine = UndoEngine()

    var onStateChanged: (() -> Void)?
    var onToolActivated: ((ToolKind?) -> Void)?
    var onInlineEditingChanged: ((Bool) -> Void)?
    var onRequestCopyAll: (() -> Void)?

    // 工具与参数（与 SelectionView 语义完全一致）
    var tool: ToolKind? { didSet { onStateChanged?() } }
    var colorIndex: Int = 0 {
        didSet {
            if let ed = activeTextEditor {
                editingTextColorIndex = colorIndex
                let c = NSColor(cgColor: Palette.cgColor(colorIndex)) ?? .white
                ed.textColor = c
                ed.insertionPointColor = c
            }
            if let ed = activeCalloutEditor {
                editingCalloutColorIndex = colorIndex
                let c = CalloutLayout.textColor(paletteIndex: colorIndex)
                ed.textColor = c
                ed.insertionPointColor = c
            }
            onStateChanged?()
        }
    }
    var strokeWidth: CGFloat = 4 { didSet { onStateChanged?() } }
    var arrowAsLine: Bool = false { didSet { onStateChanged?() } }
    var rectAsEllipse: Bool = false { didSet { onStateChanged?() } }
    var mosaicRect: Bool = true { didSet { onStateChanged?() } }
    var mosaicStyle: MosaicStyle = .pixel {
        didSet {
            if mosaicStyle != oldValue {
                ensurePreviewMosaicIfNeeded(mosaicStyle)
                needsDisplay = true
            }
            onStateChanged?()
        }
    }
    var eraserRect: Bool = true { didSet { onStateChanged?() } }

    // 预览图像与马赛克缓存（仅持有显示尺寸级别以节省长图内存；导出时基于全分辨率原图重算）
    private let previewBase: NSImage
    private let previewCG: CGImage
    private var previewMosaicCache: [MosaicStyle: CGImage] = [:]

    // 绘制手势状态（归一化 y 向下）
    private var gestureAnchor: CGPoint?
    private var gestureCurrent: CGPoint?
    private var freehandStroke: [CGPoint] = []
    var selectedIndex: Int?
    private var activeTextEditor: CalloutEditorView?
    private var editingTextColorIndex: Int?
    private var activeCalloutEditor: CalloutEditorView?
    private var pendingCalloutAnchor: CGPoint?
    private var pendingCalloutSide: CalloutLayout.Side = .right
    private var editingCalloutColorIndex: Int?
    private var widthEdit: (index: Int, original: Annotation)?

    // OCR 状态
    var ocrMode: SelectionOCRMode = .inactive { didSet { needsDisplay = true; onStateChanged?() } }
    var ocrLines: [ScreenshotOCRLine] = []
    var ocrSelectionRange: ScreenshotOCRTextRange?
    private var ocrDragAnchor: ScreenshotOCRTextPos?

    // 翻译状态
    var translateMode: SelectionTranslateMode = .inactive { didSet { needsDisplay = true; onStateChanged?() } }
    var translateBlocks: [ScreenshotTranslatedBlock] = []
    var translateShowOriginal: Bool = false { didSet { needsDisplay = true } }
    var statusToast: String?
    private var toastWork: DispatchWorkItem?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    var isTextEditing: Bool { activeTextEditor != nil || activeCalloutEditor != nil }

    init(result: LongScreenshotResult) {
        self.result = result
        // 为编辑预览构造合理尺寸的底图（单边 <= 4096），避免 24,000px 巨图每帧绘制卡顿；导出始终用全分辨率 result.image
        let scaled = Self.makePreviewCGImage(from: result.image, maxDimension: 4096) ?? result.image
        self.previewCG = scaled
        self.previewBase = NSImage(cgImage: scaled, size: NSSize(width: result.pointWidth, height: result.pointHeight))
        super.init(frame: NSRect(origin: .zero, size: NSSize(width: result.pointWidth, height: result.pointHeight)))
        wantsLayer = true
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    deinit {
        toastWork?.cancel()
    }

    // MARK: - 公开状态接口（供 ToolbarView 对接）

    func panelState(for kind: ToolKind) -> ToolPanelState {
        ToolPanelState(
            colorIndex: colorIndex,
            width: strokeWidth,
            arrowLine: arrowAsLine,
            rectEllipse: rectAsEllipse,
            mosaicRect: mosaicRect,
            mosaicStyle: mosaicStyle,
            eraserRect: eraserRect
        )
    }

    @discardableResult
    func applyToolSelection(_ kind: ToolKind) -> ToolKind? {
        finishEditors(committing: true)
        if ocrMode != .inactive { exitOCR() }
        if translateMode != .inactive { exitTranslate() }
        if tool == kind {
            tool = nil
            onToolActivated?(nil)
            return nil
        }
        tool = kind
        selectedIndex = nil
        if kind == .mosaic { ensurePreviewMosaicIfNeeded(mosaicStyle) }
        onToolActivated?(kind)
        needsDisplay = true
        return kind
    }

    func setWidth(_ v: CGFloat, live: Bool) {
        let clamped = max(2, min(24, v))
        strokeWidth = clamped
        if let idx = selectedIndex, engine.items.indices.contains(idx) {
            if widthEdit == nil { widthEdit = (idx, engine.items[idx]) }
            engine.mutateItem(at: idx) { $0.width = clamped }
            needsDisplay = true
        }
        if !live { commitWidthEdit() }
    }

    func commitWidthEdit() {
        guard let edit = widthEdit else { return }
        widthEdit = nil
        guard engine.items.indices.contains(edit.index) else { return }
        let updated = engine.items[edit.index]
        guard updated != edit.original else { return }
        engine.mutateItem(at: edit.index) { $0 = edit.original }
        engine.perform(ReplaceAnnotationCommand(old: edit.original, new: updated))
        onStateChanged?()
        needsDisplay = true
    }

    func undo() {
        finishEditors(committing: true)
        selectedIndex = nil
        engine.undo()
        onStateChanged?()
        needsDisplay = true
    }

    func redo() {
        finishEditors(committing: true)
        selectedIndex = nil
        engine.redo()
        onStateChanged?()
        needsDisplay = true
    }

    func deleteSelectedOrTop() {
        guard !isTextEditing else { return }
        if let idx = selectedIndex, engine.items.indices.contains(idx) {
            let item = engine.items[idx]
            selectedIndex = nil
            engine.perform(RemoveAnnotationCommand(item))
            onStateChanged?()
            needsDisplay = true
        }
    }

    func finishEditors(committing: Bool) {
        finishTextEditor(committing: committing)
        finishCalloutEditor(committing: committing)
    }

    func showToast(_ message: String, duration: TimeInterval = 1.8) {
        toastWork?.cancel()
        statusToast = message
        needsDisplay = true
        let w = DispatchWorkItem { [weak self] in
            self?.statusToast = nil
            self?.needsDisplay = true
        }
        toastWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: w)
    }

    // MARK: - OCR / 翻译模式

    func exitOCR() {
        ocrMode = .inactive
        ocrLines = []
        ocrSelectionRange = nil
        ocrDragAnchor = nil
        needsDisplay = true
    }

    func exitTranslate() {
        translateMode = .inactive
        translateBlocks = []
        translateShowOriginal = false
        needsDisplay = true
    }

    @discardableResult
    func copyOCRText(allIfNoSelection: Bool = true) -> Bool {
        guard ocrMode == .active else { return false }
        let text: String
        if let r = ocrSelectionRange {
            text = ScreenshotOCRPolicy.selectedText(in: ocrLines, range: r)
        } else if allIfNoSelection {
            text = ScreenshotOCRPolicy.joinAllText(from: ocrLines)
        } else {
            return false
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if Clipboard.writeText(text) {
            showToast(ocrSelectionRange != nil ? "已复制选中 \(trimmed.count) 字" : "已复制全部 \(trimmed.count) 字")
            return true
        }
        return false
    }

    func selectAllOCRText() {
        guard ocrMode == .active, !ocrLines.isEmpty,
              let last = ocrLines.last, !last.chars.isEmpty else { return }
        ocrSelectionRange = ScreenshotOCRTextRange(
            anchor: ScreenshotOCRTextPos(lineIndex: 0, charIndex: 0),
            focus: ScreenshotOCRTextPos(lineIndex: ocrLines.count - 1, charIndex: last.chars.count - 1)
        )
        needsDisplay = true
    }

    @discardableResult
    func copyAllTranslatedText() -> Bool {
        guard translateMode == .active, !translateBlocks.isEmpty else { return false }
        let joined = translateBlocks.map(\.translatedText).joined(separator: "\n")
        guard !joined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        if Clipboard.writeText(joined) {
            showToast("已复制全部译文 \(joined.count) 字")
            return true
        }
        return false
    }

    // MARK: - 坐标换算

    private func normalizedPoint(from viewPoint: NSPoint) -> CGPoint {
        let w = max(1, bounds.width)
        let h = max(1, bounds.height)
        return CGPoint(
            x: max(0, min(1, viewPoint.x / w)),
            y: max(0, min(1, viewPoint.y / h))
        )
    }

    private func viewPoint(fromNormalized n: CGPoint) -> NSPoint {
        NSPoint(x: n.x * bounds.width, y: n.y * bounds.height)
    }

    /// Vision / OCR 归一化坐标（左下原点 y 向上）→ flipped 视图矩形（左上原点 y 向下）
    private func flippedRect(fromBottomUpNorm r: CGRect) -> NSRect {
        NSRect(
            x: r.minX * bounds.width,
            y: (1.0 - r.maxY) * bounds.height,
            width: r.width * bounds.width,
            height: r.height * bounds.height
        )
    }

    // MARK: - 绘制（所见即所得）

    override func draw(_ dirtyRect: NSRect) {
        // 1. 底图
        previewBase.draw(in: bounds, from: .zero, operation: .copy, fraction: 1.0, respectFlipped: true, hints: nil)

        // 2. 已提交标注 + 预览中草稿标注（直接走 AnnotationRenderer 同源渲染）
        var drawItems = engine.items
        if let draft = buildDraftAnnotation() {
            drawItems.append(draft)
        }
        if !drawItems.isEmpty, bounds.width >= 4, bounds.height >= 4 {
            let drawScale = min(2.0, max(1.0, window?.backingScaleFactor ?? 1.0))
            let renderSize = CGSize(
                width: max(4, min(4096, bounds.width * drawScale)),
                height: max(4, min(4096, bounds.height * drawScale))
            )
            // 使用真实显示点宽度换算线宽
            let virtualSelW = result.pointWidth * (renderSize.width / max(1, previewBase.size.width))
            let overlayMosaics = previewMosaicCache.isEmpty ? nil : previewMosaicCache
            if let ov = AnnotationRenderer.overlay(
                annotations: drawItems,
                size: renderSize,
                selectionPointWidth: max(1, virtualSelW),
                mosaicImage: previewMosaicCache[mosaicStyle] ?? previewMosaicCache[.pixel],
                mosaicImages: overlayMosaics
            ) {
                NSImage(cgImage: ov, size: bounds.size).draw(
                    in: bounds,
                    from: .zero,
                    operation: .sourceOver,
                    fraction: 1.0,
                    respectFlipped: true,
                    hints: nil
                )
            }
        }

        // 3. 选中态外框（轻柔蓝虚线）
        if let idx = selectedIndex, engine.items.indices.contains(idx),
           let box = annotationViewBounds(engine.items[idx]) {
            let path = NSBezierPath(roundedRect: box.insetBy(dx: -4, dy: -4), xRadius: 4, yRadius: 4)
            NSColor(srgbRed: 0.20, green: 0.68, blue: 1.0, alpha: 0.95).setStroke()
            path.lineWidth = 1.5
            path.setLineDash([4, 3], count: 2, phase: 0)
            path.stroke()
        }

        // 4. OCR 高亮与选区
        if ocrMode == .active {
            drawOCROverlay()
        } else if ocrMode == .loading {
            drawCenterPill(text: "正在识别文字…")
        }

        // 5. 英译中覆盖层
        if translateMode == .active && !translateShowOriginal {
            drawTranslateOverlay()
        } else if translateMode == .loading {
            drawCenterPill(text: "正在离线翻译…")
        }

        // 6. 轻提示
        if let toast = statusToast {
            drawCenterPill(text: toast)
        }
    }

    private func drawOCROverlay() {
        for (li, line) in ocrLines.enumerated() {
            let lineRect = flippedRect(fromBottomUpNorm: line.boundingBox)
            NSColor(srgbRed: 0.20, green: 0.68, blue: 1.0, alpha: 0.14).setFill()
            NSColor(srgbRed: 0.20, green: 0.68, blue: 1.0, alpha: 0.40).setStroke()
            let p = NSBezierPath(roundedRect: lineRect, xRadius: 3, yRadius: 3)
            p.fill()
            p.lineWidth = 0.8
            p.stroke()

            if let sel = ocrSelectionRange {
                let ordered = sel.ordered
                for (ci, ch) in line.chars.enumerated() {
                    let pos = ScreenshotOCRTextPos(lineIndex: li, charIndex: ci)
                    if pos >= ordered.start && pos <= ordered.end {
                        NSColor(srgbRed: 0.04, green: 0.52, blue: 1.0, alpha: 0.36).setFill()
                        flippedRect(fromBottomUpNorm: ch.boundingBox).fill()
                    }
                }
            }
        }
    }

    private func drawTranslateOverlay() {
        for block in translateBlocks {
            let rect = flippedRect(fromBottomUpNorm: block.boundingBox)
            let bgColor: NSColor
            let fgColor: NSColor
            if let style = block.blockStyle {
                bgColor = NSColor(srgbRed: style.background.r, green: style.background.g, blue: style.background.b, alpha: 0.96)
                fgColor = NSColor(srgbRed: style.foreground.r, green: style.foreground.g, blue: style.foreground.b, alpha: 0.98)
            } else {
                bgColor = NSColor(white: 0.10, alpha: 0.90)
                fgColor = NSColor(white: 0.97, alpha: 0.98)
            }

            let p = NSBezierPath(roundedRect: rect.insetBy(dx: -2, dy: -1), xRadius: 3, yRadius: 3)
            bgColor.setFill()
            p.fill()

            let fs = max(9, min(22, rect.height * 0.62))
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: fs, weight: .regular),
                .foregroundColor: fgColor,
            ]
            (block.translatedText as NSString).draw(in: rect.insetBy(dx: 2, dy: 0), withAttributes: attrs)
        }
    }

    private func drawCenterPill(text: String) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12.5, weight: .medium),
            .foregroundColor: NSColor.white,
        ]
        let ts = (text as NSString).size(withAttributes: attrs)
        let padX: CGFloat = 14, padY: CGFloat = 7
        let vis = visibleRect
        let r = NSRect(
            x: vis.midX - (ts.width + padX * 2) / 2,
            y: vis.midY - (ts.height + padY * 2) / 2,
            width: ts.width + padX * 2,
            height: ts.height + padY * 2
        )
        let p = NSBezierPath(roundedRect: r, xRadius: r.height / 2, yRadius: r.height / 2)
        NSColor(srgbRed: 0.08, green: 0.08, blue: 0.12, alpha: 0.88).setFill()
        p.fill()
        NSColor.white.withAlphaComponent(0.20).setStroke()
        p.lineWidth = 1
        p.stroke()
        (text as NSString).draw(at: NSPoint(x: r.minX + padX, y: r.minY + padY), withAttributes: attrs)
    }

    private func buildDraftAnnotation() -> Annotation? {
        guard let t = tool else { return nil }
        switch t {
        case .arrow:
            guard let a = gestureAnchor, let b = gestureCurrent else { return nil }
            return Annotation(kind: .arrow, points: [a, b], colorIndex: colorIndex, width: strokeWidth, arrowAsLine: arrowAsLine)
        case .rectangle:
            guard let a = gestureAnchor, let b = gestureCurrent else { return nil }
            return Annotation(kind: .rectangle, points: [a, b], colorIndex: colorIndex, width: strokeWidth, rectAsEllipse: rectAsEllipse)
        case .mosaic:
            if mosaicRect {
                guard let a = gestureAnchor, let b = gestureCurrent else { return nil }
                return Annotation(kind: .mosaic, points: [a, b], colorIndex: colorIndex, width: strokeWidth, mosaicRect: true, mosaicStyle: mosaicStyle)
            } else {
                guard freehandStroke.count >= 2 else { return nil }
                return Annotation(kind: .mosaic, points: freehandStroke, colorIndex: colorIndex, width: strokeWidth, mosaicRect: false, mosaicStyle: mosaicStyle)
            }
        case .eraser:
            if eraserRect {
                guard let a = gestureAnchor, let b = gestureCurrent else { return nil }
                return Annotation(kind: .eraser, points: [a, b], colorIndex: colorIndex, width: strokeWidth, eraserRect: true)
            } else {
                guard freehandStroke.count >= 2 else { return nil }
                return Annotation(kind: .eraser, points: freehandStroke, colorIndex: colorIndex, width: strokeWidth, eraserRect: false)
            }
        default:
            return nil
        }
    }

    // MARK: - 鼠标交互

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        window?.makeFirstResponder(self)

        // OCR 模式
        if ocrMode == .active {
            let normBottomUp = CGPoint(x: p.x / max(1, bounds.width), y: 1.0 - p.y / max(1, bounds.height))
            if let hit = ScreenshotOCRPolicy.hitTest(lines: ocrLines, pointNorm: normBottomUp, maxSnapDistance: 0.025) {
                if event.clickCount >= 2, ocrLines.indices.contains(hit.lineIndex) {
                    let line = ocrLines[hit.lineIndex]
                    if !line.chars.isEmpty {
                        ocrSelectionRange = ScreenshotOCRTextRange(
                            anchor: ScreenshotOCRTextPos(lineIndex: hit.lineIndex, charIndex: 0),
                            focus: ScreenshotOCRTextPos(lineIndex: hit.lineIndex, charIndex: line.chars.count - 1)
                        )
                        needsDisplay = true
                        return
                    }
                }
                ocrDragAnchor = hit
                ocrSelectionRange = nil
            } else {
                ocrSelectionRange = nil
                ocrDragAnchor = nil
            }
            needsDisplay = true
            return
        }

        // 翻译模式：单击单段复制译文
        if translateMode == .active && !translateShowOriginal {
            for block in translateBlocks {
                let rect = flippedRect(fromBottomUpNorm: block.boundingBox)
                if rect.insetBy(dx: -4, dy: -4).contains(p) {
                    if Clipboard.writeText(block.translatedText) {
                        showToast("已复制该段译文")
                    }
                    return
                }
            }
            return
        }

        if isTextEditing {
            finishEditors(committing: true)
            return
        }

        let n = normalizedPoint(from: p)
        guard let activeTool = tool else {
            // 无工具态：点选已有标注
            selectedIndex = hitTestAnnotation(at: p)
            onStateChanged?()
            needsDisplay = true
            return
        }

        switch activeTool {
        case .text:
            beginInlineTextEditor(at: n)
        case .callout:
            beginInlineCalloutEditor(at: n)
        case .counter:
            let item = Annotation(
                kind: .counter,
                points: [n],
                colorIndex: colorIndex,
                width: strokeWidth,
                counterValue: engine.state.nextGapCounter
            )
            engine.perform(AddAnnotationCommand(item))
            selectedIndex = engine.items.count - 1
            onStateChanged?()
            needsDisplay = true
        case .arrow, .rectangle:
            gestureAnchor = n
            gestureCurrent = n
            onInlineEditingChanged?(true)
            needsDisplay = true
        case .mosaic:
            ensurePreviewMosaicIfNeeded(mosaicStyle)
            if mosaicRect {
                gestureAnchor = n
                gestureCurrent = n
            } else {
                freehandStroke = [n]
            }
            onInlineEditingChanged?(true)
            needsDisplay = true
        case .eraser:
            if eraserRect {
                gestureAnchor = n
                gestureCurrent = n
            } else {
                freehandStroke = [n]
            }
            onInlineEditingChanged?(true)
            needsDisplay = true
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if ocrMode == .active, let anchor = ocrDragAnchor {
            let normBottomUp = CGPoint(x: p.x / max(1, bounds.width), y: 1.0 - p.y / max(1, bounds.height))
            if let hit = ScreenshotOCRPolicy.hitTest(lines: ocrLines, pointNorm: normBottomUp, maxSnapDistance: 0.04) {
                ocrSelectionRange = ScreenshotOCRTextRange(anchor: anchor, focus: hit)
                needsDisplay = true
            }
            return
        }

        guard let activeTool = tool else { return }
        let n = normalizedPoint(from: p)
        switch activeTool {
        case .arrow, .rectangle:
            gestureCurrent = n
            needsDisplay = true
        case .mosaic:
            if mosaicRect { gestureCurrent = n }
            else { freehandStroke.append(n) }
            needsDisplay = true
        case .eraser:
            if eraserRect { gestureCurrent = n }
            else { freehandStroke.append(n) }
            needsDisplay = true
        default:
            break
        }
    }

    override func mouseUp(with event: NSEvent) {
        if ocrMode == .active {
            ocrDragAnchor = nil
            return
        }
        guard let activeTool = tool else { return }
        defer {
            gestureAnchor = nil
            gestureCurrent = nil
            freehandStroke.removeAll()
            onInlineEditingChanged?(false)
        }
        switch activeTool {
        case .arrow, .rectangle:
            if let draft = buildDraftAnnotation(),
               let a = draft.points.first, let b = draft.points.last,
               hypot((b.x - a.x) * bounds.width, (b.y - a.y) * bounds.height) >= 4 {
                engine.perform(AddAnnotationCommand(draft))
                selectedIndex = engine.items.count - 1
                onStateChanged?()
            }
        case .mosaic:
            if let draft = buildDraftAnnotation() {
                let valid = mosaicRect
                    ? (draft.points.count == 2 && abs(draft.points[1].x - draft.points[0].x) * bounds.width >= 3)
                    : (draft.points.count >= 2)
                if valid {
                    engine.perform(AddAnnotationCommand(draft))
                    selectedIndex = engine.items.count - 1
                    onStateChanged?()
                }
            }
        case .eraser:
            if let draft = buildDraftAnnotation() {
                let valid = eraserRect
                    ? (draft.points.count == 2 && abs(draft.points[1].x - draft.points[0].x) * bounds.width >= 3)
                    : (draft.points.count >= 2)
                if valid {
                    engine.perform(AddAnnotationCommand(draft))
                    onStateChanged?()
                }
            }
        default:
            break
        }
        needsDisplay = true
    }

    // MARK: - 行内文字 / 注释气泡

    private func beginInlineTextEditor(at n: CGPoint) {
        finishEditors(committing: true)
        let vp = viewPoint(fromNormalized: n)
        let w = max(80, min(260, bounds.width - vp.x - 10))
        let fs = max(10, strokeWidth * 3.6)
        let font = NSFont.systemFont(ofSize: fs, weight: .semibold)
        let color = NSColor(cgColor: Palette.cgColor(colorIndex)) ?? .white
        let h = ceil(fs * 1.45) + 6
        let ed = CalloutEditorView(frame: NSRect(x: vp.x, y: max(4, vp.y), width: w, height: h))
        ed.baseDriveWidth = strokeWidth
        ed.singleLineMode = true
        ed.font = font
        ed.textColor = color
        ed.insertionPointColor = color
        ed.drawsBackground = false
        ed.isRichText = false
        ed.typingAttributes = [.font: font, .foregroundColor: color]
        ed.textContainerInset = NSSize(width: 2, height: 2)
        ed.textContainer?.lineFragmentPadding = 0
        ed.onCommit = { [weak self] in self?.finishTextEditor(committing: true) }
        ed.onCancel = { [weak self] in self?.finishTextEditor(committing: false) }
        editingTextColorIndex = colorIndex
        addSubview(ed)
        activeTextEditor = ed
        window?.makeFirstResponder(ed)
        onInlineEditingChanged?(true)
    }

    private func finishTextEditor(committing: Bool) {
        guard let ed = activeTextEditor else { return }
        activeTextEditor = nil
        let commitColor = editingTextColorIndex ?? colorIndex
        editingTextColorIndex = nil
        let text = committing ? ed.string.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        let n = normalizedPoint(from: ed.frame.origin)
        ed.removeFromSuperview()
        if !text.isEmpty {
            let item = Annotation(kind: .text, points: [n], colorIndex: commitColor, width: ed.baseDriveWidth, text: text)
            engine.perform(AddAnnotationCommand(item))
            selectedIndex = engine.items.count - 1
            onStateChanged?()
        }
        onInlineEditingChanged?(false)
        needsDisplay = true
    }

    private func beginInlineCalloutEditor(at n: CGPoint) {
        finishEditors(committing: true)
        let vp = viewPoint(fromNormalized: n)
        pendingCalloutAnchor = n
        pendingCalloutSide = (vp.x > bounds.width * 0.6) ? .left : .right
        let boxW: CGFloat = min(220, max(120, bounds.width * 0.35))
        let boxX = pendingCalloutSide == .right
            ? min(bounds.width - boxW - 8, vp.x + 18)
            : max(8, vp.x - boxW - 18)
        let boxY = max(8, min(bounds.height - 60, vp.y - 18))
        let ed = CalloutEditorView(frame: NSRect(x: boxX, y: boxY, width: boxW, height: 42))
        ed.baseDriveWidth = strokeWidth
        ed.singleLineMode = false
        let fs = CalloutLayout.fontSize(strokeWidth: strokeWidth)
        let font = NSFont.systemFont(ofSize: fs, weight: .medium)
        let color = CalloutLayout.textColor(paletteIndex: colorIndex)
        ed.font = font
        ed.textColor = color
        ed.insertionPointColor = color
        ed.drawsBackground = true
        ed.backgroundColor = NSColor(srgbRed: 0.09, green: 0.09, blue: 0.12, alpha: 0.92)
        ed.isRichText = false
        ed.typingAttributes = [.font: font, .foregroundColor: color]
        ed.textContainerInset = NSSize(width: 8, height: 6)
        ed.onCommit = { [weak self] in self?.finishCalloutEditor(committing: true) }
        ed.onCancel = { [weak self] in self?.finishCalloutEditor(committing: false) }
        editingCalloutColorIndex = colorIndex
        addSubview(ed)
        activeCalloutEditor = ed
        window?.makeFirstResponder(ed)
        onInlineEditingChanged?(true)
    }

    private func finishCalloutEditor(committing: Bool) {
        guard let ed = activeCalloutEditor else { return }
        activeCalloutEditor = nil
        let anchor = pendingCalloutAnchor
        pendingCalloutAnchor = nil
        let commitColor = editingCalloutColorIndex ?? colorIndex
        editingCalloutColorIndex = nil
        let text = committing ? ed.string.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        let boxOrigin = normalizedPoint(from: ed.frame.origin)
        let boxSize = ed.frame.size
        ed.removeFromSuperview()
        if !text.isEmpty, let anchor {
            let item = Annotation(
                kind: .callout,
                points: [anchor, boxOrigin],
                colorIndex: commitColor,
                width: ed.baseDriveWidth,
                calloutBoxSize: boxSize,
                text: text
            )
            engine.perform(AddAnnotationCommand(item))
            selectedIndex = engine.items.count - 1
            onStateChanged?()
        }
        onInlineEditingChanged?(false)
        needsDisplay = true
    }

    // MARK: - 命中测试

    private func annotationViewBounds(_ item: Annotation) -> NSRect? {
        guard !item.points.isEmpty else { return nil }
        let pts = item.points.map { viewPoint(fromNormalized: $0) }
        switch item.kind {
        case .counter:
            let c = pts[0]
            let r = max(12, item.width * 3.2)
            return NSRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)
        case .text:
            let p = pts[0]
            return NSRect(x: p.x, y: p.y, width: max(40, CGFloat((item.text ?? "").count) * item.width * 2.2), height: max(20, item.width * 4.5))
        case .callout:
            let p = item.points.count >= 2 ? viewPoint(fromNormalized: item.points[1]) : pts[0]
            let sz = item.calloutBoxSize ?? CGSize(width: 140, height: 36)
            return NSRect(origin: p, size: sz)
        default:
            var minX = CGFloat.greatestFiniteMagnitude, minY = CGFloat.greatestFiniteMagnitude
            var maxX = -CGFloat.greatestFiniteMagnitude, maxY = -CGFloat.greatestFiniteMagnitude
            for pt in pts {
                minX = min(minX, pt.x); minY = min(minY, pt.y)
                maxX = max(maxX, pt.x); maxY = max(maxY, pt.y)
            }
            return NSRect(x: minX, y: minY, width: max(12, maxX - minX), height: max(12, maxY - minY))
        }
    }

    private func hitTestAnnotation(at p: NSPoint) -> Int? {
        for idx in engine.items.indices.reversed() {
            if engine.items[idx].kind == .eraser { continue }
            if let b = annotationViewBounds(engine.items[idx]), b.insetBy(dx: -6, dy: -6).contains(p) {
                return idx
            }
        }
        return nil
    }

    // MARK: - 预览马赛克按需生成

    private func ensurePreviewMosaicIfNeeded(_ style: MosaicStyle) {
        if previewMosaicCache[style] != nil { return }
        let base = previewCG
        Task { @MainActor [weak self] in
            let img = await Task.detached(priority: .userInitiated) {
                AnnotationRenderer.styledMosaic(base, style: style)
            }.value
            guard let img else { return }
            self?.previewMosaicCache[style] = img
            self?.needsDisplay = true
        }
    }

    private static func makePreviewCGImage(from image: CGImage, maxDimension: Int) -> CGImage? {
        let w = image.width, h = image.height
        let maxSide = max(w, h)
        if maxSide <= maxDimension { return image }
        let scale = Double(maxDimension) / Double(maxSide)
        let nw = max(1, Int((Double(w) * scale).rounded()))
        let nh = max(1, Int((Double(h) * scale).rounded()))
        let cs = image.colorSpace ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil, width: nw, height: nh,
            bitsPerComponent: 8, bytesPerRow: 0,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return image }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: nw, height: nh))
        return ctx.makeImage() ?? image
    }
}

/// 顶部模式切换胶囊（适应全图 / 原宽滚动 + 像素尺寸读数）
private final class LongScreenshotModePillPanel: NSPanel {
    var onModeChange: ((LongScreenshotEditorMode) -> Void)?
    private let fitBtn = NSButton(title: "适应全图", target: nil, action: nil)
    private let scrollBtn = NSButton(title: "原宽滚动", target: nil, action: nil)
    private let dimLabel = NSTextField(labelWithString: "")

    init(pixelSize: CGSize, showToggle: Bool) {
        let w: CGFloat = showToggle ? 290 : 168
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: w, height: 34),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        self.level = .screenSaver + 2
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = true
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        self.worksWhenModal = true

        let root = NSView(frame: NSRect(x: 0, y: 0, width: w, height: 34))
        root.wantsLayer = true
        let tint = NSColor(srgbRed: 0.086, green: 0.086, blue: 0.114, alpha: 0.72)
        let host = GlassBackdrop.install(in: root, cornerRadius: 17, tintColor: tint).contentHost

        dimLabel.stringValue = "\(Int(pixelSize.width)) × \(Int(pixelSize.height)) px"
        dimLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        dimLabel.textColor = NSColor.white.withAlphaComponent(0.78)
        dimLabel.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 4, left: 10, bottom: 4, right: 10)
        stack.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(stack)

        if showToggle {
            configureTab(fitBtn, action: #selector(fitTapped))
            configureTab(scrollBtn, action: #selector(scrollTapped))
            stack.addArrangedSubview(fitBtn)
            stack.addArrangedSubview(scrollBtn)
            let sep = NSBox()
            sep.boxType = .separator
            sep.translatesAutoresizingMaskIntoConstraints = false
            sep.heightAnchor.constraint(equalToConstant: 16).isActive = true
            stack.addArrangedSubview(sep)
        }
        stack.addArrangedSubview(dimLabel)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            stack.topAnchor.constraint(equalTo: host.topAnchor),
            stack.bottomAnchor.constraint(equalTo: host.bottomAnchor),
        ])
        self.contentView = root
        setSelected(.fit)
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    private func configureTab(_ btn: NSButton, action: Selector) {
        btn.target = self
        btn.action = action
        btn.isBordered = false
        btn.wantsLayer = true
        btn.font = .systemFont(ofSize: 11.5, weight: .semibold)
        btn.layer?.cornerRadius = 11
        btn.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            btn.heightAnchor.constraint(equalToConstant: 24),
            btn.widthAnchor.constraint(equalToConstant: 66),
        ])
    }

    func setSelected(_ mode: LongScreenshotEditorMode) {
        let activeBG = NSColor(srgbRed: 0.04, green: 0.52, blue: 1.0, alpha: 0.90).cgColor
        fitBtn.layer?.backgroundColor = (mode == .fit) ? activeBG : nil
        fitBtn.contentTintColor = (mode == .fit) ? .white : NSColor.white.withAlphaComponent(0.75)
        scrollBtn.layer?.backgroundColor = (mode == .scrollWidth) ? activeBG : nil
        scrollBtn.contentTintColor = (mode == .scrollWidth) ? .white : NSColor.white.withAlphaComponent(0.75)
    }

    @objc private func fitTapped() { setSelected(.fit); onModeChange?(.fit) }
    @objc private func scrollTapped() { setSelected(.scrollWidth); onModeChange?(.scrollWidth) }
}

/// 长图编辑会话控制器
@MainActor
final class LongScreenshotEditorController {

    var onExportClipboard: ((CGImage) -> Void)?
    var onExportPin: ((CGImage, CGRect) -> Void)?
    var onExportSave: ((CGImage) -> Void)?
    var onFinished: (() -> Void)?
    var onFeedback: ((String) -> Void)?

    private var backdropPanel: LongScreenshotEditorPanel?
    private var scrollView: NSScrollView?
    private var canvasView: LongScreenshotCanvasView?
    private var toolbarPanel: ToolbarPanel?
    private var toolbarView: ToolbarView?
    private var modePillPanel: LongScreenshotModePillPanel?

    private var result: LongScreenshotResult?
    private weak var targetScreen: NSScreen?
    private var currentMode: LongScreenshotEditorMode = .fit
    private var activeTranslateTask: Task<Void, Never>?
    private var keyMonitor: Any?

    var isActive: Bool { backdropPanel != nil }

    func present(result: LongScreenshotResult, on screen: NSScreen) {
        teardown()
        self.result = result
        self.targetScreen = screen
        self.currentMode = .fit

        let panel = LongScreenshotEditorPanel(frame: screen.frame)
        panel.onKeyEvent = { [weak self] ev in
            self?.handleKeyDown(ev) ?? false
        }
        backdropPanel = panel

        let sv = NSScrollView(frame: .zero)
        sv.hasVerticalScroller = true
        sv.hasHorizontalScroller = false
        sv.autohidesScrollers = true
        sv.drawsBackground = false
        sv.borderType = .noBorder
        sv.wantsLayer = true
        sv.layer?.cornerRadius = 8
        sv.layer?.masksToBounds = true
        sv.layer?.borderWidth = 1
        sv.layer?.borderColor = NSColor.white.withAlphaComponent(0.20).cgColor
        scrollView = sv

        let canvas = LongScreenshotCanvasView(result: result)
        canvasView = canvas
        sv.documentView = canvas
        panel.contentView?.addSubview(sv)

        // 判断是否需要“适应全图 / 原宽滚动”切换（长图高于屏幕安全区时展示）
        let fitRect = LongScreenshotPolicy.editorFitCanvasRect(
            imagePointSize: CGSize(width: result.pointWidth, height: result.pointHeight),
            screenVisibleFrame: screen.visibleFrame
        )
        let isTall = result.pointHeight > fitRect.height + 16
        let modePill = LongScreenshotModePillPanel(
            pixelSize: CGSize(width: result.image.width, height: result.image.height),
            showToggle: isTall
        )
        modePill.onModeChange = { [weak self] mode in
            self?.switchMode(mode)
        }
        modePillPanel = modePill

        // 工具栏（100% 复用现有 ToolbarView / ToolbarPanel，隐藏长截图按钮防套娃）
        let barView = ToolbarView(frame: NSRect(origin: .zero, size: toolbarSize))
        barView.handlers = ToolbarView.Handlers(
            selectTool: { [weak canvas] kind in _ = canvas?.applyToolSelection(kind) },
            selectColor: { [weak canvas] idx in canvas?.colorIndex = idx },
            widthLive: { [weak canvas] v in canvas?.setWidth(v, live: true) },
            widthCommit: { [weak canvas] in canvas?.commitWidthEdit() },
            setArrowLine: { [weak canvas] b in canvas?.arrowAsLine = b },
            setRectEllipse: { [weak canvas] b in canvas?.rectAsEllipse = b },
            setMosaicRect: { [weak canvas] b in canvas?.mosaicRect = b },
            setMosaicStyle: { [weak canvas] s in canvas?.mosaicStyle = s },
            setEraserRect: { [weak canvas] b in canvas?.eraserRect = b },
            undo: { [weak canvas] in canvas?.undo() },
            redo: { [weak canvas] in canvas?.redo() },
            ocr: { [weak self] in self?.triggerOCR() },
            translate: { [weak self] in self?.triggerTranslate() },
            longScreenshot: {},
            pin: { [weak self] in self?.exportPin() },
            download: { [weak self] in self?.exportSave() },
            copy: { [weak self] in self?.exportClipboard() },
            cancel: { [weak self] in self?.cancel() }
        )
        toolbarView = barView

        canvas.onStateChanged = { [weak self] in self?.refreshToolbar() }
        canvas.onToolActivated = { [weak self, weak canvas] kind in
            guard let self, let canvas else { return }
            if let kind {
                self.toolbarView?.showOptions(for: kind, state: canvas.panelState(for: kind))
            } else {
                self.toolbarView?.closeOptions()
            }
        }
        canvas.onInlineEditingChanged = { [weak self, weak canvas] editing in
            if editing {
                self?.toolbarView?.closeOptions()
            } else if let kind = canvas?.tool, let canvas {
                self?.toolbarView?.showOptions(for: kind, state: canvas.panelState(for: kind))
            }
        }

        let barPanel = ToolbarPanel(contentView: barView)
        toolbarPanel = barPanel

        applyLayout(for: .fit)

        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        panel.addChildWindow(barPanel, ordered: .above)
        panel.addChildWindow(modePill, ordered: .above)
        barPanel.orderFrontRegardless()
        modePill.orderFrontRegardless()
        panel.makeFirstResponder(canvas)

        installKeyMonitor()
        refreshToolbar()
    }

    func switchMode(_ mode: LongScreenshotEditorMode) {
        guard currentMode != mode else { return }
        canvasView?.finishEditors(committing: true)
        currentMode = mode
        modePillPanel?.setSelected(mode)
        applyLayout(for: mode)
        refreshToolbar()
    }

    private func applyLayout(for mode: LongScreenshotEditorMode) {
        guard let result, let screen = targetScreen, let panel = backdropPanel,
              let sv = scrollView, let canvas = canvasView else { return }

        let vis = screen.visibleFrame
        let imgPtSize = CGSize(width: result.pointWidth, height: result.pointHeight)

        let globalViewport: CGRect
        let canvasSize: NSSize
        switch mode {
        case .fit:
            globalViewport = LongScreenshotPolicy.editorFitCanvasRect(imagePointSize: imgPtSize, screenVisibleFrame: vis)
            canvasSize = globalViewport.size
            sv.hasVerticalScroller = false
        case .scrollWidth:
            globalViewport = LongScreenshotPolicy.editorScrollViewportRect(imagePointSize: imgPtSize, screenVisibleFrame: vis)
            let h = (imgPtSize.height * (globalViewport.width / max(1, imgPtSize.width))).rounded()
            canvasSize = NSSize(width: globalViewport.width, height: max(globalViewport.height, h))
            sv.hasVerticalScroller = true
        }

        let localViewport = NSRect(
            x: globalViewport.minX - panel.frame.minX,
            y: globalViewport.minY - panel.frame.minY,
            width: globalViewport.width,
            height: globalViewport.height
        )
        sv.frame = localViewport
        canvas.frame = NSRect(origin: .zero, size: canvasSize)
        canvas.needsDisplay = true
        sv.contentView.scroll(to: .zero)
        sv.reflectScrolledClipView(sv.contentView)

        toolbarPanel?.snapTo(selectionGlobalRect: globalViewport, screenFrame: screen.frame)
        toolbarView?.repositionOptionsIfNeeded()

        if let pill = modePillPanel {
            let pw = pill.frame.width
            let ph = pill.frame.height
            let px = max(vis.minX + 12, min(globalViewport.midX - pw / 2, vis.maxX - pw - 12))
            let py = min(vis.maxY - ph - 8, globalViewport.maxY + 10)
            pill.setFrameOrigin(NSPoint(x: px, y: py))
        }
    }

    private func refreshToolbar() {
        guard let canvas = canvasView, let bar = toolbarView else { return }
        bar.refresh(
            tool: canvas.tool,
            colorIndex: canvas.colorIndex,
            strokeWidth: canvas.strokeWidth,
            canUndo: canvas.engine.canUndo,
            canRedo: canvas.engine.canRedo,
            arrowLine: canvas.arrowAsLine,
            rectEllipse: canvas.rectAsEllipse,
            mosaicRect: canvas.mosaicRect,
            mosaicStyle: canvas.mosaicStyle,
            eraserRect: canvas.eraserRect,
            isOCRMode: canvas.ocrMode != .inactive,
            isTranslateMode: canvas.translateMode != .inactive,
            showLongScreenshot: false
        )
    }

    // MARK: - OCR / 英译中

    private func triggerOCR() {
        guard let canvas = canvasView, let result else { return }
        if canvas.ocrMode != .inactive {
            canvas.exitOCR()
            return
        }
        canvas.exitTranslate()
        canvas.finishEditors(committing: true)
        canvas.tool = nil
        canvas.onToolActivated?(nil)
        canvas.ocrMode = .loading
        let annotations = canvas.engine.items
        let ptW = result.pointWidth
        let baseImg = result.image
        Task { @MainActor [weak self, weak canvas] in
            let lines = await Task.detached(priority: .userInitiated) {
                let target = Self.compositeImage(base: baseImg, annotations: annotations, pointWidth: ptW) ?? baseImg
                return ScreenshotOCRService.recognizeLines(in: target)
            }.value
            guard let self, self.isActive, let canvas, canvas.ocrMode == .loading else { return }
            if lines.isEmpty {
                canvas.ocrMode = .inactive
                canvas.showToast("未在长图中识别到文字")
            } else {
                canvas.ocrLines = lines
                canvas.ocrMode = .active
                canvas.showToast("点击/拖选文字 · ⌘C 复制全部")
            }
        }
    }

    private func triggerTranslate() {
        guard let canvas = canvasView, let result else { return }
        if canvas.translateMode != .inactive {
            activeTranslateTask?.cancel()
            activeTranslateTask = nil
            canvas.exitTranslate()
            return
        }
        let cachedOCR = (canvas.ocrMode == .active && !canvas.ocrLines.isEmpty) ? canvas.ocrLines : nil
        canvas.exitOCR()
        canvas.finishEditors(committing: true)
        canvas.tool = nil
        canvas.onToolActivated?(nil)
        canvas.translateMode = .loading

        let annotations = canvas.engine.items
        let ptW = result.pointWidth
        let baseImg = result.image
        activeTranslateTask?.cancel()
        activeTranslateTask = Task { @MainActor [weak self, weak canvas] in
            let outcome = await Task.detached(priority: .userInitiated) {
                let target = Self.compositeImage(base: baseImg, annotations: annotations, pointWidth: ptW) ?? baseImg
                if let cachedOCR {
                    return await ScreenshotTranslateService.translateStreaming(image: target, existingOCRLines: cachedOCR) { _, _, _ in }
                } else {
                    return await ScreenshotTranslateService.translateStreaming(image: target) { _, _, _ in }
                }
            }.value
            if Task.isCancelled { return }
            guard let self, self.isActive, let canvas, canvas.translateMode == .loading else { return }
            self.activeTranslateTask = nil
            switch outcome {
            case .success(let blocks):
                canvas.translateBlocks = blocks
                canvas.translateMode = .active
                canvas.showToast("单击段落复制 · Space 切换原文")
            case .empty:
                canvas.translateMode = .inactive
                canvas.showToast("未检测到英文内容")
            case .unsupportedOS:
                canvas.translateMode = .inactive
                canvas.showToast("离线翻译需 macOS 15.0 及以上")
            case .failed(let msg):
                canvas.translateMode = .inactive
                canvas.showToast(msg)
            case .needsLanguageDownload:
                let fb = self.onFeedback
                self.cancel()
                ScreenshotTranslateService.presentSystemLanguageDownload { ok in
                    fb?(ok ? "英译中语言包已就绪" : "请在「系统设置 → 通用 → 语言与地区 → 翻译语言」下载英语与简体中文")
                }
            }
        }
    }

    // MARK: - 导出（永远使用全分辨率原图）

    private func exportClipboard() {
        guard let result, let canvas = canvasView else { return }
        canvas.finishEditors(committing: true)
        let annotations = canvas.engine.items
        let base = result.image
        let ptW = result.pointWidth
        let cb = onExportClipboard
        let done = onFinished
        teardown()
        Task.detached(priority: .userInitiated) {
            let final = Self.compositeImage(base: base, annotations: annotations, pointWidth: ptW) ?? base
            await MainActor.run {
                cb?(final)
                done?()
            }
        }
    }

    private func exportSave() {
        guard let result, let canvas = canvasView else { return }
        canvas.finishEditors(committing: true)
        let annotations = canvas.engine.items
        let base = result.image
        let ptW = result.pointWidth
        let cb = onExportSave
        let done = onFinished
        teardown()
        Task.detached(priority: .userInitiated) {
            let final = Self.compositeImage(base: base, annotations: annotations, pointWidth: ptW) ?? base
            await MainActor.run {
                cb?(final)
                done?()
            }
        }
    }

    private func exportPin() {
        guard let result, let canvas = canvasView, let screen = targetScreen else { return }
        canvas.finishEditors(committing: true)
        let annotations = canvas.engine.items
        let base = result.image
        let ptW = result.pointWidth
        let pinRect = LongScreenshotPolicy.pinInitialRect(
            imagePointSize: CGSize(width: result.pointWidth, height: result.pointHeight),
            screenVisibleFrame: screen.visibleFrame
        )
        let cb = onExportPin
        let done = onFinished
        teardown()
        Task.detached(priority: .userInitiated) {
            let final = Self.compositeImage(base: base, annotations: annotations, pointWidth: ptW) ?? base
            await MainActor.run {
                cb?(final, pinRect)
                done?()
            }
        }
    }

    private func cancel() {
        let done = onFinished
        teardown()
        done?()
    }

    func teardown() {
        activeTranslateTask?.cancel()
        activeTranslateTask = nil
        if let m = keyMonitor { NSEvent.removeMonitor(m) }
        keyMonitor = nil

        toolbarView?.closeOptions()
        if let bp = toolbarPanel {
            bp.parent?.removeChildWindow(bp)
            bp.close()
        }
        toolbarPanel = nil
        toolbarView = nil

        if let pill = modePillPanel {
            pill.parent?.removeChildWindow(pill)
            pill.close()
        }
        modePillPanel = nil

        backdropPanel?.orderOut(nil)
        backdropPanel?.close()
        backdropPanel = nil
        scrollView = nil
        canvasView = nil
        result = nil
        targetScreen = nil
        DispatchQueue.global(qos: .utility).async {
            malloc_zone_pressure_relief(nil, 0)
        }
    }

    // MARK: - 键盘路由

    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.isActive else { return event }
            return self.handleKeyDown(event) ? nil : event
        }
    }

    private func handleKeyDown(_ event: NSEvent) -> Bool {
        guard let canvas = canvasView else { return false }
        let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])

        if event.keyCode == 53 { // Esc
            if toolbarView?.isOptionsPanelShown == true {
                toolbarView?.closeOptions()
            } else if canvas.isTextEditing {
                canvas.finishEditors(committing: false)
            } else if canvas.ocrMode != .inactive {
                canvas.exitOCR()
            } else if canvas.translateMode != .inactive {
                canvas.exitTranslate()
            } else {
                cancel()
            }
            return true
        }

        if canvas.isTextEditing { return false }

        if mods == .command && (event.charactersIgnoringModifiers == "z" || event.charactersIgnoringModifiers == "Z") {
            canvas.undo(); return true
        }
        if mods == [.command, .shift] && (event.charactersIgnoringModifiers == "z" || event.charactersIgnoringModifiers == "Z") {
            canvas.redo(); return true
        }
        if mods == .command && event.charactersIgnoringModifiers == "0" {
            switchMode(currentMode == .fit ? .scrollWidth : .fit)
            return true
        }
        if (event.keyCode == 51 || event.keyCode == 117) && mods.isEmpty {
            canvas.deleteSelectedOrTop(); return true
        }
        if mods == .command && (event.charactersIgnoringModifiers == "c" || event.charactersIgnoringModifiers == "C") {
            if canvas.ocrMode == .active { _ = canvas.copyOCRText(allIfNoSelection: true); return true }
            if canvas.translateMode == .active { _ = canvas.copyAllTranslatedText(); return true }
            exportClipboard(); return true
        }
        if mods == .command && (event.charactersIgnoringModifiers == "a" || event.charactersIgnoringModifiers == "A") {
            if canvas.ocrMode == .active { canvas.selectAllOCRText(); return true }
        }
        if event.keyCode == 49 && mods.isEmpty && canvas.translateMode == .active {
            canvas.translateShowOriginal.toggle()
            canvas.showToast(canvas.translateShowOriginal ? "当前：原文" : "当前：译文", duration: 1.0)
            return true
        }
        if (event.keyCode == 36 || event.keyCode == 76) && mods.isEmpty {
            if canvas.ocrMode == .active { _ = canvas.copyOCRText(allIfNoSelection: true); return true }
            if canvas.translateMode == .active { _ = canvas.copyAllTranslatedText(); return true }
            exportClipboard(); return true
        }
        return false
    }

    // MARK: - 全分辨率合成

    nonisolated private static func compositeImage(
        base: CGImage,
        annotations: [Annotation],
        pointWidth: CGFloat
    ) -> CGImage? {
        guard !annotations.isEmpty else { return base }
        var usedStyles = Set(annotations.filter { $0.kind == .mosaic }.map(\.mosaicStyle))
        if annotations.contains(where: { $0.kind == .callout }) { usedStyles.insert(.blur) }
        var mosaicMap: [MosaicStyle: CGImage] = [:]
        for s in usedStyles {
            if let img = AnnotationRenderer.styledMosaic(base, style: s) {
                mosaicMap[s] = img
            }
        }
        return AnnotationRenderer.composite(
            base: base,
            annotations: annotations,
            selectionPointWidth: max(1, pointWidth),
            mosaicImage: mosaicMap[.pixel] ?? mosaicMap.values.first,
            mosaicImages: mosaicMap
        )
    }
}
