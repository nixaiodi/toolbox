import AppKit

/// SelectionView 行内文字与注释气泡编辑器扩展（2026-12-07 从 SelectionView 拆分以保持主文件精简）。
/// 包含：单行文字标注创建/原位再编辑、多行注释气泡放置/自适应/翻转/原位再编辑。
extension SelectionView {

    // MARK: - 文字标注行内编辑（新建 + 原位再编辑）

    /// 在归一化锚点处弹出内嵌文字输入框（新建或原位再编辑）。
    func beginInlineTextEditor(at n: CGPoint,
                               initialText: String = "",
                               editID: UUID? = nil,
                               baseWidth: CGFloat? = nil,
                               baseColorIndex: Int? = nil) {
        finishTextEditor(committing: true)
        finishCalloutEditor(committing: true)
        let vp = viewPoint(fromNormalized: n)
        let width = min(280, bounds.width - vp.x - 10)
        guard width > 60 else { return }
        let drive = baseWidth ?? strokeWidth
        let effectiveColor = baseColorIndex ?? colorIndex
        editingTextID = editID
        editingTextColorIndex = effectiveColor

        let fontSize = max(9, drive * 3.6)   // 与渲染公式同源
        let font = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
        let textColor = NSColor(cgColor: Palette.cgColor(effectiveColor)) ?? .white
        let ed = CalloutEditorView(frame: NSRect(x: vp.x, y: max(bounds.minY + 6, vp.y - 30),
                                                 width: width, height: 28))
        ed.baseDriveWidth = drive
        ed.singleLineMode = true             // 文字标注=单行（渲染器按单行 CTLine 绘制）
        ed.font = font
        ed.textColor = textColor
        ed.insertionPointColor = textColor
        ed.isRichText = false
        ed.drawsBackground = false           // 无底框：所见即所得，字号缩放无框体违和
        ed.typingAttributes = [.font: font, .foregroundColor: textColor]
        ed.textContainerInset = NSSize(width: 2, height: 2)
        ed.textContainer?.lineFragmentPadding = 0
        ed.string = initialText
        if !initialText.isEmpty {
            ed.setSelectedRange(NSRange(location: (initialText as NSString).length, length: 0))
        }
        ed.onCommit = { [weak self] in self?.finishTextEditor(committing: true) }
        ed.onCancel = { [weak self] in self?.finishTextEditor(committing: false) }
        ed.onTextChange = { [weak self] in self?.autoFitTextEditor() }
        addSubview(ed)
        activeTextEditor = ed
        window?.makeFirstResponder(ed)       // 自己即编辑器，无 field editor 中转
        // 锚定视觉左上角：在 vp.y 处直接对齐文本顶边
        let lineBox = max(1.02 * fontSize, fontSize + max(fontSize * 0.14, 1))
        let initH = lineBox + ed.textContainerInset.height * 2 + 2
        ed.frame = NSRect(x: vp.x, y: max(bounds.minY + 6, vp.y - initH + 2),
                          width: width, height: initH)
        autoFitTextEditor()
        notifyInlineEditing()
        needsDisplay = true
    }

    /// 原位再编辑已提交的文字标注（保持位置、字号、颜色不丢失）
    func beginTextEdit(index: Int) {
        finishCalloutEditor(committing: true)
        finishTextEditor(committing: true)
        guard engine.items.indices.contains(index),
              engine.items[index].kind == .text,
              let anchor = engine.items[index].points.first else { return }
        let ann = engine.items[index]
        selectedIndex = index
        selectedID = ann.id
        selectionAutoSelected = false
        beginInlineTextEditor(at: anchor,
                              initialText: ann.text ?? "",
                              editID: ann.id,
                              baseWidth: ann.width,
                              baseColorIndex: ann.colorIndex)
    }

    /// 文字编辑框内容自适应：测量 = CalloutLayout.textSize（Core Text），锚定左上角生长。
    func autoFitTextEditor() {
        guard let ed = activeTextEditor, let font = ed.font else { return }
        let live = ed.string                 // NSTextView 自身文本，IME 组字中直接可见
        let fs = font.pointSize
        var f = ed.frame
        let maxW = max(60, bounds.width - f.minX - 10)
        let t = CalloutLayout.textSize(text: live.isEmpty ? " " : live,
                                       fontSize: fs, maxWidth: .greatestFiniteMagnitude)
        let insetW = ed.textContainerInset.width * 2
        let newW = min(maxW, max(40, ceil(t.width) + insetW + 4))
        if abs(newW - f.width) > 0.5 { f.size.width = newW }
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

    /// 结束文字行内编辑：committing=false 丢弃；新建=Add，再编辑=Replace，编辑态清空=Remove。
    func finishTextEditor(committing: Bool, announceSelection: Bool = true) {
        guard let ed = activeTextEditor else { return }
        activeTextEditor = nil
        let editID = editingTextID
        let commitColor = editingTextColorIndex ?? colorIndex
        editingTextID = nil
        editingTextColorIndex = nil
        notifyInlineEditing()
        let text = committing ? ed.string.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        let origin = ed.frame.origin
        let ref = confirmedRect ?? bounds
        // 反解左上角锚点（若为原位编辑且未换位，沿用原始锚点避免微像素偏移）
        let n = CGPoint(x: (origin.x - ref.minX) / max(ref.width, 1),
                        y: 1 - ((origin.y + ed.frame.height - 2) - ref.minY) / max(ref.height, 1))
        ed.removeFromSuperview()
        if window?.firstResponder === ed {
            window?.makeFirstResponder(self)
        }
        guard committing else {
            overlayDirty = true
            needsDisplay = true
            return
        }
        if let idx = editID.flatMap({ id in engine.items.firstIndex { $0.id == id } }) {
            if text.isEmpty {
                engine.perform(RemoveAnnotationCommand(engine.items[idx]))
                selectedIndex = nil
                selectionAutoSelected = false
                changed()
                return
            }
            var updated = engine.items[idx]
            updated.text = text
            updated.colorIndex = commitColor
            updated.width = ed.baseDriveWidth
            engine.perform(ReplaceAnnotationCommand(old: engine.items[idx], new: updated))
            changed()
            return
        }
        guard !text.isEmpty else {
            overlayDirty = true
            needsDisplay = true
            return
        }
        engine.perform(AddAnnotationCommand(Annotation(
            kind: .text, points: [n], colorIndex: commitColor,
            width: ed.baseDriveWidth, text: text)))
        autoSelectJustDrawn(announce: announceSelection)
        changed()
    }

    /// 行内编辑器是否正占据 idx 引用标注的视觉（选中虚线让位给编辑器本体）
    func isEditingCallout(at idx: Int) -> Bool {
        guard activeCalloutEditor != nil else { return false }
        if editingCalloutIndex == nil { return true }
        return editingCalloutIndex == idx
            && engine.items.indices.contains(idx)
            && engine.items[idx].id == editingCalloutID
    }

    // MARK: - 注释气泡行内编辑（F4-9；方案④小尾巴+内容自适应）

    /// 放置模式：点击锚点 → 智能选边一次定死。
    func beginCalloutPlacement(at n: CGPoint) {
        finishCalloutEditor(committing: true)
        finishTextEditor(committing: true)
        guard let sel = confirmedRect else { return }
        pendingCalloutAnchor = n
        let fontSize = CalloutLayout.fontSize(strokeWidth: strokeWidth)
        let anchorV = viewPoint(fromNormalized: n)
        let probe = CalloutLayout.boxSize(text: "批注内容示例",
                                          fontSize: fontSize,
                                          maxWidth: max(120, sel.width * 0.45))
        pendingCalloutSide = CalloutLayout.smartSide(anchorView: anchorV,
                                                     boxSize: probe, selectionBounds: sel)
        editingCalloutIndex = nil
        editingCalloutID = nil
        editingCalloutColorIndex = nil
        spawnCalloutEditor(anchor: n, text: "")
    }

    /// 编辑模式：原位回填——编辑器直接落在冻结的框位上，绝不重算跳位。
    func beginCalloutEdit(index: Int) {
        finishCalloutEditor(committing: true)
        finishTextEditor(committing: true)
        guard engine.items.indices.contains(index), engine.items[index].kind == .callout,
              engine.items[index].points.count >= 2 else { return }
        let ann = engine.items[index]
        pendingCalloutAnchor = ann.points[0]
        pendingCalloutSide = derivedCalloutSide(of: ann)
        editingCalloutIndex = index
        editingCalloutID = ann.id
        editingCalloutColorIndex = ann.colorIndex
        selectedIndex = index
        selectedID = ann.id
        selectionAutoSelected = false
        spawnCalloutEditor(anchor: ann.points[0], text: ann.text ?? "",
                           initialFrame: calloutBoxViewRect(ann),
                           baseWidth: ann.width,
                           baseColorIndex: ann.colorIndex)
    }

    /// 由存量几何推导尾巴方位（框中心相对锚点，y 向上坐标系），仅用于生长方向，不用于重定位。
    func derivedCalloutSide(of ann: Annotation) -> CalloutLayout.Side {
        guard ann.points.count >= 2 else { return .right }
        let boxRect = calloutBoxViewRect(ann)
        let anchorV = viewPoint(fromNormalized: ann.points[0])
        return CalloutLayout.derivedSide(anchor: anchorV, boxRect: boxRect, isYUp: true)
    }

    /// 生成注释气泡编辑器
    private func spawnCalloutEditor(anchor: CGPoint, text: String,
                                    initialFrame: NSRect? = nil,
                                    baseWidth: CGFloat? = nil,
                                    baseColorIndex: Int? = nil) {
        guard let sel = confirmedRect else { return }
        let drive = baseWidth ?? strokeWidth
        let effectiveColor = baseColorIndex ?? colorIndex
        editingCalloutColorIndex = effectiveColor
        let fontSize = CalloutLayout.fontSize(strokeWidth: drive)
        let anchorV = viewPoint(fromNormalized: anchor)
        let side = pendingCalloutSide
        let maxW = CalloutLayout.availableWidth(for: side, anchorView: anchorV, selectionBounds: sel)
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
        let textColor = CalloutLayout.textColor(paletteIndex: effectiveColor)
        ed.textColor = textColor
        ed.insertionPointColor = textColor
        ed.isRichText = false
        ed.drawsBackground = false
        ed.typingAttributes = [.font: ed.font!, .foregroundColor: textColor]
        ed.wantsLayer = true
        // 框体+尾巴统一由 SelectionView.drawCalloutTailPreview 使用共享液态玻璃逻辑绘制，
        // 编辑器保持透明以做到所见即所得，同时从根源杜绝「框体消失、只剩箭头」的状态分裂。
        ed.layer?.backgroundColor = nil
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
        ed.string = text
        if !text.isEmpty {
            ed.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
        }
        ed.onCommit = { [weak self] in self?.finishCalloutEditor(committing: true) }
        ed.onCancel = { [weak self] in self?.finishCalloutEditor(committing: false) }
        ed.onTextChange = { [weak self] in self?.autoFitCalloutEditor() }
        ed.onEmptyBoxClick = { [weak self] in self?.flipPendingCallout() }
        addSubview(ed)
        activeCalloutEditor = ed
        autoFitCalloutEditor()
        window?.makeFirstResponder(ed)
        notifyInlineEditing()
        needsDisplay = true
    }

    /// 内容自适应（红点中心化定位，Core Text 唯一真源测量）
    func autoFitCalloutEditor() {
        guard let ed = activeCalloutEditor, let anchorN = pendingCalloutAnchor,
              let sel = confirmedRect else { return }
        let fontSize = CalloutLayout.fontSize(strokeWidth: ed.baseDriveWidth)
        let anchorV = viewPoint(fromNormalized: anchorN)
        let side = pendingCalloutSide
        let maxW = CalloutLayout.availableWidth(for: side, anchorView: anchorV, selectionBounds: sel)
        let vPad = CalloutLayout.vPadding(fontSize: fontSize)
        let hPad = CalloutLayout.hPadding(fontSize: fontSize)
        guard let tc = ed.textContainer, let lm = ed.layoutManager else { return }
        let ctSize = CalloutLayout.boxSize(text: ed.string, fontSize: fontSize, maxWidth: maxW)
        tc.containerSize = NSSize(width: max(24, ctSize.width - hPad * 2), height: .greatestFiniteMagnitude)
        lm.ensureLayout(for: tc)
        let usedH = lm.usedRect(for: tc).height
        var h = max(ctSize.height, min(ceil(usedH) + vPad * 2 + 1, ctSize.height + 8))
        h = min(h, max(30, sel.height - CalloutLayout.boundsInset * 2))
        let size = CGSize(width: ctSize.width, height: h)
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

    /// 翻转待放置/编辑中注释的方位（水平 right⇄left，垂直 top⇄bottom）
    func flipPendingCallout() {
        guard activeCalloutEditor != nil else { return }
        switch pendingCalloutSide {
        case .right:    pendingCalloutSide = .left
        case .left:     pendingCalloutSide = .right
        case .top:      pendingCalloutSide = .bottom
        case .bottom:   pendingCalloutSide = .top
        }
        autoFitCalloutEditor()
        if let ed = activeCalloutEditor {
            window?.makeFirstResponder(ed)
            ed.setSelectedRange(NSRange(location: (ed.string as NSString).length, length: 0))
        }
    }

    /// 结束注释编辑：committing=false 丢弃；提交非空文本入库（放置=Add，编辑=Replace，清空=Delete）。
    @discardableResult
    func finishCalloutEditor(committing: Bool, announceSelection: Bool = true) -> Bool {
        guard let ed = activeCalloutEditor else { return false }
        activeCalloutEditor = nil
        notifyInlineEditing()
        let text = ed.string.trimmingCharacters(in: .whitespacesAndNewlines)
        let anchor = pendingCalloutAnchor
        let editID = editingCalloutID
        let commitColor = editingCalloutColorIndex ?? colorIndex
        pendingCalloutAnchor = nil
        pendingCalloutSide = .right
        editingCalloutIndex = nil
        editingCalloutID = nil
        editingCalloutColorIndex = nil
        ed.removeFromSuperview()
        if window?.firstResponder === ed { window?.makeFirstResponder(self) }
        // 无条件触发重绘（含 Esc 取消、空文本直接切工具/点别处丢弃场景），
        // 避免仅靠子视图移除触发的局部脏矩形重绘遗留边框外的小尾巴箭头残影。
        overlayDirty = true
        needsDisplay = true
        guard committing, let anchor else { return true }
        let boxSize = ed.frame.size
        let topLeftView = NSPoint(x: ed.frame.origin.x, y: ed.frame.origin.y + ed.frame.height)
        let originN = normalized(topLeftView)
        if let idx = editID.flatMap({ id in engine.items.firstIndex { $0.id == id } }) {
            if text.isEmpty {
                engine.perform(RemoveAnnotationCommand(engine.items[idx]))
                changed()
                return true
            }
            var newAnn = engine.items[idx]
            newAnn.points = [anchor, originN]
            newAnn.text = text
            newAnn.colorIndex = commitColor
            newAnn.width = ed.baseDriveWidth
            newAnn.calloutBoxSize = boxSize
            engine.perform(ReplaceAnnotationCommand(old: engine.items[idx], new: newAnn))
        } else {
            guard !text.isEmpty else { return true }
            engine.perform(AddAnnotationCommand(Annotation(
                kind: .callout, points: [anchor, originN], colorIndex: commitColor,
                width: ed.baseDriveWidth, calloutBoxSize: boxSize, text: text)))
            autoSelectJustDrawn(announce: announceSelection)
        }
        changed()
        return true
    }

    // MARK: - 注释几何辅助

    func calloutAnchorViewPoint(_ anchorN: CGPoint) -> NSPoint {
        viewPoint(fromNormalized: anchorN)
    }

    func calloutAnchorDotViewRect(_ anchorN: CGPoint, fontSize: CGFloat = 18) -> NSRect {
        let c = calloutAnchorViewPoint(anchorN)
        let r = CalloutLayout.dotRadius(fontSize: fontSize) + 5
        return NSRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)
    }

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
        let topLeft = viewPoint(fromNormalized: ann.points[1])
        return NSRect(x: topLeft.x, y: topLeft.y - size.height, width: size.width, height: size.height)
    }
}

/// 注释气泡与文字行内编辑器（NSTextView 子类）：回车提交、⇧回车换行（多行气泡）、Esc 取消、IME 组字让路。
final class CalloutEditorView: NSTextView {
    var onCommit: (() -> Void)?
    var onCancel: (() -> Void)?
    var onTextChange: (() -> Void)?
    var onEmptyBoxClick: (() -> Void)?
    /// 单行模式（文字标注复用本编辑器）：⇧回车同样提交、粘贴自动剥离换行
    var singleLineMode = false
    /// 字号驱动线宽（编辑中随滑条/滚轮联动；提交时写回 Annotation.width）
    var baseDriveWidth: CGFloat = 4

    override func keyDown(with event: NSEvent) {
        if hasMarkedText() { super.keyDown(with: event); return }
        switch event.keyCode {
        case 36, 76:
            if event.modifierFlags.contains(.shift), !singleLineMode {
                insertNewlineIgnoringFieldEditor(nil)
            } else {
                onCommit?()
            }
        case 53: onCancel?()
        default: super.keyDown(with: event)
        }
    }

    override func mouseDown(with event: NSEvent) {
        if string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let handler = onEmptyBoxClick {
            handler()
            return
        }
        super.mouseDown(with: event)
    }

    override func didChangeText() {
        super.didChangeText()
        if singleLineMode {
            let s = string
            if s.contains("\n") || s.contains("\r") {
                let cleaned = s.components(separatedBy: CharacterSet.newlines).joined()
                string = cleaned
                setSelectedRange(NSRange(location: (cleaned as NSString).length, length: 0))
            }
        }
        onTextChange?()
    }
}
