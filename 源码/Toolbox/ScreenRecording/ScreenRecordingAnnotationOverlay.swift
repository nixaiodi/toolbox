// Copyright 2026 Toolbox. All rights reserved.
//
// ScreenRecordingAnnotationOverlay.swift
// 录屏期实时批注覆盖层与悬浮胶囊工具条（仅录屏开启批注时创建，退出/结束即 0 驻留销毁）。
// - 覆盖画布窗：level 23（避开 MC 2..19 且低于菜单栏 24）、hasShadow = false、CAShapeLayer 矢量渲染（静止 0% CPU）
// - 悬浮工具条：level 24、hasShadow = false、不加入录制白名单、支持拖动与 WindowBackingScale 多屏缩放同步
// - 本地 Esc：绘制态下有笔迹切穿透、无笔迹退出批注；绝不注册全局 Esc，绝不误停录屏

import AppKit
import Carbon.HIToolbox
import QuartzCore

// MARK: - 0. 仅批注绘制态生效的临时 Esc Carbon 热键（切穿透/退出即刻注销，绝不常驻）

private final class AnnotationEscHotkeyGuard {
    private static let signature: OSType = 0x5442_414E // 'TBAN'
    private static let escID: UInt32 = 1

    private var escRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    private static weak var activeInstance: AnnotationEscHotkeyGuard?

    var onEsc: (@MainActor () -> Void)?
    var isRegistered: Bool { escRef != nil }

    @discardableResult
    func register() -> Bool {
        guard escRef == nil else { return true }
        Self.activeInstance = self

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, _ in
                var hotKeyID = EventHotKeyID()
                let err = GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotKeyID
                )
                guard err == noErr,
                      hotKeyID.signature == AnnotationEscHotkeyGuard.signature,
                      hotKeyID.id == AnnotationEscHotkeyGuard.escID else {
                    return OSStatus(eventNotHandledErr)
                }
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        AnnotationEscHotkeyGuard.activeInstance?.onEsc?()
                    }
                }
                return noErr
            },
            1,
            &eventType,
            nil,
            &handlerRef
        )
        guard status == noErr else {
            handlerRef = nil
            Self.activeInstance = nil
            Logger.warning("批注绘制态临时 Esc 热键安装处理器失败: \(status)", module: "ScreenRecording")
            return false
        }

        let keyID = EventHotKeyID(signature: Self.signature, id: Self.escID)
        let regStatus = RegisterEventHotKey(
            53, // kVK_Escape
            0,
            keyID,
            GetApplicationEventTarget(),
            0,
            &escRef
        )
        if regStatus == noErr {
            Logger.info("批注绘制态已注册临时 Esc 热键（'TBAN'）", module: "ScreenRecording")
            return true
        }
        if let h = handlerRef {
            RemoveEventHandler(h)
            handlerRef = nil
        }
        escRef = nil
        Self.activeInstance = nil
        Logger.warning("批注绘制态临时 Esc 热键注册失败: \(regStatus)（将回退本地键监听）", module: "ScreenRecording")
        return false
    }

    func unregister() {
        let hadAny = (escRef != nil || handlerRef != nil)
        if let r = escRef {
            UnregisterEventHotKey(r)
            escRef = nil
        }
        if let h = handlerRef {
            RemoveEventHandler(h)
            handlerRef = nil
        }
        if Self.activeInstance === self {
            Self.activeInstance = nil
        }
        if hadAny {
            Logger.info("批注临时 Esc 热键已注销（'TBAN'）", module: "ScreenRecording")
        }
    }

    deinit {
        if let r = escRef { UnregisterEventHotKey(r); escRef = nil }
        if let h = handlerRef { RemoveEventHandler(h); handlerRef = nil }
        if Self.activeInstance === self { Self.activeInstance = nil }
    }
}

// MARK: - 1. 录屏批注总控

@MainActor
final class ScreenRecordingAnnotationController {

    private(set) var isOpen: Bool = false
    private(set) var isPassThrough: Bool = false

    /// 仅包含层级 23 的画布覆盖窗窗口号（可被 SCStream 放行录进成片）
    var activeOverlayWindowNumbers: [Int] {
        guard let num = overlayPanel?.windowNumber, num > 0 else { return [] }
        return [num]
    }

    /// 仅包含层级 24 的悬浮工具条（及展开中的二级选项面板）窗口号，绝不放行进录制画面
    var activeToolbarWindowNumbers: [Int] {
        toolbarPanel?.excludedWindowNumbers ?? []
    }

    /// 可见性变化回调：(需放行录制的覆盖窗 IDs, 需排除的工具条 IDs)
    var onWindowVisibilityChanged: ((_ includedOverlayWindowNumbers: [Int], _ excludedToolbarWindowNumbers: [Int]) -> Void)?

    private var canvasState = AnnotationCanvasState()
    private var overlayPanel: ScreenRecordingAnnotationOverlayPanel?
    private var toolbarPanel: ScreenRecordingAnnotationToolbarPanel?
    private var localKeyMonitor: Any?
    private let escHotkeyGuard = AnnotationEscHotkeyGuard()
    private var currentHotkeyHint: String = "⌃⌥D"

    /// 切换批注状态：未开 → 开（绘制态）；已开且穿透 → 切回绘制态；已开且绘制态 → 退出销毁
    func toggle(on screen: NSScreen, overlayFrame: CGRect? = nil, hotkeyHint: String = "⌃⌥D") {
        currentHotkeyHint = hotkeyHint
        if !isOpen {
            open(on: screen, overlayFrame: overlayFrame, hotkeyHint: hotkeyHint)
        } else if isPassThrough {
            setPassThrough(false)
        } else {
            tearDown()
        }
    }

    /// 彻底销毁覆盖窗 / 工具条 / 本地键监听并清空画布（0 驻留）
    func tearDown() {
        let shouldNotify = isOpen || overlayPanel != nil || toolbarPanel != nil
        escHotkeyGuard.onEsc = nil
        escHotkeyGuard.unregister()
        removeLocalKeyMonitor()

        isOpen = false
        isPassThrough = false

        overlayPanel?.tearDown()
        overlayPanel = nil

        toolbarPanel?.tearDown()
        toolbarPanel = nil

        canvasState.clearAll()

        if shouldNotify {
            onWindowVisibilityChanged?([], [])
        }
    }

    private func open(on screen: NSScreen, overlayFrame: CGRect?, hotkeyHint: String) {
        tearDownSilentIfNeeded()

        let targetFrame = (overlayFrame ?? screen.frame).standardized
        guard targetFrame.width >= 20, targetFrame.height >= 20 else { return }

        let overlay = ScreenRecordingAnnotationOverlayPanel(
            contentRect: targetFrame,
            screen: screen,
            stateProvider: { [weak self] in self?.canvasState },
            onBeginStroke: { [weak self] point in
                self?.toolbarPanel?.closeOptionsIfShown()
                self?.canvasState.beginStroke(at: point)
            },
            onDragPoint: { [weak self] point in
                guard let self else { return false }
                return self.canvasState.appendPoint(point)
            },
            onFinishStroke: { [weak self] in
                guard let self else { return (nil, nil) }
                let outcome = self.canvasState.finishStroke()
                self.syncToolbarState()
                return outcome
            },
            onCancelDraft: { [weak self] in
                self?.canvasState.cancelDraft()
            }
        )

        let toolbar = ScreenRecordingAnnotationToolbarPanel(
            screen: screen,
            anchorRect: targetFrame,
            hotkeyHint: hotkeyHint,
            onSelectTool: { [weak self] tool in
                guard let self else { return }
                self.canvasState.activeTool = tool
                if self.isPassThrough { self.setPassThrough(false) }
                self.syncToolbarState()
            },
            onSelectColor: { [weak self] color in
                guard let self else { return }
                self.canvasState.activeColor = color
                if self.isPassThrough { self.setPassThrough(false) }
                self.syncToolbarState()
            },
            onSelectWidth: { [weak self] width in
                guard let self else { return }
                self.canvasState.activeWidth = width
                if self.isPassThrough { self.setPassThrough(false) }
                self.syncToolbarState()
            },
            onTogglePassThrough: { [weak self] in
                guard let self else { return }
                self.setPassThrough(!self.isPassThrough)
            },
            onUndo: { [weak self] in
                self?.performUndo()
            },
            onClear: { [weak self] in
                self?.performClear()
            },
            onClose: { [weak self] in
                self?.tearDown()
            }
        )

        self.overlayPanel = overlay
        self.toolbarPanel = toolbar
        toolbar.onAuxWindowVisibilityChanged = { [weak self] in
            guard let self else { return }
            self.onWindowVisibilityChanged?(self.activeOverlayWindowNumbers, self.activeToolbarWindowNumbers)
        }
        self.isOpen = true
        self.isPassThrough = false

        overlay.setPassThrough(false)
        syncToolbarState()
        installLocalKeyMonitor()
        escHotkeyGuard.onEsc = { [weak self] in
            self?.handleEscPressed()
        }
        escHotkeyGuard.register()

        overlay.orderFrontRegardless()
        toolbar.orderFrontRegardless()
        WindowBackingScale.apply(overlay, for: screen)
        WindowBackingScale.apply(toolbar, for: screen)

        onWindowVisibilityChanged?(activeOverlayWindowNumbers, activeToolbarWindowNumbers)
    }

    private func tearDownSilentIfNeeded() {
        escHotkeyGuard.onEsc = nil
        escHotkeyGuard.unregister()
        removeLocalKeyMonitor()
        overlayPanel?.tearDown()
        overlayPanel = nil
        toolbarPanel?.tearDown()
        toolbarPanel = nil
        canvasState.clearAll()
        isOpen = false
        isPassThrough = false
    }

    private func setPassThrough(_ passThrough: Bool) {
        guard isOpen else { return }
        if passThrough {
            toolbarPanel?.closeOptionsIfShown()
            escHotkeyGuard.unregister()
            canvasState.cancelDraft()
            overlayPanel?.cancelActiveDraftPreview()
        }
        isPassThrough = passThrough
        overlayPanel?.setPassThrough(passThrough)
        if !passThrough {
            escHotkeyGuard.onEsc = { [weak self] in
                self?.handleEscPressed()
            }
            escHotkeyGuard.register()
        }
        syncToolbarState()
    }

    private func handleEscPressed() {
        guard isOpen, !isPassThrough else { return }
        if canvasState.isEmpty {
            tearDown()
        } else {
            setPassThrough(true)
        }
    }

    private func performUndo() {
        guard let removed = canvasState.undo() else { return }
        overlayPanel?.removeStrokeLayer(id: removed.id)
        syncToolbarState()
    }

    private func performClear() {
        guard !canvasState.isEmpty else { return }
        canvasState.clearAll()
        overlayPanel?.removeAllStrokeLayers()
        syncToolbarState()
    }

    private func syncToolbarState() {
        toolbarPanel?.updateState(
            tool: canvasState.activeTool,
            color: canvasState.activeColor,
            width: canvasState.activeWidth,
            isPassThrough: isPassThrough,
            canUndoOrClear: !canvasState.isEmpty,
            hotkeyHint: currentHotkeyHint
        )
    }

    private func installLocalKeyMonitor() {
        removeLocalKeyMonitor()
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.isOpen, !self.isPassThrough else {
                return event
            }
            // Esc：若临时 Carbon 热键未激活则由此处兜底（有笔迹切穿透态，无笔迹退出批注）
            if event.keyCode == 53 && !self.escHotkeyGuard.isRegistered {
                self.handleEscPressed()
                return nil
            }
            // ⌘Z：局部便捷撤销
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if event.keyCode == 6 && flags == [.command] && !self.canvasState.isEmpty {
                self.performUndo()
                return nil
            }
            return event
        }
    }

    private func removeLocalKeyMonitor() {
        if let monitor = localKeyMonitor {
            NSEvent.removeMonitor(monitor)
            localKeyMonitor = nil
        }
    }
}

// MARK: - 2. 层级 23 批注画布覆盖窗（CAShapeLayer 矢量渲染）

@MainActor
final class ScreenRecordingAnnotationOverlayPanel: NSPanel, NSWindowDelegate {

    private let canvasView: AnnotationCanvasView

    init(
        contentRect: CGRect,
        screen: NSScreen,
        stateProvider: @escaping () -> AnnotationCanvasState?,
        onBeginStroke: @escaping (CGPoint) -> Void,
        onDragPoint: @escaping (CGPoint) -> Bool,
        onFinishStroke: @escaping () -> (added: AnnotationStroke?, evictedID: UUID?),
        onCancelDraft: @escaping () -> Void
    ) {
        let view = AnnotationCanvasView(
            frame: NSRect(origin: .zero, size: contentRect.size),
            backingScale: max(1.0, screen.backingScaleFactor),
            stateProvider: stateProvider,
            onBeginStroke: onBeginStroke,
            onDragPoint: onDragPoint,
            onFinishStroke: onFinishStroke,
            onCancelDraft: onCancelDraft
        )
        self.canvasView = view

        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        self.level = NSWindow.Level(rawValue: 23)
        self.hasShadow = false
        self.isOpaque = false
        self.backgroundColor = .clear
        self.ignoresMouseEvents = false
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle, .stationary]
        self.contentView = view
        self.delegate = self
        WindowBackingScale.apply(self, for: screen)
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func setPassThrough(_ passThrough: Bool) {
        self.ignoresMouseEvents = passThrough
        canvasView.setPassThrough(passThrough)
        invalidateCursorRects(for: canvasView)
    }

    func cancelActiveDraftPreview() {
        canvasView.cancelActiveDraftPreview()
    }

    func removeStrokeLayer(id: UUID) {
        canvasView.removeStrokeLayer(id: id)
    }

    func removeAllStrokeLayers() {
        canvasView.removeAllStrokeLayers()
    }

    func tearDown() {
        delegate = nil
        canvasView.removeAllStrokeLayers()
        orderOut(nil)
        close()
    }

    func windowDidChangeScreen(_ notification: Notification) {
        let targetScreen = self.screen
        WindowBackingScale.apply(self, for: targetScreen)
        if let scale = targetScreen?.backingScaleFactor {
            canvasView.updateBackingScale(scale)
        }
    }
}

private final class AnnotationCanvasView: NSView {

    private var backingScale: CGFloat
    private let stateProvider: () -> AnnotationCanvasState?
    private let onBeginStroke: (CGPoint) -> Void
    private let onDragPoint: (CGPoint) -> Bool
    private let onFinishStroke: () -> (added: AnnotationStroke?, evictedID: UUID?)
    private let onCancelDraft: () -> Void

    private var strokeLayers: [(id: UUID, layer: CAShapeLayer)] = []
    private let previewLayer = CAShapeLayer()
    private var isPassThrough = false
    private var isDragging = false

    init(
        frame: NSRect,
        backingScale: CGFloat,
        stateProvider: @escaping () -> AnnotationCanvasState?,
        onBeginStroke: @escaping (CGPoint) -> Void,
        onDragPoint: @escaping (CGPoint) -> Bool,
        onFinishStroke: @escaping () -> (added: AnnotationStroke?, evictedID: UUID?),
        onCancelDraft: @escaping () -> Void
    ) {
        self.backingScale = backingScale
        self.stateProvider = stateProvider
        self.onBeginStroke = onBeginStroke
        self.onDragPoint = onDragPoint
        self.onFinishStroke = onFinishStroke
        self.onCancelDraft = onCancelDraft
        super.init(frame: frame)

        wantsLayer = true
        layer?.masksToBounds = true
        layer?.contentsScale = backingScale
        // 绘制态使用 0.01 微透明底色确保 WindowServer 精确拦截鼠标，肉眼与成片均不可见
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.01).cgColor

        previewLayer.fillColor = nil
        previewLayer.lineCap = .round
        previewLayer.lineJoin = .round
        previewLayer.contentsScale = backingScale
        layer?.addSublayer(previewLayer)
    }

    required init?(coder: NSCoder) { return nil }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        discardCursorRects()
        if !isPassThrough {
            addCursorRect(bounds, cursor: .crosshair)
        }
    }

    func setPassThrough(_ passThrough: Bool) {
        isPassThrough = passThrough
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.backgroundColor = passThrough
            ? NSColor.clear.cgColor
            : NSColor.black.withAlphaComponent(0.01).cgColor
        CATransaction.commit()
    }

    func updateBackingScale(_ scale: CGFloat) {
        let safeScale = max(1.0, scale)
        backingScale = safeScale
        layer?.contentsScale = safeScale
        previewLayer.contentsScale = safeScale
        for item in strokeLayers {
            item.layer.contentsScale = safeScale
        }
    }

    func cancelActiveDraftPreview() {
        isDragging = false
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        previewLayer.path = nil
        CATransaction.commit()
    }

    func removeStrokeLayer(id: UUID) {
        guard let idx = strokeLayers.firstIndex(where: { $0.id == id }) else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        strokeLayers[idx].layer.removeFromSuperlayer()
        CATransaction.commit()
        strokeLayers.remove(at: idx)
    }

    func removeAllStrokeLayers() {
        cancelActiveDraftPreview()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for item in strokeLayers {
            item.layer.removeFromSuperlayer()
        }
        CATransaction.commit()
        strokeLayers.removeAll(keepingCapacity: false)
    }

    override func mouseDown(with event: NSEvent) {
        guard !isPassThrough else { return }
        let p = convert(event.locationInWindow, from: nil)
        isDragging = true
        onBeginStroke(p)
        syncPreviewLayer()
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDragging, !isPassThrough else { return }
        let p = convert(event.locationInWindow, from: nil)
        if onDragPoint(p) {
            syncPreviewLayer()
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard isDragging else { return }
        isDragging = false
        let p = convert(event.locationInWindow, from: nil)
        _ = onDragPoint(p)
        let outcome = onFinishStroke()

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        previewLayer.path = nil
        if let evictedID = outcome.evictedID,
           let idx = strokeLayers.firstIndex(where: { $0.id == evictedID }) {
            strokeLayers[idx].layer.removeFromSuperlayer()
            strokeLayers.remove(at: idx)
        }
        if let added = outcome.added {
            let shape = CAShapeLayer()
            shape.fillColor = nil
            shape.strokeColor = added.color.makeCGColor()
            shape.lineWidth = added.lineWidth
            shape.lineCap = .round
            shape.lineJoin = .round
            shape.contentsScale = backingScale
            shape.path = added.makeCGPath()
            layer?.insertSublayer(shape, below: previewLayer)
            strokeLayers.append((id: added.id, layer: shape))
        }
        CATransaction.commit()
    }

    override func rightMouseDown(with event: NSEvent) {
        if isDragging {
            isDragging = false
            onCancelDraft()
            cancelActiveDraftPreview()
        }
    }

    private func syncPreviewLayer() {
        guard let state = stateProvider() else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        previewLayer.strokeColor = state.activeColor.makeCGColor()
        previewLayer.lineWidth = state.activeWidth.rawValue
        previewLayer.path = state.currentDraftCGPath()
        CATransaction.commit()
    }
}

// MARK: - 3. 光谱主题液态玻璃资产（与截图工具 1:1 对齐，零改 Screenshot）

private let annotationToolbarHeight: CGFloat = 54

private enum AnnotationSpectrum {
    static let blue   = NSColor(srgbRed: 0.04, green: 0.52, blue: 1.00, alpha: 1)   // 0A84FF
    static let cyan   = NSColor(srgbRed: 0.39, green: 0.82, blue: 1.00, alpha: 1)   // 64D2FF
    static let violet = NSColor(srgbRed: 0.75, green: 0.35, blue: 0.95, alpha: 1)   // BF5AF2
    static let band: [CGColor] = [blue.cgColor, cyan.cgColor, violet.cgColor]
}

/// 批注专属线性画笔图标（与 ToolbarIcons 统一 SF Symbols 14pt regular 风格）
private enum AnnotationToolbarIcons {

    static func penIcon() -> NSImage {
        ToolbarIcons.symbol("pencil", accessibility: "画笔") { rect in
            let p = NSBezierPath()
            p.move(to: NSPoint(x: rect.minX + 1.5, y: rect.minY + 1.5))
            p.line(to: NSPoint(x: rect.minX + 2.5, y: rect.minY + 5.2))
            p.line(to: NSPoint(x: rect.maxX - 3.0, y: rect.maxY - 1.2))
            p.line(to: NSPoint(x: rect.maxX - 1.2, y: rect.maxY - 3.0))
            p.line(to: NSPoint(x: rect.minX + 5.2, y: rect.minY + 2.5))
            p.close()
            p.lineWidth = 1.25
            p.lineCapStyle = .round
            p.lineJoinStyle = .round
            p.stroke()
        }
    }
}

/// 具备物理按压回弹手感的图标按钮
private class AnnotationSpringIconButton: NSButton {
    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { super.mouseDown(with: event); return }
        LiquidMotion.animatePress(layer: layer, size: bounds.size, pressed: true)
        super.mouseDown(with: event)
        LiquidMotion.animatePress(layer: layer, size: bounds.size, pressed: false)
    }
}

/// 滑动液态透镜：工具切换时在画笔/方框/圆框间以过冲弹簧轨迹平滑过渡
private final class AnnotationLiquidLensView: NSView {
    private let grad = CAGradientLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false
        layer?.shadowColor = AnnotationSpectrum.blue.cgColor
        layer?.shadowOpacity = 0.52
        layer?.shadowRadius = 8
        layer?.shadowOffset = .zero

        grad.frame = bounds
        grad.colors = [AnnotationSpectrum.blue.cgColor, AnnotationSpectrum.cyan.cgColor]
        grad.startPoint = CGPoint(x: 0, y: 1)
        grad.endPoint = CGPoint(x: 1, y: 0)
        grad.cornerRadius = 10
        grad.borderWidth = 0.85
        grad.borderColor = NSColor.white.withAlphaComponent(0.36).cgColor
        grad.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        layer?.addSublayer(grad)
    }

    required init?(coder: NSCoder) { return nil }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        grad.frame = bounds
        CATransaction.commit()
    }
}

/// 玻璃边缘鼠标跟随微光层（纯事件驱动，点击完全穿透）
private final class AnnotationRimGlareView: NSView {
    private let glare = CAGradientLayer()
    private let borderMask = CAShapeLayer()
    private let cornerRadius: CGFloat

    init(frame: NSRect, cornerRadius: CGFloat) {
        self.cornerRadius = cornerRadius
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true

        glare.colors = [
            NSColor.white.withAlphaComponent(0.06).cgColor,
            AnnotationSpectrum.cyan.withAlphaComponent(0.42).cgColor,
            NSColor.white.withAlphaComponent(0.55).cgColor,
            AnnotationSpectrum.blue.withAlphaComponent(0.36).cgColor,
            NSColor.white.withAlphaComponent(0.06).cgColor,
        ]
        glare.startPoint = CGPoint(x: 0, y: 0.5)
        glare.endPoint = CGPoint(x: 1, y: 0.5)
        glare.opacity = 0

        borderMask.fillColor = nil
        borderMask.strokeColor = NSColor.white.cgColor
        borderMask.lineWidth = 1.2
        glare.mask = borderMask
        layer?.addSublayer(glare)
    }

    required init?(coder: NSCoder) { return nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        glare.frame = bounds
        borderMask.frame = bounds
        let inset = bounds.insetBy(dx: 0.6, dy: 0.6)
        borderMask.path = CGPath(roundedRect: inset,
                                 cornerWidth: cornerRadius,
                                 cornerHeight: cornerRadius,
                                 transform: nil)
        CATransaction.commit()
    }

    func update(pointerXRatio: CGFloat, visible: Bool) {
        let r = max(0.05, min(0.95, pointerXRatio))
        CATransaction.begin()
        CATransaction.setAnimationDuration(visible ? 0.08 : 0.24)
        glare.opacity = visible ? 1.0 : 0.0
        if visible {
            let span: CGFloat = 0.22
            glare.locations = [
                NSNumber(value: Double(max(0, r - span * 1.4))),
                NSNumber(value: Double(max(0, r - span * 0.6))),
                NSNumber(value: Double(r)),
                NSNumber(value: Double(min(1, r + span * 0.6))),
                NSNumber(value: Double(min(1, r + span * 1.4))),
            ]
        }
        CATransaction.commit()
    }
}

/// 极简克制的 2×3 圆点拖动抓手（透传鼠标事件给父视图拖窗）
private final class AnnotationDragGripView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        toolTip = "拖动工具条"
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 8),
            heightAnchor.constraint(equalToConstant: 16),
        ])
    }

    required init?(coder: NSCoder) { return nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        ToolboxGlassTheme.labelMuted.setFill()
        let dot: CGFloat = 2.0
        let colX: [CGFloat] = [1.0, 5.0]
        let rowY: [CGFloat] = [3.0, 7.0, 11.0]
        for x in colX {
            for y in rowY {
                NSBezierPath(ovalIn: NSRect(x: x, y: y, width: dot, height: dot)).fill()
            }
        }
    }
}

/// 主栏当前色圆点指示钮（30×30，一眼可见当前颜色，单击展开/收起颜色与线宽二级面板）
private final class AnnotationColorIndicatorButton: AnnotationSpringIconButton {
    var preset: AnnotationColorPreset = .red {
        didSet { needsDisplay = true }
    }
    var isOptionsOpen: Bool = false {
        didSet { syncRingAppearance() }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        title = ""
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = 9
        layer?.masksToBounds = false
        setButtonType(.momentaryChange)
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 30),
            heightAnchor.constraint(equalToConstant: 30),
        ])
        syncRingAppearance()
    }

    required init?(coder: NSCoder) { return nil }

    private func syncRingAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.borderWidth = 1
            layer?.borderColor = isOptionsOpen
                ? ToolboxGlassTheme.accentBlue.withAlphaComponent(0.70).cgColor
                : ToolboxGlassTheme.clearControlBorder.cgColor
            layer?.backgroundColor = isOptionsOpen
                ? ToolboxGlassTheme.plainWellFill.cgColor
                : ToolboxGlassTheme.clearControlBottom.cgColor
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let c = preset.rgba
        let diameter: CGFloat = 15.0
        let dotRect = NSRect(
            x: bounds.midX - diameter * 0.5,
            y: bounds.midY - diameter * 0.5,
            width: diameter,
            height: diameter
        )
        NSColor(srgbRed: c.r, green: c.g, blue: c.b, alpha: c.a).setFill()
        NSBezierPath(ovalIn: dotRect).fill()

        let ring = NSBezierPath(ovalIn: dotRect.insetBy(dx: -0.75, dy: -0.75))
        ring.lineWidth = 1.5
        NSColor.white.withAlphaComponent(isOptionsOpen ? 0.95 : 0.72).setStroke()
        ring.stroke()
    }
}

// MARK: - 4. 层级 24 悬浮工具条（绝不入录像）

@MainActor
final class ScreenRecordingAnnotationToolbarPanel: NSPanel, NSWindowDelegate {

    /// 二级选项面板展开或收起时触发，供总控同步更新 SCStream 排除清单
    var onAuxWindowVisibilityChanged: (() -> Void)?

    /// 当前需要从录制画面中排除的所有窗口号（主工具条 + 展开中的二级选项面板）
    var excludedWindowNumbers: [Int] {
        var ids: [Int] = []
        if windowNumber > 0 { ids.append(windowNumber) }
        if let auxNum = toolbarView?.optionsPanelWindowNumber, auxNum > 0 {
            ids.append(auxNum)
        }
        return ids
    }

    private let onSelectTool: (AnnotationToolMode) -> Void
    private let onSelectColor: (AnnotationColorPreset) -> Void
    private let onSelectWidth: (AnnotationLineWidthPreset) -> Void
    private let onTogglePassThrough: () -> Void
    private let onUndo: () -> Void
    private let onClear: () -> Void
    private let onClose: () -> Void
    private var toolbarView: AnnotationToolbarView?

    init(
        screen: NSScreen,
        anchorRect: CGRect,
        hotkeyHint: String,
        onSelectTool: @escaping (AnnotationToolMode) -> Void,
        onSelectColor: @escaping (AnnotationColorPreset) -> Void,
        onSelectWidth: @escaping (AnnotationLineWidthPreset) -> Void,
        onTogglePassThrough: @escaping () -> Void,
        onUndo: @escaping () -> Void,
        onClear: @escaping () -> Void,
        onClose: @escaping () -> Void
    ) {
        self.onSelectTool = onSelectTool
        self.onSelectColor = onSelectColor
        self.onSelectWidth = onSelectWidth
        self.onTogglePassThrough = onTogglePassThrough
        self.onUndo = onUndo
        self.onClear = onClear
        self.onClose = onClose

        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 372, height: annotationToolbarHeight),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        self.level = NSWindow.Level(rawValue: 24)
        self.hasShadow = false
        self.isOpaque = false
        self.backgroundColor = .clear
        self.isMovableByWindowBackground = true
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle, .stationary]
        self.delegate = self

        let view = AnnotationToolbarView(hotkeyHint: hotkeyHint)
        view.onSelectTool = { [weak self] tool in self?.onSelectTool(tool) }
        view.onSelectColor = { [weak self] color in self?.onSelectColor(color) }
        view.onSelectWidth = { [weak self] width in self?.onSelectWidth(width) }
        view.onTogglePassThrough = { [weak self] in self?.onTogglePassThrough() }
        view.onUndo = { [weak self] in self?.onUndo() }
        view.onClear = { [weak self] in self?.onClear() }
        view.onClose = { [weak self] in self?.onClose() }
        view.onAuxWindowVisibilityChanged = { [weak self] in
            self?.onAuxWindowVisibilityChanged?()
        }
        self.toolbarView = view

        let fit = view.fittingSize
        let rawOrigin = CGPoint(
            x: anchorRect.midX - fit.width * 0.5,
            y: anchorRect.minY + 34
        )
        let clamped = ScreenRecordingPolicy.clampedFrame(
            CGRect(origin: rawOrigin, size: fit),
            inside: screen.visibleFrame,
            margin: 12
        )
        self.contentView = view
        self.setFrame(clamped, display: false)
        WindowBackingScale.apply(self, for: screen)
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func closeOptionsIfShown(notify: Bool = true) {
        toolbarView?.closeOptions(notify: notify)
    }

    func tearDown() {
        delegate = nil
        onAuxWindowVisibilityChanged = nil
        toolbarView?.onAuxWindowVisibilityChanged = nil
        toolbarView?.closeOptions(notify: false)
        toolbarView = nil
        orderOut(nil)
        close()
    }

    func windowDidChangeScreen(_ notification: Notification) {
        guard let win = notification.object as? NSWindow else { return }
        WindowBackingScale.apply(win, for: win.screen)
        toolbarView?.syncOptionsBackingScale(for: win.screen)
    }

    func updateState(
        tool: AnnotationToolMode,
        color: AnnotationColorPreset,
        width: AnnotationLineWidthPreset,
        isPassThrough: Bool,
        canUndoOrClear: Bool,
        hotkeyHint: String
    ) {
        toolbarView?.updateState(
            tool: tool,
            color: color,
            width: width,
            isPassThrough: isPassThrough,
            canUndoOrClear: canUndoOrClear,
            hotkeyHint: hotkeyHint
        )
    }
}

/// 主工具条内容视图：1:1 还原截图工具「光谱」主题液态玻璃
@MainActor
private final class AnnotationToolbarView: NSView {

    var onSelectTool: (AnnotationToolMode) -> Void = { _ in }
    var onSelectColor: (AnnotationColorPreset) -> Void = { _ in }
    var onSelectWidth: (AnnotationLineWidthPreset) -> Void = { _ in }
    var onTogglePassThrough: () -> Void = {}
    var onUndo: () -> Void = {}
    var onClear: () -> Void = {}
    var onClose: () -> Void = {}
    var onAuxWindowVisibilityChanged: (() -> Void)?

    var optionsPanelWindowNumber: Int? {
        guard let num = optionsPanel?.windowNumber, num > 0 else { return nil }
        return num
    }

    private enum HoverRole { case normal, colorIndicator, cancel }
    private enum OptionsAnchor { case tool(AnnotationToolMode), colorButton }

    private var backdropResult: GlassBackdrop.Result?
    private var contentHost: NSView!
    private var topBandLayer: CAGradientLayer?
    private let lensView = AnnotationLiquidLensView(frame: .zero)
    private var glareView: AnnotationRimGlareView?
    private let mainStack = NSStackView()

    private var toolButtons: [GradientPillButton] = []
    private let colorIndicatorButton = AnnotationColorIndicatorButton(frame: .zero)
    private let undoButton = AnnotationSpringIconButton(frame: .zero)
    private let clearButton = AnnotationSpringIconButton(frame: .zero)
    private let passThroughButton = GradientPillButton(frame: .zero)
    private let closeButton = AnnotationSpringIconButton(frame: .zero)
    private var hoverRoles: [ObjectIdentifier: HoverRole] = [:]

    private var currentTool: AnnotationToolMode = .pen
    private var currentColor: AnnotationColorPreset = .red
    private var currentWidth: AnnotationLineWidthPreset = .medium
    private var currentIsPassThrough: Bool = false
    private var selectedLensIndex: Int?
    private var hasActiveLens = false

    private var optionsPanel: AnnotationOptionsPanel?
    private var optionsContent: AnnotationOptionsContentView?
    private var optionsAnchor: OptionsAnchor = .colorButton
    private var optionsDismissMonitor: Any?

    init(hotkeyHint: String) {
        super.init(frame: NSRect(x: 0, y: 0, width: 372, height: annotationToolbarHeight))
        wantsLayer = true
        layer?.masksToBounds = false

        let cornerR: CGFloat = 16
        let tint = NSColor(srgbRed: 0.086, green: 0.086, blue: 0.114, alpha: 0.52)
        let res = GlassBackdrop.install(in: self, cornerRadius: cornerR, tintColor: tint)
        backdropResult = res
        contentHost = res.contentHost

        // 滑动液态透镜位于控件栈下方
        lensView.alphaValue = 0
        lensView.isHidden = true
        contentHost.addSubview(lensView)
        installTopBandLayer(in: contentHost, inset: res.usesNativeLiquidGlass ? 22 : 16)

        mainStack.orientation = .horizontal
        mainStack.alignment = .centerY
        mainStack.spacing = 7
        mainStack.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        mainStack.translatesAutoresizingMaskIntoConstraints = false
        contentHost.addSubview(mainStack)

        mainStack.addArrangedSubview(AnnotationDragGripView(frame: .zero))

        // —— 3 个绘图工具（34×34，与截图工具同规格面性剪影图标）——
        let toolTips: [AnnotationToolMode: String] = [
            .pen: "画笔：绘制自由曲线（再次点击展开颜色与线宽）",
            .rect: "方框：拖拽框选标注（再次点击展开颜色与线宽）",
            .ellipse: "圆框：拖拽绘制圆框（再次点击展开颜色与线宽）",
        ]
        for (i, mode) in AnnotationToolMode.allCases.enumerated() {
            let btn = GradientPillButton(title: "", target: self, action: #selector(toolTapped(_:)))
            btn.image = icon(for: mode)
            btn.imagePosition = .imageOnly
            btn.tag = i
            btn.toolTip = toolTips[mode] ?? mode.displayName
            styleSelectable(btn, size: 34)
            registerHover(btn, role: .normal)
            toolButtons.append(btn)
            mainStack.addArrangedSubview(btn)
        }

        mainStack.addArrangedSubview(makeDivider())

        // —— 当前色圆点指示钮（30×30，单击展开/收起颜色与线宽二级气泡）——
        colorIndicatorButton.target = self
        colorIndicatorButton.action = #selector(colorIndicatorTapped)
        colorIndicatorButton.toolTip = "颜色与线宽：点击展开或收起选项面板"
        registerHover(colorIndicatorButton, role: .colorIndicator)
        mainStack.addArrangedSubview(colorIndicatorButton)

        mainStack.addArrangedSubview(makeDivider())

        // —— 撤销 / 清空（30×30，0.10 白底发丝底座常在）——
        configureIconButton(undoButton,
                            symbol: "arrow.uturn.backward",
                            fallbackTitle: "↩",
                            tip: "撤销上一笔（⌘Z）",
                            size: 30,
                            action: #selector(undoTapped))
        styleBacked(undoButton)
        mainStack.addArrangedSubview(undoButton)

        configureIconButton(clearButton,
                            symbol: "trash",
                            fallbackTitle: "清",
                            tip: "清空全部批注",
                            size: 30,
                            action: #selector(clearTapped))
        styleBacked(clearButton)
        mainStack.addArrangedSubview(clearButton)

        mainStack.addArrangedSubview(makeDivider())

        // —— 穿透（30×30，激活态蓝青渐变胶囊）——
        passThroughButton.title = ""
        passThroughButton.target = self
        passThroughButton.action = #selector(passThroughTapped)
        if let img = NSImage(systemSymbolName: "cursorarrow.rays", accessibilityDescription: "鼠标穿透") {
            passThroughButton.image = img
            passThroughButton.contentTintColor = ToolboxGlassTheme.labelPrimary
        } else {
            passThroughButton.title = "穿"
        }
        passThroughButton.toolTip = "鼠标穿透画布操作下层应用（绘制态按 Esc）"
        styleSelectable(passThroughButton, size: 30)
        registerHover(passThroughButton, role: .normal)
        mainStack.addArrangedSubview(passThroughButton)

        // —— 退出（30×30，xmark.circle.fill，悬停红色警示）——
        closeButton.target = self
        closeButton.action = #selector(closeTapped)
        if let img = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "退出批注") {
            closeButton.image = img
            closeButton.contentTintColor = ToolboxGlassTheme.labelPrimary
        } else {
            closeButton.title = "✕"
        }
        closeButton.toolTip = "退出批注（\(hotkeyHint)）"
        styleSelectable(closeButton, size: 30)
        registerHover(closeButton, role: .cancel)
        mainStack.addArrangedSubview(closeButton)

        NSLayoutConstraint.activate([
            mainStack.topAnchor.constraint(equalTo: contentHost.topAnchor),
            mainStack.bottomAnchor.constraint(equalTo: contentHost.bottomAnchor),
            mainStack.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor),
            mainStack.trailingAnchor.constraint(lessThanOrEqualTo: contentHost.trailingAnchor),
        ])

        // 玻璃边缘鼠标跟随微光（完全穿透点击，macOS 14/15 回退同样圆角）
        let glare = AnnotationRimGlareView(
            frame: bounds,
            cornerRadius: cornerR
        )
        glare.autoresizingMask = [.width, .height]
        contentHost.addSubview(glare)
        glareView = glare

        addTrackingArea(NSTrackingArea(
            rect: .zero,
            options: [.activeAlways, .mouseEnteredAndExited, .mouseMoved, .inVisibleRect],
            owner: self,
            userInfo: ["glare": true]
        ))
    }

    required init?(coder: NSCoder) { return nil }

    override var fittingSize: NSSize {
        let s = mainStack.fittingSize
        return NSSize(width: max(320, s.width), height: annotationToolbarHeight)
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let inset: CGFloat = (backdropResult?.usesNativeLiquidGlass == true) ? 22 : 16
        topBandLayer?.frame = CGRect(x: inset,
                                     y: bounds.height - 2,
                                     width: max(0, bounds.width - inset * 2),
                                     height: 2)
        CATransaction.commit()
        syncLensPosition(index: selectedLensIndex, animated: false)
    }

    override func mouseDown(with event: NSEvent) {
        window?.performDrag(with: event)
    }

    func updateState(
        tool: AnnotationToolMode,
        color: AnnotationColorPreset,
        width: AnnotationLineWidthPreset,
        isPassThrough: Bool,
        canUndoOrClear: Bool,
        hotkeyHint: String
    ) {
        currentTool = tool
        currentColor = color
        currentWidth = width
        currentIsPassThrough = isPassThrough

        let targetLensIdx = isPassThrough ? nil : AnnotationToolMode.allCases.firstIndex(of: tool)
        let lensChanged = (targetLensIdx != selectedLensIndex)
        selectedLensIndex = targetLensIdx

        for (i, btn) in toolButtons.enumerated() {
            let active = (targetLensIdx != nil && i == targetLensIdx)
            btn.isSelectedStyle = active
            if active { btn.layer?.backgroundColor = nil }
        }
        syncLensPosition(index: targetLensIdx, animated: lensChanged)

        colorIndicatorButton.preset = color
        colorIndicatorButton.isOptionsOpen = (optionsPanel != nil)

        undoButton.isEnabled = canUndoOrClear
        undoButton.alphaValue = canUndoOrClear ? 1.0 : 0.5
        if !canUndoOrClear { applyHover(false, button: undoButton) }

        clearButton.isEnabled = canUndoOrClear
        clearButton.alphaValue = canUndoOrClear ? 1.0 : 0.5
        if !canUndoOrClear { applyHover(false, button: clearButton) }

        passThroughButton.alwaysPill = isPassThrough
        if isPassThrough { passThroughButton.layer?.backgroundColor = nil }
        passThroughButton.toolTip = isPassThrough
            ? "已穿透：点击或按 \(hotkeyHint) 恢复批注绘制"
            : "鼠标穿透画布操作下层应用（绘制态按 Esc）"

        closeButton.toolTip = "退出批注（\(hotkeyHint)）"

        if optionsPanel != nil {
            optionsContent?.sync(color: color, width: width)
        }
    }

    func syncOptionsBackingScale(for screen: NSScreen?) {
        if let panel = optionsPanel {
            WindowBackingScale.apply(panel, for: screen)
        }
    }

    func closeOptions(notify: Bool = true) {
        guard let panel = optionsPanel else { return }
        optionsPanel = nil
        optionsContent = nil
        if let monitor = optionsDismissMonitor {
            NSEvent.removeMonitor(monitor)
            optionsDismissMonitor = nil
        }
        colorIndicatorButton.isOptionsOpen = false
        panel.orderOut(nil)
        panel.parent?.removeChildWindow(panel)
        panel.close()
        if notify {
            onAuxWindowVisibilityChanged?()
        }
    }

    // MARK: 内部工厂与光谱装饰

    private func icon(for mode: AnnotationToolMode) -> NSImage {
        switch mode {
        case .pen: return AnnotationToolbarIcons.penIcon()
        case .rect: return ToolbarIcons.icon(for: .rectangle)
        case .ellipse: return ToolbarIcons.ellipseIcon()
        }
    }

    private func installTopBandLayer(in host: NSView, inset: CGFloat) {
        let band = CAGradientLayer()
        band.frame = CGRect(x: inset,
                            y: bounds.height - 2,
                            width: max(0, bounds.width - inset * 2),
                            height: 2)
        band.colors = AnnotationSpectrum.band
        band.startPoint = CGPoint(x: 0, y: 0.5)
        band.endPoint = CGPoint(x: 1, y: 0.5)
        band.cornerRadius = 1
        band.opacity = 0.85
        host.layer?.addSublayer(band)
        topBandLayer = band
    }

    private func configureIconButton(
        _ button: NSButton,
        symbol: String,
        fallbackTitle: String,
        tip: String,
        size: CGFloat,
        action: Selector
    ) {
        button.target = self
        button.action = action
        if let img = NSImage(systemSymbolName: symbol, accessibilityDescription: tip) {
            button.image = img
            button.contentTintColor = ToolboxGlassTheme.labelPrimary
        } else {
            button.title = fallbackTitle
        }
        button.toolTip = tip
        styleSelectable(button, size: size)
        registerHover(button, role: .normal)
    }

    private func styleSelectable(_ button: NSButton, size: CGFloat) {
        button.isBordered = false
        button.wantsLayer = true
        button.layer?.cornerRadius = 9
        button.layer?.masksToBounds = false
        button.setButtonType(.momentaryChange)
        button.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: size),
            button.heightAnchor.constraint(equalToConstant: size),
        ])
    }

    private func styleBacked(_ button: NSButton) {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            button.layer?.backgroundColor = ToolboxGlassTheme.plainWellFill.cgColor
            button.layer?.borderWidth = 0.75
            button.layer?.borderColor = ToolboxGlassTheme.subtleDivider.cgColor
        }
    }

    private func makeDivider() -> NSView {
        let box = NSBox()
        box.boxType = .separator
        box.translatesAutoresizingMaskIntoConstraints = false
        box.heightAnchor.constraint(equalToConstant: 22).isActive = true
        return box
    }

    // MARK: 悬停与微光（纯事件驱动，零轮询）

    private func registerHover(_ button: NSButton, role: HoverRole) {
        hoverRoles[ObjectIdentifier(button)] = role
        let area = NSTrackingArea(
            rect: .zero,
            options: [.activeAlways, .mouseEnteredAndExited, .inVisibleRect],
            owner: self,
            userInfo: ["btn": button]
        )
        button.addTrackingArea(area)
    }

    private func applyHover(_ entered: Bool, button: NSButton) {
        let activeHighlight = entered && button.isEnabled
        effectiveAppearance.performAsCurrentDrawingAppearance {
            switch hoverRoles[ObjectIdentifier(button)] {
            case .cancel:
                button.layer?.backgroundColor = activeHighlight
                    ? ToolboxGlassTheme.dangerRed.withAlphaComponent(0.20).cgColor
                    : nil
                button.contentTintColor = activeHighlight
                    ? ToolboxGlassTheme.dangerRed
                    : ToolboxGlassTheme.labelPrimary
            case .colorIndicator:
                button.layer?.backgroundColor = (optionsPanel != nil || activeHighlight)
                    ? ToolboxGlassTheme.plainWellFill.cgColor
                    : ToolboxGlassTheme.clearControlBottom.cgColor
            default:
                if let pill = button as? GradientPillButton, pill.pillVisible {
                    button.layer?.backgroundColor = nil
                    return
                }
                let backed = (button === undoButton || button === clearButton)
                button.layer?.backgroundColor = activeHighlight
                    ? ToolboxGlassTheme.clearControlTop.cgColor
                    : (backed ? ToolboxGlassTheme.plainWellFill.cgColor : nil)
            }
        }
    }

    override func mouseEntered(with event: NSEvent) {
        if event.trackingArea?.userInfo?["glare"] != nil {
            let p = convert(event.locationInWindow, from: nil)
            glareView?.update(pointerXRatio: p.x / max(1, bounds.width), visible: true)
            return
        }
        guard let btn = event.trackingArea?.userInfo?["btn"] as? NSButton else { return }
        applyHover(true, button: btn)
    }

    override func mouseMoved(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if bounds.contains(p) {
            glareView?.update(pointerXRatio: p.x / max(1, bounds.width), visible: true)
        }
    }

    override func mouseExited(with event: NSEvent) {
        if event.trackingArea?.userInfo?["glare"] != nil {
            glareView?.update(pointerXRatio: 0.5, visible: false)
            return
        }
        guard let btn = event.trackingArea?.userInfo?["btn"] as? NSButton else { return }
        applyHover(false, button: btn)
    }

    // MARK: 液态透镜滑动动画

    private func syncLensPosition(index: Int?, animated: Bool) {
        guard let idx = index,
              idx >= 0, idx < toolButtons.count else {
            guard hasActiveLens else { return }
            hasActiveLens = false
            if animated {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.16
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    lensView.animator().alphaValue = 0
                } completionHandler: { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, !self.hasActiveLens else { return }
                        self.lensView.isHidden = true
                    }
                }
            } else {
                lensView.alphaValue = 0
                lensView.isHidden = true
            }
            return
        }

        let btn = toolButtons[idx]
        guard btn.bounds.width > 0 else { return }
        let target = btn.convert(btn.bounds, to: contentHost)
        guard target.width > 0, target.height > 0 else { return }

        let wasVisible = hasActiveLens
        hasActiveLens = true
        lensView.isHidden = false
        if !animated || !wasVisible {
            lensView.frame = target
            if animated && !wasVisible {
                lensView.alphaValue = 0
                lensView.layer?.sublayerTransform = LiquidMotion.centeredScaleTransform(size: target.size, scale: 0.78)
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.22
                    ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.28, 0.36, 1)
                    lensView.animator().alphaValue = 1
                }
                let spring = CASpringAnimation(keyPath: "sublayerTransform")
                spring.fromValue = lensView.layer?.sublayerTransform
                spring.toValue = CATransform3DIdentity
                spring.mass = 0.9
                spring.stiffness = 380
                spring.damping = 24
                spring.duration = spring.settlingDuration
                lensView.layer?.add(spring, forKey: "lensPop")
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                lensView.layer?.sublayerTransform = CATransform3DIdentity
                CATransaction.commit()
            } else {
                lensView.alphaValue = 1
            }
            return
        }

        guard lensView.frame != target else { return }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.30
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.24, 0.36, 1)
            lensView.animator().alphaValue = 1
            lensView.animator().frame = target
        }
    }

    // MARK: 二级选项子面板（还原 ToolOptionsPanel）

    private func showOptions(anchoredTo anchor: OptionsAnchor) {
        guard let barWindow = window else { return }
        optionsAnchor = anchor

        // 若已展开：平滑移动锚点并同步内容，避免闪烁销毁重建
        if let existingPanel = optionsPanel, let existingContent = optionsContent {
            existingContent.sync(color: currentColor, width: currentWidth)
            let origin = computeOptionsOrigin(for: anchor, panelSize: existingPanel.frame.size, barWindow: barWindow)
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.20
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.24, 0.36, 1)
                existingPanel.animator().setFrameOrigin(origin)
            }
            colorIndicatorButton.isOptionsOpen = true
            return
        }

        let content = AnnotationOptionsContentView(color: currentColor, width: currentWidth)
        content.onSelectColor = { [weak self] color in
            self?.onSelectColor(color)
        }
        content.onSelectWidth = { [weak self] width in
            self?.onSelectWidth(width)
        }
        optionsContent = content

        let panel = AnnotationOptionsPanel(contentView: content)
        let origin = computeOptionsOrigin(for: anchor, panelSize: panel.frame.size, barWindow: barWindow)
        panel.setFrameOrigin(origin)
        WindowBackingScale.apply(panel, for: barWindow.screen)

        // 先透明挂载并上报窗口号，确保首帧动效前已被排除在录屏画面之外
        panel.alphaValue = 0
        barWindow.addChildWindow(panel, ordered: .above)
        panel.orderFrontRegardless()
        optionsPanel = panel
        colorIndicatorButton.isOptionsOpen = true
        onAuxWindowVisibilityChanged?()

        content.layer?.sublayerTransform = LiquidMotion.centeredScaleTransform(size: panel.frame.size, scale: 0.94)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.20
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.25, 0.36, 1)
            panel.animator().alphaValue = 1
        }
        let spring = CASpringAnimation(keyPath: "sublayerTransform")
        spring.fromValue = content.layer?.sublayerTransform
        spring.toValue = CATransform3DIdentity
        spring.mass = 0.85
        spring.stiffness = 380
        spring.damping = 24
        spring.duration = spring.settlingDuration
        content.layer?.add(spring, forKey: "panelPop")
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        content.layer?.sublayerTransform = CATransform3DIdentity
        CATransaction.commit()

        installOptionsDismissMonitor()
    }

    private func computeOptionsOrigin(for anchor: OptionsAnchor, panelSize size: NSSize, barWindow: NSWindow) -> NSPoint {
        let anchorView: NSView
        switch anchor {
        case .tool(let mode):
            if let idx = AnnotationToolMode.allCases.firstIndex(of: mode),
               idx >= 0, idx < toolButtons.count {
                anchorView = toolButtons[idx]
            } else {
                anchorView = colorIndicatorButton
            }
        case .colorButton:
            anchorView = colorIndicatorButton
        }

        let btnFrame = barWindow.convertToScreen(anchorView.convert(anchorView.bounds, to: nil))
        let screen = NSScreen.screens.first { $0.frame.intersects(barWindow.frame) }
            ?? barWindow.screen
            ?? NSScreen.main
        let vf = screen?.visibleFrame ?? barWindow.frame
        let gap: CGFloat = 8
        let margin: CGFloat = 8

        let aboveY = barWindow.frame.maxY + gap
        let belowY = barWindow.frame.minY - gap - size.height
        let fits: (CGFloat) -> Bool = { $0 >= vf.minY + margin && $0 + size.height <= vf.maxY - margin }

        // 优先放在工具条上方（默认停在屏幕底部上方），上方空间不足（含避开刘海/菜单栏）时翻转到下方
        var originY = aboveY
        if !fits(originY) {
            if fits(belowY) {
                originY = belowY
            } else {
                originY = max(vf.minY + margin, min(aboveY, vf.maxY - size.height - margin))
            }
        }
        let originX = max(vf.minX + margin,
                          min(btnFrame.midX - size.width * 0.5, vf.maxX - size.width - margin))
        return NSPoint(x: originX, y: originY)
    }

    /// 展开期限定本地点击监视器（show 装 / close 拆 / tearDown 兜底拆，绝非常驻）
    private func installOptionsDismissMonitor() {
        guard optionsDismissMonitor == nil else { return }
        optionsDismissMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] event in
            guard let self, self.optionsPanel != nil else { return event }
            if event.window === self.optionsPanel { return event }
            if event.window === self.window { return event }
            self.closeOptions()
            return event
        }
    }

    // MARK: 按钮动作

    @objc private func toolTapped(_ sender: NSButton) {
        let all = AnnotationToolMode.allCases
        guard sender.tag >= 0 && sender.tag < all.count else { return }
        let tapped = all[sender.tag]
        let alreadyActive = (tapped == currentTool && !currentIsPassThrough)

        if alreadyActive {
            if optionsPanel != nil {
                closeOptions()
            } else {
                showOptions(anchoredTo: .tool(tapped))
            }
        } else {
            onSelectTool(tapped)
            if optionsPanel != nil {
                showOptions(anchoredTo: .tool(tapped))
            }
        }
    }

    @objc private func colorIndicatorTapped() {
        if optionsPanel != nil {
            closeOptions()
        } else {
            showOptions(anchoredTo: .colorButton)
        }
    }

    @objc private func undoTapped() { onUndo() }
    @objc private func clearTapped() { onClear() }
    @objc private func passThroughTapped() {
        closeOptions()
        onTogglePassThrough()
    }
    @objc private func closeTapped() {
        closeOptions(notify: false)
        onClose()
    }
}

// MARK: - 5. 二级选项子面板（还原 ToolOptionsPanel）

@MainActor
private final class AnnotationOptionsPanel: NSPanel {
    init(contentView: NSView) {
        let fit = contentView.fittingSize
        super.init(
            contentRect: NSRect(
                origin: .zero,
                size: fit.width > 0 ? fit : NSSize(width: 180, height: 84)
            ),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        self.level = NSWindow.Level(rawValue: 24)
        self.hasShadow = false
        self.isOpaque = false
        self.backgroundColor = .clear
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle, .stationary]
        self.contentView = contentView
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// 二级选项面板内容：圆角 14pt + 深空液态玻璃 tint alpha 0.62 + 线宽行 + 5 色圆点行
@MainActor
private final class AnnotationOptionsContentView: NSView {
    var onSelectColor: (AnnotationColorPreset) -> Void = { _ in }
    var onSelectWidth: (AnnotationLineWidthPreset) -> Void = { _ in }

    private let contentStack = NSStackView()
    private let widthRow = AnnotationWidthSegmentRow()
    private let colorRow = AnnotationColorDotsRow()

    init(color: AnnotationColorPreset, width: AnnotationLineWidthPreset) {
        super.init(frame: .zero)
        wantsLayer = true

        let tint = NSColor(srgbRed: 0.086, green: 0.086, blue: 0.114, alpha: 0.62)
        let backdrop = GlassBackdrop.install(in: self, cornerRadius: 14, tintColor: tint)
        let host = backdrop.contentHost

        widthRow.setSelected(width)
        widthRow.onSelect = { [weak self] w in self?.onSelectWidth(w) }

        colorRow.setSelected(color)
        colorRow.onSelect = { [weak self] c in self?.onSelectColor(c) }

        contentStack.orientation = .vertical
        contentStack.alignment = .centerX
        contentStack.spacing = 10
        contentStack.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        contentStack.addArrangedSubview(widthRow)
        contentStack.addArrangedSubview(colorRow)
        host.addSubview(contentStack)

        NSLayoutConstraint.activate([
            contentStack.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            contentStack.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            contentStack.topAnchor.constraint(equalTo: host.topAnchor),
            contentStack.bottomAnchor.constraint(equalTo: host.bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) { return nil }

    override var fittingSize: NSSize { contentStack.fittingSize }

    func sync(color: AnnotationColorPreset, width: AnnotationLineWidthPreset) {
        widthRow.setSelected(width)
        colorRow.setSelected(color)
    }
}

/// 线宽三档选择行：细 / 中 / 粗（圆点比例预览 + 中文小字 + 光谱蓝选中态，总宽 156pt）
private final class AnnotationWidthSegmentRow: NSView {
    var onSelect: (AnnotationLineWidthPreset) -> Void = { _ in }
    private var buttons: [AnnotationWidthOptionButton] = []
    private var selected: AnnotationLineWidthPreset = .medium

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        for preset in AnnotationLineWidthPreset.allCases {
            let btn = AnnotationWidthOptionButton(
                preset: preset,
                target: self,
                action: #selector(widthTapped(_:))
            )
            buttons.append(btn)
            stack.addArrangedSubview(btn)
        }

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        applySelected()
    }

    required init?(coder: NSCoder) { return nil }

    func setSelected(_ preset: AnnotationLineWidthPreset) {
        selected = preset
        applySelected()
    }

    private func applySelected() {
        for btn in buttons {
            btn.isSelectedOption = (btn.preset == selected)
        }
    }

    @objc private func widthTapped(_ sender: AnnotationWidthOptionButton) {
        setSelected(sender.preset)
        onSelect(sender.preset)
    }
}

private final class AnnotationWidthOptionButton: AnnotationSpringIconButton {
    let preset: AnnotationLineWidthPreset
    var isSelectedOption: Bool = false {
        didSet { updateAppearance() }
    }

    init(preset: AnnotationLineWidthPreset, target: AnyObject, action: Selector) {
        self.preset = preset
        super.init(frame: NSRect(x: 0, y: 0, width: 48, height: 26))
        self.title = ""
        self.isBordered = false
        self.wantsLayer = true
        self.layer?.cornerRadius = 8
        self.layer?.borderWidth = 1
        self.setButtonType(.momentaryChange)
        self.toolTip = "线宽：\(preset.displayName)"
        self.target = target
        self.action = action
        self.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 48),
            heightAnchor.constraint(equalToConstant: 26),
        ])
        updateAppearance()
    }

    required init?(coder: NSCoder) { return nil }

    private func updateAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setAnimationDuration(0.16)
            layer?.backgroundColor = isSelectedOption
                ? ToolboxGlassTheme.accentBlue.withAlphaComponent(0.86).cgColor
                : ToolboxGlassTheme.plainWellFill.cgColor
            layer?.borderColor = isSelectedOption
                ? NSColor.white.withAlphaComponent(0.55).cgColor
                : ToolboxGlassTheme.subtleDivider.cgColor
            layer?.shadowColor = ToolboxGlassTheme.accentBlue.cgColor
            layer?.shadowOpacity = isSelectedOption ? 0.34 : 0
            layer?.shadowRadius = isSelectedOption ? 5 : 0
            layer?.shadowOffset = .zero
            CATransaction.commit()
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let dotDiameter: CGFloat
        switch preset {
        case .thin: dotDiameter = 4.5
        case .medium: dotDiameter = 7.0
        case .thick: dotDiameter = 9.5
        }
        let fg: NSColor = isSelectedOption ? .white : ToolboxGlassTheme.labelPrimary
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .medium),
            .foregroundColor: fg,
        ]
        let text = preset.displayName as NSString
        let textSize = text.size(withAttributes: attrs)
        let gap: CGFloat = 5.0
        let totalW = dotDiameter + gap + textSize.width
        let startX = (bounds.width - totalW) * 0.5

        let dotRect = NSRect(
            x: startX,
            y: (bounds.height - dotDiameter) * 0.5,
            width: dotDiameter,
            height: dotDiameter
        )
        fg.setFill()
        NSBezierPath(ovalIn: dotRect).fill()

        let textOrigin = NSPoint(
            x: startX + dotDiameter + gap,
            y: (bounds.height - textSize.height) * 0.5
        )
        text.draw(at: textOrigin, withAttributes: attrs)
    }
}

/// 5 色圆点行（还原 ColorDotsRow：20pt 圆点 + 选中 2pt 亮白描边 + 物理回弹，总宽 156pt 与线宽行等宽）
private final class AnnotationColorDotsRow: NSView {
    var onSelect: (AnnotationColorPreset) -> Void = { _ in }
    private var dots: [AnnotationColorDotButton] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        for preset in AnnotationColorPreset.allCases {
            let btn = AnnotationColorDotButton(
                preset: preset,
                target: self,
                action: #selector(dotTapped(_:))
            )
            dots.append(btn)
            stack.addArrangedSubview(btn)
        }

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) { return nil }

    func setSelected(_ preset: AnnotationColorPreset) {
        for dot in dots {
            dot.isSelectedColor = (dot.preset == preset)
        }
    }

    @objc private func dotTapped(_ sender: AnnotationColorDotButton) {
        setSelected(sender.preset)
        onSelect(sender.preset)
    }
}

private final class AnnotationColorDotButton: AnnotationSpringIconButton {
    let preset: AnnotationColorPreset
    var isSelectedColor: Bool = false {
        didSet { updateBorder() }
    }

    init(preset: AnnotationColorPreset, target: AnyObject, action: Selector) {
        self.preset = preset
        super.init(frame: NSRect(x: 0, y: 0, width: 20, height: 20))
        self.title = ""
        self.isBordered = false
        self.wantsLayer = true
        self.layer?.cornerRadius = 10
        self.layer?.masksToBounds = false
        let c = preset.rgba
        self.layer?.backgroundColor = NSColor(srgbRed: c.r, green: c.g, blue: c.b, alpha: c.a).cgColor
        self.layer?.borderWidth = 1
        self.layer?.borderColor = ToolboxGlassTheme.clearControlBorder.cgColor
        self.toolTip = "颜色：\(preset.displayName)"
        self.target = target
        self.action = action
        self.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 20),
            heightAnchor.constraint(equalToConstant: 20),
        ])
    }

    required init?(coder: NSCoder) { return nil }

    private func updateBorder() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.borderWidth = isSelectedColor ? 2 : 1
            layer?.borderColor = isSelectedColor
                ? ToolboxGlassTheme.accentBlue.cgColor
                : ToolboxGlassTheme.clearControlBorder.cgColor
        }
    }
}
