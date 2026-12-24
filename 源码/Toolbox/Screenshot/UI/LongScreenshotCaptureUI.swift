// Copyright 2026 Toolbox. All rights reserved.
//
// LongScreenshotCaptureUI.swift
// 纯手动长截图采集期 UI 与事件编排：
// - LongScreenshotBorderPanel：完全鼠标穿透的选区提示框（不拦滚轮、不拦点击）
// - LongScreenshotPreviewPanel：侧边深空玻璃实时缩略预览浮窗（尺寸读数/速度预警/完成/取消）
// - LongScreenshotCaptureController：纯手动滚轮节流（110ms）+ 停稳补抓（180ms），
//   零常驻 Timer，退出/完成/休眠立即释放所有监听、窗口与位图。

import AppKit
import CoreGraphics

/// 穿透式选区边框窗口：仅描绘选区外侧 2pt 发光框，不遮挡选区内像素，不接收任何鼠标事件。
private final class LongScreenshotBorderPanel: NSPanel {
    private let borderView: LongScreenshotBorderView

    init(selectionGlobalRect sel: CGRect) {
        let pad: CGFloat = 3
        let panelFrame = sel.insetBy(dx: -pad, dy: -pad)
        borderView = LongScreenshotBorderView(frame: NSRect(origin: .zero, size: panelFrame.size), padding: pad)
        super.init(
            contentRect: panelFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        self.level = .screenSaver
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = false
        self.ignoresMouseEvents = true
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        self.contentView = borderView
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func flashAppended() {
        borderView.flashPulse()
    }
}

private final class LongScreenshotBorderView: NSView {
    private let padding: CGFloat
    private let strokeLayer = CAShapeLayer()

    init(frame: NSRect, padding: CGFloat) {
        self.padding = padding
        super.init(frame: frame)
        wantsLayer = true
        strokeLayer.fillColor = nil
        strokeLayer.strokeColor = NSColor(srgbRed: 0.20, green: 0.68, blue: 1.0, alpha: 0.92).cgColor
        strokeLayer.lineWidth = 2.0
        strokeLayer.lineDashPattern = [7, 4]
        layer?.addSublayer(strokeLayer)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        let rect = bounds.insetBy(dx: padding - 1.0, dy: padding - 1.0)
        strokeLayer.path = CGPath(roundedRect: rect, cornerWidth: 4, cornerHeight: 4, transform: nil)
    }

    /// 每次成功拼接一帧时给予极其克制的亮蓝边框闪烁反馈（单次 CA 动画，零定时器）
    func flashPulse() {
        let anim = CABasicAnimation(keyPath: "strokeColor")
        anim.fromValue = NSColor(srgbRed: 0.39, green: 0.90, blue: 1.0, alpha: 1.0).cgColor
        anim.toValue = NSColor(srgbRed: 0.20, green: 0.68, blue: 1.0, alpha: 0.92).cgColor
        anim.duration = 0.22
        strokeLayer.add(anim, forKey: "stitchFlash")
    }
}

/// 实时低分辨率缩略长图画布（仅持有缩小后的条带图像，内存极小）
private final class LongScreenshotThumbCanvas: NSView {
    private var strips: [(image: NSImage, aspectHOverW: CGFloat)] = []
    private var footerImage: (image: NSImage, aspectHOverW: CGFloat)?
    private var displayWidth: CGFloat = 180

    override var isFlipped: Bool { true }

    func configureWidth(_ width: CGFloat) {
        displayWidth = max(100, width)
        recomputeSize()
    }

    func reset() {
        strips.removeAll()
        footerImage = nil
        recomputeSize()
    }

    func appendStrip(_ cgImage: CGImage, trimBottomRatioOfLast: CGFloat, footer: CGImage?) {
        // 将大尺寸条带一次性缩为 ≤220px 宽的缩略位图，并及时释放临时上下文
        autoreleasepool {
            guard let thumb = Self.makeThumb(cgImage, maxWidth: 220) else { return }
            if trimBottomRatioOfLast >= 0.999, !strips.isEmpty {
                strips.removeLast()
            } else if trimBottomRatioOfLast > 0, let last = strips.last {
                let keepRatio = max(0.05, min(1.0, 1.0 - trimBottomRatioOfLast))
                let newAspect = last.aspectHOverW * keepRatio
                if let trimmed = Self.cropTop(last.image, keepRatio: keepRatio) {
                    strips[strips.count - 1] = (trimmed, newAspect)
                } else {
                    strips[strips.count - 1] = (last.image, newAspect)
                }
            }
            let aspect = CGFloat(thumb.height) / CGFloat(max(1, thumb.width))
            let nsImg = NSImage(cgImage: thumb, size: NSSize(width: thumb.width, height: thumb.height))
            strips.append((nsImg, aspect))
            if let footer, let fThumb = Self.makeThumb(footer, maxWidth: 220) {
                let fAspect = CGFloat(fThumb.height) / CGFloat(max(1, fThumb.width))
                footerImage = (NSImage(cgImage: fThumb, size: NSSize(width: fThumb.width, height: fThumb.height)), fAspect)
            }
            recomputeSize()
        }
    }

    private func recomputeSize() {
        var totalH: CGFloat = 0
        for item in strips {
            totalH += item.aspectHOverW * displayWidth
        }
        if let f = footerImage {
            totalH += f.aspectHOverW * displayWidth
        }
        let newSize = NSSize(width: displayWidth, height: max(40, totalH.rounded(.up)))
        if frame.size != newSize {
            setFrameSize(newSize)
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.28).setFill()
        bounds.fill()
        var y: CGFloat = 0
        for item in strips {
            let h = item.aspectHOverW * displayWidth
            let rect = NSRect(x: 0, y: y, width: displayWidth, height: h)
            if rect.intersects(dirtyRect) {
                item.image.draw(in: rect, from: .zero, operation: .copy, fraction: 1.0, respectFlipped: true, hints: nil)
            }
            y += h
        }
        if let f = footerImage {
            let h = f.aspectHOverW * displayWidth
            let rect = NSRect(x: 0, y: y, width: displayWidth, height: h)
            if rect.intersects(dirtyRect) {
                f.image.draw(in: rect, from: .zero, operation: .copy, fraction: 1.0, respectFlipped: true, hints: nil)
            }
        }
    }

    private static func makeThumb(_ image: CGImage, maxWidth: Int) -> CGImage? {
        guard image.width > 0, image.height > 0 else { return nil }
        let w = min(maxWidth, image.width)
        let h = max(1, Int((Double(image.height) * Double(w) / Double(image.width)).rounded()))
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil, width: w, height: h,
            bitsPerComponent: 8, bytesPerRow: 0,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }

    private static func cropTop(_ image: NSImage, keepRatio: CGFloat) -> NSImage? {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let h = max(1, Int((Double(cg.height) * Double(keepRatio)).rounded()))
        guard let cropped = cg.cropping(to: CGRect(x: 0, y: 0, width: cg.width, height: h)) else { return nil }
        return NSImage(cgImage: cropped, size: NSSize(width: cropped.width, height: cropped.height))
    }
}

/// 侧边实时缩略图与控制浮窗
private final class LongScreenshotPreviewPanel: NSPanel {
    var onFinish: (() -> Void)?
    var onCancel: (() -> Void)?

    private let sizeLabel = NSTextField(labelWithString: "准备中…")
    private let hintLabel = NSTextField(labelWithString: "手动向下滚动即可拼接")
    private let statusDot = NSView()
    private let scrollView = NSScrollView()
    private let thumbCanvas = LongScreenshotThumbCanvas()
    private let finishButton = NSButton(title: "完成", target: nil, action: nil)
    private let cancelButton = NSButton(title: "取消", target: nil, action: nil)
    private var warningClearWork: DispatchWorkItem?

    init(frame: CGRect) {
        super.init(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        self.level = .screenSaver + 2
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = true
        self.isMovableByWindowBackground = true
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        self.worksWhenModal = true
        buildUI(size: frame.size)
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    private func buildUI(size: NSSize) {
        let root = NSView(frame: NSRect(origin: .zero, size: size))
        root.wantsLayer = true
        let tint = NSColor(srgbRed: 0.086, green: 0.086, blue: 0.114, alpha: 0.68)
        let backdrop = GlassBackdrop.install(in: root, cornerRadius: 14, tintColor: tint)
        let host = backdrop.contentHost

        // 顶部标题行
        statusDot.wantsLayer = true
        statusDot.layer?.cornerRadius = 4
        statusDot.layer?.backgroundColor = NSColor(srgbRed: 0.20, green: 0.84, blue: 0.29, alpha: 1).cgColor
        statusDot.translatesAutoresizingMaskIntoConstraints = false

        let titleLabel = NSTextField(labelWithString: "长截图")
        titleLabel.font = .systemFont(ofSize: 12.5, weight: .semibold)
        titleLabel.textColor = .white
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        sizeLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)
        sizeLabel.textColor = NSColor.white.withAlphaComponent(0.75)
        sizeLabel.alignment = .right
        sizeLabel.translatesAutoresizingMaskIntoConstraints = false

        // 缩略图滚动区域
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.wantsLayer = true
        scrollView.layer?.cornerRadius = 8
        scrollView.layer?.borderWidth = 0.8
        scrollView.layer?.borderColor = NSColor.white.withAlphaComponent(0.14).cgColor
        scrollView.layer?.masksToBounds = true
        thumbCanvas.configureWidth(max(120, size.width - 24))
        scrollView.documentView = thumbCanvas

        // 动态提示行
        hintLabel.font = .systemFont(ofSize: 10.5, weight: .medium)
        hintLabel.textColor = NSColor.white.withAlphaComponent(0.72)
        hintLabel.alignment = .center
        hintLabel.lineBreakMode = .byTruncatingTail
        hintLabel.translatesAutoresizingMaskIntoConstraints = false

        // 底部按钮行
        finishButton.target = self
        finishButton.action = #selector(finishTapped)
        finishButton.isBordered = false
        finishButton.wantsLayer = true
        finishButton.font = .systemFont(ofSize: 12, weight: .semibold)
        finishButton.contentTintColor = .white
        finishButton.layer?.cornerRadius = 8
        finishButton.layer?.backgroundColor = NSColor(srgbRed: 0.04, green: 0.52, blue: 1.0, alpha: 0.95).cgColor
        finishButton.toolTip = "完成拼接并进入标注编辑（Enter）"
        finishButton.translatesAutoresizingMaskIntoConstraints = false

        cancelButton.target = self
        cancelButton.action = #selector(cancelTapped)
        cancelButton.isBordered = false
        cancelButton.wantsLayer = true
        cancelButton.font = .systemFont(ofSize: 12, weight: .medium)
        cancelButton.contentTintColor = NSColor.white.withAlphaComponent(0.9)
        cancelButton.layer?.cornerRadius = 8
        cancelButton.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.14).cgColor
        cancelButton.toolTip = "取消长截图（Esc）"
        cancelButton.translatesAutoresizingMaskIntoConstraints = false

        host.addSubview(statusDot)
        host.addSubview(titleLabel)
        host.addSubview(sizeLabel)
        host.addSubview(scrollView)
        host.addSubview(hintLabel)
        host.addSubview(cancelButton)
        host.addSubview(finishButton)

        NSLayoutConstraint.activate([
            statusDot.leadingAnchor.constraint(equalTo: host.leadingAnchor, constant: 12),
            statusDot.topAnchor.constraint(equalTo: host.topAnchor, constant: 14),
            statusDot.widthAnchor.constraint(equalToConstant: 8),
            statusDot.heightAnchor.constraint(equalToConstant: 8),

            titleLabel.leadingAnchor.constraint(equalTo: statusDot.trailingAnchor, constant: 6),
            titleLabel.centerYAnchor.constraint(equalTo: statusDot.centerYAnchor),

            sizeLabel.trailingAnchor.constraint(equalTo: host.trailingAnchor, constant: -12),
            sizeLabel.centerYAnchor.constraint(equalTo: statusDot.centerYAnchor),
            sizeLabel.leadingAnchor.constraint(greaterThanOrEqualTo: titleLabel.trailingAnchor, constant: 6),

            scrollView.topAnchor.constraint(equalTo: statusDot.bottomAnchor, constant: 10),
            scrollView.leadingAnchor.constraint(equalTo: host.leadingAnchor, constant: 12),
            scrollView.trailingAnchor.constraint(equalTo: host.trailingAnchor, constant: -12),

            hintLabel.topAnchor.constraint(equalTo: scrollView.bottomAnchor, constant: 8),
            hintLabel.leadingAnchor.constraint(equalTo: host.leadingAnchor, constant: 10),
            hintLabel.trailingAnchor.constraint(equalTo: host.trailingAnchor, constant: -10),

            cancelButton.topAnchor.constraint(equalTo: hintLabel.bottomAnchor, constant: 8),
            cancelButton.leadingAnchor.constraint(equalTo: host.leadingAnchor, constant: 12),
            cancelButton.bottomAnchor.constraint(equalTo: host.bottomAnchor, constant: -12),
            cancelButton.heightAnchor.constraint(equalToConstant: 28),

            finishButton.topAnchor.constraint(equalTo: cancelButton.topAnchor),
            finishButton.leadingAnchor.constraint(equalTo: cancelButton.trailingAnchor, constant: 8),
            finishButton.trailingAnchor.constraint(equalTo: host.trailingAnchor, constant: -12),
            finishButton.bottomAnchor.constraint(equalTo: cancelButton.bottomAnchor),
            finishButton.widthAnchor.constraint(equalTo: cancelButton.widthAnchor, multiplier: 1.35),
            finishButton.heightAnchor.constraint(equalToConstant: 28),
        ])

        self.contentView = root
    }

    func applyUpdate(_ update: LongScreenshotUpdate) {
        sizeLabel.stringValue = "\(update.totalWidthPx) × \(update.totalHeightPx)"
        if let strip = update.previewStrip {
            thumbCanvas.appendStrip(strip, trimBottomRatioOfLast: update.trimBottomRatioOfLastHeight, footer: update.footerPreview)
            scrollToBottom()
        }
        switch update.kind {
        case .initial:
            setHint("手动向下滚动即可拼接", isWarning: false, autoReset: false)
        case .appended:
            statusDot.layer?.backgroundColor = NSColor(srgbRed: 0.20, green: 0.84, blue: 0.29, alpha: 1).cgColor
            setHint("已拼接 \(update.frameCount) 段 · 继续向下滚动", isWarning: false, autoReset: false)
        case .noMovement:
            break
        case .scrolledUp:
            setHint("检测到回滚，请继续向下滚动", isWarning: true, autoReset: true)
        case .lowConfidence(let reason):
            statusDot.layer?.backgroundColor = NSColor(srgbRed: 1.0, green: 0.72, blue: 0.15, alpha: 1).cgColor
            setHint(reason, isWarning: true, autoReset: true)
        case .limitReached:
            statusDot.layer?.backgroundColor = NSColor(srgbRed: 1.0, green: 0.72, blue: 0.15, alpha: 1).cgColor
            setHint("已达最大高度，请点「完成」", isWarning: true, autoReset: false)
        }
    }

    func setFinalizing(_ finalizing: Bool) {
        finishButton.isEnabled = !finalizing
        cancelButton.isEnabled = !finalizing
        finishButton.title = finalizing ? "合成中…" : "完成"
    }

    func cleanup() {
        warningClearWork?.cancel()
        warningClearWork = nil
        thumbCanvas.reset()
    }

    private func setHint(_ text: String, isWarning: Bool, autoReset: Bool) {
        warningClearWork?.cancel()
        warningClearWork = nil
        hintLabel.stringValue = text
        hintLabel.textColor = isWarning
            ? NSColor(srgbRed: 1.0, green: 0.84, blue: 0.30, alpha: 1.0)
            : NSColor.white.withAlphaComponent(0.72)
        if autoReset {
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.statusDot.layer?.backgroundColor = NSColor(srgbRed: 0.20, green: 0.84, blue: 0.29, alpha: 1).cgColor
                self.hintLabel.stringValue = "请放慢速度继续向下滚动"
                self.hintLabel.textColor = NSColor.white.withAlphaComponent(0.72)
            }
            warningClearWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: work)
        }
    }

    private func scrollToBottom() {
        guard let doc = scrollView.documentView else { return }
        let maxY = max(0, doc.bounds.height - scrollView.contentView.bounds.height)
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: maxY))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    @objc private func finishTapped() { onFinish?() }
    @objc private func cancelTapped() { onCancel?() }
}

/// 纯手动长截图采集控制器（同一时刻最多一个采集会话，结束即彻底清理）
@MainActor
final class LongScreenshotCaptureController {

    var onCompleted: ((LongScreenshotResult, CGRect, NSScreen?) -> Void)?
    var onCancelled: (() -> Void)?
    var onError: ((String) -> Void)?
    var onLog: ((String) -> Void)?

    private var engine: LongScreenshotEngine?
    private var borderPanel: LongScreenshotBorderPanel?
    private var previewPanel: LongScreenshotPreviewPanel?
    private var globalScrollMonitor: Any?
    private var localScrollMonitor: Any?
    private var localKeyMonitor: Any?

    private var selectionGlobalRect: CGRect = .zero
    private weak var targetScreen: NSScreen?
    private var isActive = false
    private var isFinalizing = false
    private var usingStream = false

    /// 兜底单帧模式用的节流与停稳补抓状态（仅 SCStream 失败时才启用）
    private var lastCaptureAt: CFAbsoluteTime = 0
    private var lastFlashAt: CFAbsoluteTime = 0
    private var captureInFlight = false
    private var needsRecapture = false
    private var pendingTrailingWork: DispatchWorkItem?
    private var activeTask: Task<Void, Never>?
    private let throttleInterval: CFAbsoluteTime = 0.06
    private let settleDelay: TimeInterval = 0.14

    var active: Bool { isActive }

    func start(
        globalSelectionRect: CGRect,
        screen: NSScreen,
        displayID: CGDirectDisplayID,
        scaleFactor: CGFloat,
        extraExcludedWindowIDs: Set<CGWindowID> = []
    ) {
        guard !isActive else { return }
        isActive = true
        isFinalizing = false
        usingStream = false
        selectionGlobalRect = globalSelectionRect
        targetScreen = screen
        lastCaptureAt = 0
        lastFlashAt = 0

        let border = LongScreenshotBorderPanel(selectionGlobalRect: globalSelectionRect)
        let previewFrame = LongScreenshotPolicy.previewPanelFrame(
            selectionGlobalRect: globalSelectionRect,
            screenVisibleFrame: screen.visibleFrame
        )
        let preview = LongScreenshotPreviewPanel(frame: previewFrame)
        preview.onFinish = { [weak self] in self?.finish() }
        preview.onCancel = { [weak self] in self?.cancel() }

        border.orderFrontRegardless()
        preview.orderFrontRegardless()
        borderPanel = border
        previewPanel = preview

        var excluded = extraExcludedWindowIDs
        if border.windowNumber > 0 { excluded.insert(CGWindowID(border.windowNumber)) }
        if preview.windowNumber > 0 { excluded.insert(CGWindowID(preview.windowNumber)) }

        let eng = LongScreenshotEngine(
            displayID: displayID,
            displayFrame: screen.frame,
            globalSelectionRect: globalSelectionRect,
            scaleFactor: scaleFactor,
            excludedWindowNumbers: excluded
        )
        eng.onLog = onLog
        eng.onUpdate = { [weak self] update in
            MainActor.assumeIsolated {
                self?.handleEngineUpdate(update)
            }
        }
        engine = eng

        installKeyMonitorOnly()

        activeTask = Task { @MainActor [weak self] in
            // 留极短一帧让原暗幕彻底退场，确保首帧干净无遮挡
            try? await Task.sleep(nanoseconds: 50_000_000)
            guard let self, self.isActive, !self.isFinalizing else { return }
            let ok = await eng.startStream()
            guard self.isActive, !self.isFinalizing else { return }
            if ok {
                self.usingStream = true
            } else {
                // 自动回退至单帧模式 + 滚动接力补抓
                self.usingStream = false
                self.installScrollMonitorsForFallback()
                let first = await eng.captureStep()
                guard self.isActive, !self.isFinalizing else { return }
                if let first {
                    self.lastCaptureAt = CFAbsoluteTimeGetCurrent()
                    self.handleEngineUpdate(first)
                } else {
                    self.onError?("无法捕获选区画面，请检查屏幕录制权限")
                    self.cancel()
                }
            }
        }
    }

    private func handleEngineUpdate(_ update: LongScreenshotUpdate) {
        guard isActive, !isFinalizing else { return }
        previewPanel?.applyUpdate(update)
        if case .appended = update.kind {
            let now = CFAbsoluteTimeGetCurrent()
            if now - lastFlashAt >= 0.35 {
                lastFlashAt = now
                borderPanel?.flashAppended()
            }
        }
    }

    func finish() {
        guard isActive, !isFinalizing else { return }
        isFinalizing = true
        pendingTrailingWork?.cancel()
        pendingTrailingWork = nil
        previewPanel?.setFinalizing(true)
        removeMonitors()

        let eng = engine
        let selRect = selectionGlobalRect
        let scr = targetScreen
        let wasFallback = !usingStream
        activeTask?.cancel()
        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            if wasFallback, let eng {
                if let tail = await eng.captureStep() {
                    self.previewPanel?.applyUpdate(tail)
                }
            }
            let result = await eng?.stopAndFinalize()
            self.cleanupUIAndState()
            if let result {
                self.onCompleted?(result, selRect, scr)
            } else {
                self.onError?("长截图合成失败，请重试")
                self.onCancelled?()
            }
        }
    }

    func cancel() {
        guard isActive else { return }
        let callback = onCancelled
        cleanupUIAndState()
        callback?()
    }

    func teardown() {
        cleanupUIAndState()
    }

    private func cleanupUIAndState() {
        isActive = false
        isFinalizing = false
        usingStream = false
        needsRecapture = false
        pendingTrailingWork?.cancel()
        pendingTrailingWork = nil
        activeTask?.cancel()
        activeTask = nil
        removeMonitors()

        previewPanel?.cleanup()
        previewPanel?.orderOut(nil)
        previewPanel?.close()
        previewPanel = nil

        borderPanel?.orderOut(nil)
        borderPanel?.close()
        borderPanel = nil

        engine?.resetAndRelease()
        engine = nil
        targetScreen = nil
        captureInFlight = false
    }

    // MARK: - 快捷键与兜底单帧滚动监听

    private func installKeyMonitorOnly() {
        if localKeyMonitor == nil {
            localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, self.isActive else { return event }
                if event.keyCode == 53 { self.cancel(); return nil }                     // Esc
                if event.keyCode == 36 || event.keyCode == 76 { self.finish(); return nil } // Enter
                return event
            }
        }
    }

    private func installScrollMonitorsForFallback() {
        if globalScrollMonitor == nil {
            globalScrollMonitor = NSEvent.addGlobalMonitorForEvents(matching: .scrollWheel) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleManualScrollEvent()
                }
            }
        }
        if localScrollMonitor == nil {
            localScrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                MainActor.assumeIsolated {
                    self?.handleManualScrollEvent()
                }
                return event
            }
        }
    }

    private func removeMonitors() {
        if let m = globalScrollMonitor { NSEvent.removeMonitor(m) }
        globalScrollMonitor = nil
        if let m = localScrollMonitor { NSEvent.removeMonitor(m) }
        localScrollMonitor = nil
        if let m = localKeyMonitor { NSEvent.removeMonitor(m) }
        localKeyMonitor = nil
    }

    private func handleManualScrollEvent() {
        guard isActive, !isFinalizing, !usingStream else { return }
        if let pf = previewPanel?.frame, pf.contains(NSEvent.mouseLocation) { return }

        pendingTrailingWork?.cancel()
        let trailing = DispatchWorkItem { [weak self] in
            self?.triggerCaptureOrQueue()
        }
        pendingTrailingWork = trailing
        DispatchQueue.main.asyncAfter(deadline: .now() + settleDelay, execute: trailing)

        let now = CFAbsoluteTimeGetCurrent()
        if now - lastCaptureAt >= throttleInterval {
            triggerCaptureOrQueue()
        }
    }

    private func triggerCaptureOrQueue() {
        guard isActive, !isFinalizing, !usingStream, let eng = engine else { return }
        if captureInFlight {
            // 不丢弃中间滚动，上一帧回来立刻接力再抓
            needsRecapture = true
            return
        }
        captureInFlight = true
        needsRecapture = false
        lastCaptureAt = CFAbsoluteTimeGetCurrent()
        Task { @MainActor [weak self] in
            let update = await eng.captureStep()
            guard let self else { return }
            self.captureInFlight = false
            guard self.isActive, !self.isFinalizing else { return }
            if let update {
                self.handleEngineUpdate(update)
            }
            if self.needsRecapture {
                self.needsRecapture = false
                self.triggerCaptureOrQueue()
            }
        }
    }
}
