// Copyright 2026 Toolbox. All rights reserved.
//
// ScreenRecordingUI.swift
// 录屏会话期 UI 组件集合（深空玻璃风格，仅会话期按需创建，结束立即销毁）：
// - ScreenRecordingLauncherPanel：打开录屏即弹出的「全屏 / 区域 / 窗口」选择面板 + 快捷开关
// - ScreenRecordingRegionPicker：跨屏暗幕拖拽选区 + 实时偶数像素尺寸 + 开始/重选/取消确认条
// - ScreenRecordingWindowPicker：窗口直选高亮覆盖层（单击选中即录）
// - ScreenRecordingBorderPanel：鼠标穿透的录制边框（hasShadow = false）
// - ScreenRecordingCountdownPanel：居中大数字倒数浮层
// - ScreenRecordingControlPanel：可拖拽悬浮控制胶囊（红点、计时、暂停/继续、停止、取消）
// - ScreenRecordingPreviewPanel：录制完成轻量预览浮窗（播放 / 访达 / 拷贝 / 删除 / 关闭）

import AppKit
import AVKit
import SwiftUI

// MARK: - 1. 启动选择面板（全屏 / 区域 / 窗口 + 快捷选项）

private struct ScreenRecordingLauncherView: View {
    let displays: [RecordingDisplayInfo]
    @State var selectedDisplayID: CGDirectDisplayID
    @ObservedObject var settingsService: SettingsService

    let onSelectDisplay: (RecordingDisplayInfo) -> Void
    let onSelectRegion: () -> Void
    let onSelectWindow: () -> Void
    let onOpenSettings: () -> Void
    let onClose: () -> Void

    private var selectedDisplay: RecordingDisplayInfo? {
        displays.first(where: { $0.id == selectedDisplayID }) ?? displays.first
    }

    var body: some View {
        VStack(spacing: 14) {
            // 顶栏
            HStack {
                HStack(spacing: 7) {
                    Image(systemName: "record.circle.fill")
                        .font(.system(size: 16))
                        .foregroundColor(Color(red: 1.0, green: 0.30, blue: 0.30))
                    Text("屏幕录制")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(.white)
                }
                Spacer()
                Button(action: onOpenSettings) {
                    HStack(spacing: 4) {
                        Image(systemName: "slider.horizontal.3")
                        Text("设置")
                    }
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.white.opacity(0.85))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(Color.white.opacity(0.11)))
                }
                .buttonStyle(.plain)

                Button(action: onClose) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 15))
                        .foregroundColor(.white.opacity(0.45))
                }
                .buttonStyle(.plain)
            }

            // 模式三选一（突出全屏 & 区域，同时包含单窗口）
            HStack(spacing: 10) {
                modeCard(
                    title: "录制全屏",
                    subtitle: selectedDisplay.map { "\($0.pixelWidth)×\($0.pixelHeight)" } ?? "整屏画面",
                    symbol: "display",
                    tint: Color(red: 0.25, green: 0.65, blue: 1.0)
                ) {
                    if let d = selectedDisplay {
                        onSelectDisplay(d)
                    }
                }

                modeCard(
                    title: "录制区域",
                    subtitle: "拖拽自由框选",
                    symbol: "viewfinder.rectangular",
                    tint: Color(red: 0.35, green: 0.85, blue: 0.72)
                ) {
                    onSelectRegion()
                }

                modeCard(
                    title: "录制窗口",
                    subtitle: "点选单个窗口",
                    symbol: "macwindow",
                    tint: Color(red: 0.75, green: 0.45, blue: 1.0)
                ) {
                    onSelectWindow()
                }
            }

            // 多屏切换（仅超过 1 块显示器时显示）
            if displays.count > 1 {
                HStack(spacing: 6) {
                    Text("全屏目标：")
                        .font(.system(size: 11))
                        .foregroundColor(.white.opacity(0.55))
                    ForEach(displays) { d in
                        let selected = d.id == selectedDisplay?.id
                        Button {
                            selectedDisplayID = d.id
                        } label: {
                            Text(d.isMain ? "\(d.name)（主屏）" : d.name)
                                .font(.system(size: 11, weight: selected ? .semibold : .regular))
                                .foregroundColor(selected ? .white : .white.opacity(0.65))
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(
                                    Capsule().fill(selected ? Color(red: 0.16, green: 0.56, blue: 1.0).opacity(0.85) : Color.white.opacity(0.08))
                                )
                        }
                        .buttonStyle(.plain)
                    }
                    Spacer()
                }
            }

            // 底部常用快捷选项（对齐 QuickRecorder）
            HStack(spacing: 8) {
                quickToggleChip(
                    title: "系统声音",
                    symbol: settingsService.screenRecordSystemAudio ? "speaker.wave.2.fill" : "speaker.slash",
                    isOn: settingsService.screenRecordSystemAudio
                ) {
                    settingsService.screenRecordSystemAudio.toggle()
                }

                quickToggleChip(
                    title: "鼠标光标",
                    symbol: "cursorarrow",
                    isOn: settingsService.screenRecordShowsCursor
                ) {
                    settingsService.screenRecordShowsCursor.toggle()
                }

                Button {
                    let next = settingsService.screenRecordCountdown == 0 ? 3 : (settingsService.screenRecordCountdown == 3 ? 5 : 0)
                    settingsService.screenRecordCountdown = next
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "timer")
                        Text(settingsService.screenRecordCountdown == 0 ? "无倒数" : "倒数 \(settingsService.screenRecordCountdown)s")
                    }
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.white.opacity(0.82))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(Color.white.opacity(0.09)))
                }
                .buttonStyle(.plain)

                Spacer()

                let codecLabel = (RecordingCodec(rawValue: settingsService.screenRecordCodec) ?? .hevc).shortName
                let containerLabel = (RecordingContainer(rawValue: settingsService.screenRecordContainer) ?? .mp4).displayName
                Text("\(codecLabel) · \(settingsService.screenRecordFPS)fps · \(containerLabel)")
                    .font(.system(size: 10))
                    .foregroundColor(.white.opacity(0.42))
            }
        }
        .padding(16)
        .frame(width: 448)
        .background(
            RoundedRectangle(cornerRadius: 16)
                .fill(Color(red: 0.11, green: 0.11, blue: 0.14).opacity(0.95))
                .overlay(
                    RoundedRectangle(cornerRadius: 16)
                        .stroke(Color.white.opacity(0.14), lineWidth: 0.8)
                )
        )
        .preferredColorScheme(.dark)
    }

    private func modeCard(title: String, subtitle: String, symbol: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 24, weight: .medium))
                    .foregroundColor(tint)
                    .frame(width: 44, height: 44)
                    .background(RoundedRectangle(cornerRadius: 12).fill(tint.opacity(0.14)))
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.white)
                Text(subtitle)
                    .font(.system(size: 10))
                    .foregroundColor(.white.opacity(0.55))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .background(
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color.white.opacity(0.06))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12)
                            .stroke(Color.white.opacity(0.10), lineWidth: 0.6)
                    )
            )
        }
        .buttonStyle(.plain)
    }

    private func quickToggleChip(title: String, symbol: String, isOn: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: symbol)
                Text(title)
            }
            .font(.system(size: 11, weight: .medium))
            .foregroundColor(isOn ? .white : .white.opacity(0.55))
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(
                Capsule().fill(isOn ? Color(red: 0.16, green: 0.56, blue: 1.0).opacity(0.85) : Color.white.opacity(0.08))
            )
        }
        .buttonStyle(.plain)
    }
}

@MainActor
final class ScreenRecordingLauncherPanel: NSPanel {

    private var escMonitor: Any?
    var onCancel: (() -> Void)?

    init(
        displays: [RecordingDisplayInfo],
        settingsService: SettingsService,
        onSelectDisplay: @escaping (RecordingDisplayInfo) -> Void,
        onSelectRegion: @escaping () -> Void,
        onSelectWindow: @escaping () -> Void,
        onOpenSettings: @escaping () -> Void,
        onClose: @escaping () -> Void
    ) {
        let defaultDisplayID = displays.first(where: { $0.isMain })?.id ?? displays.first?.id ?? CGMainDisplayID()
        let root = ScreenRecordingLauncherView(
            displays: displays,
            selectedDisplayID: defaultDisplayID,
            settingsService: settingsService,
            onSelectDisplay: onSelectDisplay,
            onSelectRegion: onSelectRegion,
            onSelectWindow: onSelectWindow,
            onOpenSettings: onOpenSettings,
            onClose: onClose
        )
        let host = NSHostingView(rootView: root)
        let fit = host.fittingSize
        let size = NSSize(width: max(448, fit.width), height: max(180, fit.height))
        super.init(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        self.level = .floating
        self.backgroundColor = .clear
        self.isOpaque = false
        self.hasShadow = true
        self.isMovableByWindowBackground = true
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        self.contentView = host
        self.center()
        self.onCancel = onClose
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    func present() {
        NSApp.activate(ignoringOtherApps: true)
        makeKeyAndOrderFront(nil)
        if escMonitor == nil {
            escMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                if event.keyCode == 53 {
                    self?.onCancel?()
                    return nil
                }
                return event
            }
        }
    }

    func dismiss() {
        if let m = escMonitor {
            NSEvent.removeMonitor(m)
            escMonitor = nil
        }
        orderOut(nil)
        close()
    }
}

// MARK: - 2. 跨屏区域框选器

@MainActor
final class ScreenRecordingRegionPicker {

    var onConfirm: ((CGRect, NSScreen, CGDirectDisplayID, CGFloat) -> Void)?
    var onCancel: (() -> Void)?

    private var panels: [NSPanel] = []
    private var escMonitor: Any?

    func start() {
        stop()
        for screen in NSScreen.screens {
            let panel = NSPanel(
                contentRect: screen.frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            panel.level = .screenSaver
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            let view = RegionPickerCanvasView(frame: NSRect(origin: .zero, size: screen.frame.size), screen: screen)
            view.onConfirm = { [weak self] globalRect, scr in
                guard let self else { return }
                let did = scr.displayID
                let scale = scr.backingScaleFactor
                self.stop()
                self.onConfirm?(globalRect, scr, did, scale)
            }
            view.onCancel = { [weak self] in
                guard let self else { return }
                self.stop()
                self.onCancel?()
            }
            panel.contentView = view
            panel.makeKeyAndOrderFront(nil)
            panels.append(panel)
        }
        NSCursor.crosshair.push()
        escMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 {
                self?.stop()
                self?.onCancel?()
                return nil
            }
            return event
        }
    }

    func stop() {
        if escMonitor != nil {
            if let m = escMonitor { NSEvent.removeMonitor(m) }
            escMonitor = nil
            NSCursor.pop()
        }
        for p in panels {
            p.orderOut(nil)
            p.close()
        }
        panels.removeAll()
    }
}

private final class RegionPickerCanvasView: NSView {
    private let screen: NSScreen
    var onConfirm: ((CGRect, NSScreen) -> Void)?
    var onCancel: (() -> Void)?

    private var dragStart: CGPoint?
    private var selectionRect: CGRect?
    private var actionBar: NSStackView?

    init(frame: NSRect, screen: NSScreen) {
        self.screen = screen
        super.init(frame: frame)
        wantsLayer = true
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.36).setFill()
        bounds.fill()

        guard let sel = selectionRect, sel.width >= 2, sel.height >= 2 else {
            drawHint("拖拽框选录屏区域，按 Esc 取消", at: CGPoint(x: bounds.midX, y: bounds.midY))
            return
        }

        // 镂空选区
        NSGraphicsContext.saveGraphicsState()
        NSColor.clear.setFill()
        sel.fill(using: .copy)
        NSGraphicsContext.restoreGraphicsState()

        // 清晰边框
        let path = NSBezierPath(rect: sel.insetBy(dx: -1, dy: -1))
        path.lineWidth = 2.0
        NSColor(srgbRed: 1.0, green: 0.34, blue: 0.32, alpha: 0.95).setStroke()
        path.stroke()

        // 偶数像素尺寸标签
        let dims = ScreenRecordingPolicy.pixelDimensions(
            pointSize: sel.size,
            scaleFactor: screen.backingScaleFactor,
            maxLongEdge: ScreenRecordingPolicy.recommendedMaxLongEdge(isHEVC: true)
        )
        let badgeText = "\(dims.width) × \(dims.height)"
        drawSizeBadge(badgeText, above: sel)
    }

    private func drawHint(_ text: String, at center: CGPoint) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 15, weight: .medium),
            .foregroundColor: NSColor.white.withAlphaComponent(0.92),
        ]
        let size = (text as NSString).size(withAttributes: attrs)
        let pill = NSRect(x: center.x - size.width / 2 - 16, y: center.y - size.height / 2 - 8, width: size.width + 32, height: size.height + 16)
        NSColor(srgbRed: 0.08, green: 0.08, blue: 0.11, alpha: 0.78).setFill()
        NSBezierPath(roundedRect: pill, xRadius: pill.height / 2, yRadius: pill.height / 2).fill()
        (text as NSString).draw(at: CGPoint(x: pill.minX + 16, y: pill.minY + 8), withAttributes: attrs)
    }

    private func drawSizeBadge(_ text: String, above sel: CGRect) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold),
            .foregroundColor: NSColor.white,
        ]
        let size = (text as NSString).size(withAttributes: attrs)
        let w = size.width + 16
        let h = size.height + 8
        let y = sel.maxY + 8 + h <= bounds.maxY - 8 ? sel.maxY + 8 : max(bounds.minY + 8, sel.maxY - h - 8)
        let x = max(bounds.minX + 8, min(sel.minX, bounds.maxX - w - 8))
        let pill = NSRect(x: x, y: y, width: w, height: h)
        NSColor(srgbRed: 0.08, green: 0.08, blue: 0.11, alpha: 0.85).setFill()
        NSBezierPath(roundedRect: pill, xRadius: 6, yRadius: 6).fill()
        (text as NSString).draw(at: CGPoint(x: pill.minX + 8, y: pill.minY + 4), withAttributes: attrs)
    }

    override func mouseDown(with event: NSEvent) {
        hideActionBar()
        let p = convert(event.locationInWindow, from: nil)
        dragStart = p
        selectionRect = CGRect(origin: p, size: .zero)
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = dragStart else { return }
        let p = convert(event.locationInWindow, from: nil)
        selectionRect = CGRect(
            x: min(start.x, p.x),
            y: min(start.y, p.y),
            width: abs(p.x - start.x),
            height: abs(p.y - start.y)
        ).intersection(bounds)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard let sel = selectionRect, sel.width >= 32, sel.height >= 32 else {
            selectionRect = nil
            dragStart = nil
            needsDisplay = true
            return
        }
        dragStart = nil
        showActionBar(for: sel)
    }

    private func showActionBar(for sel: CGRect) {
        hideActionBar()
        let startBtn = makeActionButton("开始录屏", color: NSColor(srgbRed: 0.94, green: 0.27, blue: 0.27, alpha: 1.0), action: #selector(confirmTapped))
        let reselectBtn = makeActionButton("重选", color: NSColor.white.withAlphaComponent(0.16), action: #selector(reselectTapped))
        let cancelBtn = makeActionButton("取消", color: NSColor.white.withAlphaComponent(0.12), action: #selector(cancelTapped))

        let stack = NSStackView(views: [startBtn, reselectBtn, cancelBtn])
        stack.orientation = .horizontal
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 10)
        stack.wantsLayer = true
        stack.layer?.backgroundColor = NSColor(srgbRed: 0.09, green: 0.09, blue: 0.12, alpha: 0.92).cgColor
        stack.layer?.cornerRadius = 18
        stack.layer?.borderWidth = 0.6
        stack.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor

        let fit = stack.fittingSize
        let x = max(bounds.minX + 12, min(sel.midX - fit.width / 2, bounds.maxX - fit.width - 12))
        var y = sel.minY - fit.height - 10
        if y < bounds.minY + 12 {
            y = sel.maxY + 10 + fit.height <= bounds.maxY - 12 ? sel.maxY + 10 : max(bounds.minY + 12, sel.minY + 12)
        }
        stack.frame = NSRect(origin: CGPoint(x: x, y: y), size: fit)
        addSubview(stack)
        actionBar = stack
    }

    private func makeActionButton(_ title: String, color: NSColor, action: Selector) -> NSButton {
        let btn = NSButton(title: title, target: self, action: action)
        btn.isBordered = false
        btn.wantsLayer = true
        btn.layer?.backgroundColor = color.cgColor
        btn.layer?.cornerRadius = 12
        btn.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        btn.contentTintColor = .white
        btn.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            btn.heightAnchor.constraint(equalToConstant: 24),
            btn.widthAnchor.constraint(greaterThanOrEqualToConstant: 56),
        ])
        return btn
    }

    private func hideActionBar() {
        actionBar?.removeFromSuperview()
        actionBar = nil
    }

    @objc private func confirmTapped() {
        guard let sel = selectionRect else { return }
        let globalRect = CGRect(
            x: screen.frame.minX + sel.minX,
            y: screen.frame.minY + sel.minY,
            width: sel.width,
            height: sel.height
        )
        onConfirm?(globalRect, screen)
    }

    @objc private func reselectTapped() {
        hideActionBar()
        selectionRect = nil
        needsDisplay = true
    }

    @objc private func cancelTapped() {
        onCancel?()
    }
}

// MARK: - 3. 单窗口直选覆盖层

@MainActor
final class ScreenRecordingWindowPicker {

    var onSelectWindow: ((RecordingWindowCandidate) -> Void)?
    var onCancel: (() -> Void)?

    private var panels: [NSPanel] = []
    private var candidates: [RecordingWindowCandidate] = []
    private var escMonitor: Any?

    func start() {
        stop()
        candidates = ScreenRecordingService.fetchWindowCandidates()
        for screen in NSScreen.screens {
            let panel = NSPanel(
                contentRect: screen.frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            panel.level = .screenSaver
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.acceptsMouseMovedEvents = true
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            let view = WindowPickerCanvasView(frame: NSRect(origin: .zero, size: screen.frame.size), screen: screen, candidates: candidates)
            view.onSelect = { [weak self] cand in
                guard let self else { return }
                self.stop()
                self.onSelectWindow?(cand)
            }
            view.onHoverChange = { [weak self] cand in
                self?.syncHoverAcrossPanels(cand)
            }
            panel.contentView = view
            panel.makeKeyAndOrderFront(nil)
            panels.append(panel)
        }
        NSCursor.pointingHand.push()
        escMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 {
                self?.stop()
                self?.onCancel?()
                return nil
            }
            return event
        }
    }

    private func syncHoverAcrossPanels(_ candidate: RecordingWindowCandidate?) {
        for p in panels {
            (p.contentView as? WindowPickerCanvasView)?.setHovered(candidate)
        }
    }

    func stop() {
        if escMonitor != nil {
            if let m = escMonitor { NSEvent.removeMonitor(m) }
            escMonitor = nil
            NSCursor.pop()
        }
        for p in panels {
            p.orderOut(nil)
            p.close()
        }
        panels.removeAll()
        candidates.removeAll()
    }
}

private final class WindowPickerCanvasView: NSView {
    private let screen: NSScreen
    private let candidates: [RecordingWindowCandidate]
    private var hovered: RecordingWindowCandidate?
    private var tracking: NSTrackingArea?

    var onSelect: ((RecordingWindowCandidate) -> Void)?
    var onHoverChange: ((RecordingWindowCandidate?) -> Void)?

    init(frame: NSRect, screen: NSScreen, candidates: [RecordingWindowCandidate]) {
        self.screen = screen
        self.candidates = candidates
        super.init(frame: frame)
        wantsLayer = true
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = tracking { removeTrackingArea(t) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    func setHovered(_ candidate: RecordingWindowCandidate?) {
        guard hovered?.windowID != candidate?.windowID else { return }
        hovered = candidate
        needsDisplay = true
    }

    override func mouseMoved(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        let global = CGPoint(x: screen.frame.minX + local.x, y: screen.frame.minY + local.y)
        let hit = candidates.first { $0.globalRect.contains(global) }
        onHoverChange?(hit)
    }

    override func mouseDown(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        let global = CGPoint(x: screen.frame.minX + local.x, y: screen.frame.minY + local.y)
        if let hit = candidates.first(where: { $0.globalRect.contains(global) }) {
            onSelect?(hit)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.28).setFill()
        bounds.fill()

        guard let cand = hovered else {
            let hint = "点击任意窗口开始录制，按 Esc 取消"
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 15, weight: .medium),
                .foregroundColor: NSColor.white.withAlphaComponent(0.92),
            ]
            let size = (hint as NSString).size(withAttributes: attrs)
            let pill = NSRect(x: bounds.midX - size.width / 2 - 16, y: bounds.midY - size.height / 2 - 8, width: size.width + 32, height: size.height + 16)
            NSColor(srgbRed: 0.08, green: 0.08, blue: 0.11, alpha: 0.78).setFill()
            NSBezierPath(roundedRect: pill, xRadius: pill.height / 2, yRadius: pill.height / 2).fill()
            (hint as NSString).draw(at: CGPoint(x: pill.minX + 16, y: pill.minY + 8), withAttributes: attrs)
            return
        }

        let localRect = CGRect(
            x: cand.globalRect.minX - screen.frame.minX,
            y: cand.globalRect.minY - screen.frame.minY,
            width: cand.globalRect.width,
            height: cand.globalRect.height
        ).intersection(bounds)
        guard !localRect.isNull, localRect.width >= 4, localRect.height >= 4 else { return }

        NSColor(srgbRed: 0.72, green: 0.42, blue: 1.0, alpha: 0.18).setFill()
        localRect.fill()
        let border = NSBezierPath(rect: localRect.insetBy(dx: 1, dy: 1))
        border.lineWidth = 3.0
        NSColor(srgbRed: 0.75, green: 0.45, blue: 1.0, alpha: 0.95).setStroke()
        border.stroke()

        let titlePart = cand.title.isEmpty ? cand.appName : "\(cand.appName) · \(cand.title)"
        let dims = ScreenRecordingPolicy.pixelDimensions(
            pointSize: cand.globalRect.size,
            scaleFactor: cand.scaleFactor,
            maxLongEdge: ScreenRecordingPolicy.recommendedMaxLongEdge(isHEVC: true)
        )
        let label = "\(titlePart)  (\(dims.width)×\(dims.height))"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12, weight: .semibold),
            .foregroundColor: NSColor.white,
        ]
        let size = (label as NSString).size(withAttributes: attrs)
        let pillW = min(localRect.width - 16, size.width + 20)
        guard pillW > 40 else { return }
        let pill = NSRect(x: localRect.midX - pillW / 2, y: localRect.midY - 14, width: pillW, height: 28)
        NSColor(srgbRed: 0.08, green: 0.08, blue: 0.12, alpha: 0.90).setFill()
        NSBezierPath(roundedRect: pill, xRadius: 14, yRadius: 14).fill()
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byTruncatingTail
        var drawAttrs = attrs
        drawAttrs[.paragraphStyle] = para
        (label as NSString).draw(in: NSRect(x: pill.minX + 10, y: pill.minY + 6, width: pill.width - 20, height: 18), withAttributes: drawAttrs)
    }
}

// MARK: - 4. 录制期间穿透边框

@MainActor
final class ScreenRecordingBorderPanel: NSPanel {

    init(globalRect: CGRect) {
        let pad: CGFloat = 3
        let panelFrame = globalRect.insetBy(dx: -pad, dy: -pad)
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
        self.contentView = RecordingBorderView(frame: NSRect(origin: .zero, size: panelFrame.size), padding: pad)
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class RecordingBorderView: NSView {
    private let padding: CGFloat

    init(frame: NSRect, padding: CGFloat) {
        self.padding = padding
        super.init(frame: frame)
        wantsLayer = true
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx: padding - 1, dy: padding - 1)
        let path = NSBezierPath(roundedRect: rect, xRadius: 3, yRadius: 3)
        path.lineWidth = 2.0
        path.setLineDash([6, 4], count: 2, phase: 0)
        NSColor(srgbRed: 1.0, green: 0.30, blue: 0.30, alpha: 0.85).setStroke()
        path.stroke()
    }
}

// MARK: - 5. 居中倒数浮层

@MainActor
final class ScreenRecordingCountdownPanel: NSPanel {
    private let label = NSTextField(labelWithString: "")

    init(screen: NSScreen) {
        let size = NSSize(width: 140, height: 140)
        let frame = NSRect(
            x: screen.frame.midX - size.width / 2,
            y: screen.frame.midY - size.height / 2,
            width: size.width,
            height: size.height
        )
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
        self.ignoresMouseEvents = true
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let box = NSView(frame: NSRect(origin: .zero, size: size))
        box.wantsLayer = true
        box.layer?.backgroundColor = NSColor(srgbRed: 0.08, green: 0.08, blue: 0.11, alpha: 0.88).cgColor
        box.layer?.cornerRadius = 28
        box.layer?.borderWidth = 1
        box.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor

        label.font = NSFont.monospacedDigitSystemFont(ofSize: 64, weight: .bold)
        label.textColor = .white
        label.alignment = .center
        label.frame = NSRect(x: 0, y: 30, width: size.width, height: 80)
        box.addSubview(label)
        self.contentView = box
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func update(seconds: Int) {
        label.stringValue = "\(seconds)"
    }
}

// MARK: - 6. 录制中悬浮控制条（可拖拽胶囊）

@MainActor
final class ScreenRecordingControlPanel: NSPanel {
    private let dotView = NSView()
    private let timeLabel = NSTextField(labelWithString: "00:00")
    private let pauseButton = NSButton()
    private var isPausedState = false

    var onTogglePause: (() -> Void)?
    var onStop: (() -> Void)?
    var onCancel: (() -> Void)?

    init(near screen: NSScreen) {
        let size = NSSize(width: 248, height: 42)
        let origin = CGPoint(x: screen.visibleFrame.midX - size.width / 2, y: screen.visibleFrame.maxY - size.height - 20)
        super.init(
            contentRect: NSRect(origin: origin, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        self.level = .screenSaver + 1
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = true
        self.isMovableByWindowBackground = true
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]

        let root = NSView(frame: NSRect(origin: .zero, size: size))
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor(srgbRed: 0.09, green: 0.09, blue: 0.12, alpha: 0.92).cgColor
        root.layer?.cornerRadius = size.height / 2
        root.layer?.borderWidth = 0.8
        root.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor

        dotView.wantsLayer = true
        dotView.layer?.backgroundColor = NSColor(srgbRed: 1.0, green: 0.27, blue: 0.27, alpha: 1.0).cgColor
        dotView.layer?.cornerRadius = 5
        dotView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            dotView.widthAnchor.constraint(equalToConstant: 10),
            dotView.heightAnchor.constraint(equalToConstant: 10),
        ])

        timeLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
        timeLabel.textColor = .white
        timeLabel.setContentHuggingPriority(.required, for: .horizontal)

        pauseButton.bezelStyle = .inline
        pauseButton.isBordered = false
        pauseButton.target = self
        pauseButton.action = #selector(pauseTapped)
        pauseButton.toolTip = "暂停 / 继续"
        pauseButton.contentTintColor = .white
        pauseButton.image = NSImage(systemSymbolName: "pause.fill", accessibilityDescription: "暂停")
        pauseButton.wantsLayer = true
        pauseButton.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.14).cgColor
        pauseButton.layer?.cornerRadius = 13
        pauseButton.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            pauseButton.widthAnchor.constraint(equalToConstant: 26),
            pauseButton.heightAnchor.constraint(equalToConstant: 26),
        ])

        let stopBtn = NSButton(title: "停止", target: self, action: #selector(stopTapped))
        stopBtn.isBordered = false
        stopBtn.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        stopBtn.contentTintColor = .white
        stopBtn.wantsLayer = true
        stopBtn.layer?.backgroundColor = NSColor(srgbRed: 0.94, green: 0.27, blue: 0.27, alpha: 1.0).cgColor
        stopBtn.layer?.cornerRadius = 13
        stopBtn.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            stopBtn.widthAnchor.constraint(equalToConstant: 52),
            stopBtn.heightAnchor.constraint(equalToConstant: 26),
        ])

        let cancelBtn = NSButton(image: NSImage(systemSymbolName: "xmark", accessibilityDescription: "取消") ?? NSImage(), target: self, action: #selector(cancelTapped))
        cancelBtn.isBordered = false
        cancelBtn.toolTip = "取消并丢弃本次录制"
        cancelBtn.contentTintColor = NSColor.white.withAlphaComponent(0.65)
        cancelBtn.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            cancelBtn.widthAnchor.constraint(equalToConstant: 22),
            cancelBtn.heightAnchor.constraint(equalToConstant: 22),
        ])

        let stack = NSStackView(views: [dotView, timeLabel, pauseButton, stopBtn, cancelBtn])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            stack.centerYAnchor.constraint(equalTo: root.centerYAnchor),
        ])

        self.contentView = root
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func update(elapsed: TimeInterval, paused: Bool) {
        timeLabel.stringValue = ScreenRecordingPolicy.formatDuration(elapsed)
        if paused != isPausedState {
            isPausedState = paused
            dotView.layer?.backgroundColor = paused
                ? NSColor(srgbRed: 1.0, green: 0.72, blue: 0.16, alpha: 1.0).cgColor
                : NSColor(srgbRed: 1.0, green: 0.27, blue: 0.27, alpha: 1.0).cgColor
            pauseButton.image = NSImage(systemSymbolName: paused ? "play.fill" : "pause.fill", accessibilityDescription: paused ? "继续" : "暂停")
        }
    }

    @objc private func pauseTapped() { onTogglePause?() }
    @objc private func stopTapped() { onStop?() }
    @objc private func cancelTapped() { onCancel?() }
}

// MARK: - 7. 录制完成轻量预览浮窗（AVPlayerView，关闭即销毁）

@MainActor
final class ScreenRecordingPreviewPanel: NSPanel {

    private var player: AVPlayer?
    private let playerView = AVPlayerView()
    private let result: RecordingCompletedResult
    var onClose: (() -> Void)?

    init(result: RecordingCompletedResult) {
        self.result = result
        let size = NSSize(width: 440, height: 320)
        super.init(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        self.title = "录屏完成"
        self.level = .floating
        self.appearance = NSAppearance(named: .darkAqua)
        self.backgroundColor = NSColor(srgbRed: 0.10, green: 0.10, blue: 0.13, alpha: 1.0)
        self.isReleasedWhenClosed = false
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let root = NSView(frame: NSRect(origin: .zero, size: size))

        let avPlayer = AVPlayer(url: result.fileURL)
        self.player = avPlayer
        playerView.player = avPlayer
        playerView.controlsStyle = .inline
        playerView.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(playerView)

        let infoText = "\(result.fileURL.lastPathComponent)  ·  \(ScreenRecordingPolicy.formatDuration(result.duration))  ·  \(result.pixelWidth)×\(result.pixelHeight)  ·  \(ScreenRecordingPolicy.formatFileSize(result.fileSizeBytes))"
        let infoLabel = NSTextField(labelWithString: infoText)
        infoLabel.font = NSFont.systemFont(ofSize: 11)
        infoLabel.textColor = NSColor.white.withAlphaComponent(0.72)
        infoLabel.lineBreakMode = .byTruncatingMiddle
        infoLabel.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(infoLabel)

        let revealBtn = makeBtn("在访达显示", primary: true, action: #selector(revealTapped))
        let copyBtn = makeBtn("拷贝文件", primary: false, action: #selector(copyTapped))
        let trashBtn = makeBtn("移入废纸篓", primary: false, action: #selector(trashTapped))
        let closeBtn = makeBtn("关闭", primary: false, action: #selector(closeTapped))

        let btnRow = NSStackView(views: [revealBtn, copyBtn, trashBtn, NSView(), closeBtn])
        btnRow.orientation = .horizontal
        btnRow.spacing = 8
        btnRow.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(btnRow)

        NSLayoutConstraint.activate([
            playerView.topAnchor.constraint(equalTo: root.topAnchor, constant: 10),
            playerView.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            playerView.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            playerView.bottomAnchor.constraint(equalTo: infoLabel.topAnchor, constant: -10),

            infoLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            infoLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            infoLabel.bottomAnchor.constraint(equalTo: btnRow.topAnchor, constant: -10),

            btnRow.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            btnRow.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            btnRow.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12),
            btnRow.heightAnchor.constraint(equalToConstant: 28),
        ])

        self.contentView = root
        self.minSize = NSSize(width: 380, height: 260)
        self.center()
        self.delegate = self
    }

    private func makeBtn(_ title: String, primary: Bool, action: Selector) -> NSButton {
        let btn = NSButton(title: title, target: self, action: action)
        btn.isBordered = false
        btn.wantsLayer = true
        btn.layer?.backgroundColor = (primary
            ? NSColor(srgbRed: 0.16, green: 0.56, blue: 1.0, alpha: 0.92)
            : NSColor.white.withAlphaComponent(0.12)).cgColor
        btn.layer?.cornerRadius = 8
        btn.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        btn.contentTintColor = .white
        btn.translatesAutoresizingMaskIntoConstraints = false
        btn.heightAnchor.constraint(equalToConstant: 26).isActive = true
        btn.widthAnchor.constraint(greaterThanOrEqualToConstant: 60).isActive = true
        return btn
    }

    func present() {
        NSApp.activate(ignoringOtherApps: true)
        makeKeyAndOrderFront(nil)
    }

    func tearDown() {
        player?.pause()
        playerView.player = nil
        player = nil
        delegate = nil
        orderOut(nil)
        close()
    }

    @objc private func revealTapped() {
        NSWorkspace.shared.activateFileViewerSelecting([result.fileURL])
    }

    @objc private func copyTapped() {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects([result.fileURL as NSURL])
        ToastHUD.show("✓ 已拷贝录屏文件")
    }

    @objc private func trashTapped() {
        do {
            try FileManager.default.trashItem(at: result.fileURL, resultingItemURL: nil)
            ToastHUD.show("已移入废纸篓")
            closeTapped()
        } catch {
            ToastHUD.show("移入废纸篓失败：\(error.localizedDescription)")
        }
    }

    @objc private func closeTapped() {
        tearDown()
        onClose?()
    }
}

extension ScreenRecordingPreviewPanel: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        player?.pause()
        playerView.player = nil
        player = nil
        onClose?()
    }
}
