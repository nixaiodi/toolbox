// Copyright 2026 Toolbox. All rights reserved.
//
// ScreenRecordingSessionControls.swift
// 仅在录屏进行期间存在的两个轻量控制器（平时 0 对象 / 0 状态栏项 / 0 热键监听）：
// 1. ScreenRecordingStatusBarController：顶部菜单栏紧凑显示「🔴 00:12 ⏸ ⏹」（不遮挡屏幕内容）
// 2. ScreenRecordingHotkeys：仅录制期注册的 Carbon 全局热键（默认 ⌘1 停止、⌘2 暂停/继续），停止即注销

import AppKit
import Carbon.HIToolbox
import Foundation

// MARK: - 1. 菜单栏临时录制控制项

@MainActor
final class ScreenRecordingStatusBarController {

    private var statusItem: NSStatusItem?
    private let dotView = StatusDotView()
    private let timeLabel = NSTextField(labelWithString: "00:00")
    private let pauseButton = NSButton()
    private let stopButton = NSButton()
    private var isPausedState = false
    private var lastTimeText = "00:00"
    private var lastElapsedSeconds: TimeInterval = 0
    private var currentLength: CGFloat = 98
    private var contextMenu: NSMenu?

    var onTogglePause: (() -> Void)?
    var onStop: (() -> Void)?
    var onToggleAnnotate: (() -> Void)?
    var onCancel: (() -> Void)?

    func show(stopHint: String, pauseHint: String, annotateHint: String? = nil) {
        guard statusItem == nil else { return }
        lastTimeText = "00:00"
        lastElapsedSeconds = 0
        isPausedState = false
        let width = ScreenRecordingPolicy.statusBarWidth(for: 0)
        currentLength = width
        let item = NSStatusBar.system.statusItem(withLength: width)
        guard let host = item.button else {
            NSStatusBar.system.removeStatusItem(item)
            return
        }
        host.title = ""
        host.image = nil
        host.isBordered = false
        host.bezelStyle = .inline

        let container = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 22))
        container.translatesAutoresizingMaskIntoConstraints = false

        dotView.isPaused = false
        dotView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            dotView.widthAnchor.constraint(equalToConstant: 7),
            dotView.heightAnchor.constraint(equalToConstant: 7),
        ])

        timeLabel.stringValue = "00:00"
        timeLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
        timeLabel.textColor = .labelColor
        timeLabel.setContentHuggingPriority(.required, for: .horizontal)

        pauseButton.bezelStyle = .inline
        pauseButton.isBordered = false
        pauseButton.target = self
        pauseButton.action = #selector(pauseTapped)
        pauseButton.image = NSImage(systemSymbolName: "pause.fill", accessibilityDescription: "暂停")
        pauseButton.contentTintColor = .labelColor
        pauseButton.toolTip = "暂停 / 继续（\(pauseHint)）"
        pauseButton.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            pauseButton.widthAnchor.constraint(equalToConstant: 18),
            pauseButton.heightAnchor.constraint(equalToConstant: 18),
        ])

        stopButton.bezelStyle = .inline
        stopButton.isBordered = false
        stopButton.target = self
        stopButton.action = #selector(stopTapped)
        stopButton.image = NSImage(systemSymbolName: "stop.circle.fill", accessibilityDescription: "结束")
        stopButton.contentTintColor = ToolboxGlassTheme.dangerRed
        stopButton.toolTip = "结束并保存（\(stopHint)）"
        stopButton.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            stopButton.widthAnchor.constraint(equalToConstant: 18),
            stopButton.heightAnchor.constraint(equalToConstant: 18),
        ])

        let stack = NSStackView(views: [dotView, timeLabel, pauseButton, stopButton])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 3.5
        stack.translatesAutoresizingMaskIntoConstraints = false

        container.addSubview(stack)
        host.addSubview(container)

        NSLayoutConstraint.activate([
            container.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            container.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            container.topAnchor.constraint(equalTo: host.topAnchor),
            container.bottomAnchor.constraint(equalTo: host.bottomAnchor),
            stack.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: container.centerYAnchor),
        ])

        // 右键菜单提供「取消并丢弃」逃生通道
        let menu = NSMenu()
        let pauseItem = NSMenuItem(title: "暂停 / 继续（\(pauseHint)）", action: #selector(pauseTapped), keyEquivalent: "")
        pauseItem.image = NSImage(systemSymbolName: "pause.fill", accessibilityDescription: nil)
        pauseItem.target = self
        menu.addItem(pauseItem)
        let stopItem = NSMenuItem(title: "结束并保存（\(stopHint)）", action: #selector(stopTapped), keyEquivalent: "")
        stopItem.image = NSImage(systemSymbolName: "stop.circle.fill", accessibilityDescription: nil)
        stopItem.target = self
        menu.addItem(stopItem)
        if let annotateHint {
            let annotateItem = NSMenuItem(title: "屏幕批注（\(annotateHint)）", action: #selector(annotateTapped), keyEquivalent: "")
            annotateItem.image = NSImage(systemSymbolName: "pencil.tip.crop.circle", accessibilityDescription: nil)
            annotateItem.target = self
            menu.addItem(annotateItem)
        }
        menu.addItem(NSMenuItem.separator())
        let cancelItem = NSMenuItem(title: "取消并丢弃本次录制…", action: #selector(cancelTapped), keyEquivalent: "")
        cancelItem.image = NSImage(systemSymbolName: "trash", accessibilityDescription: nil)
        cancelItem.target = self
        menu.addItem(cancelItem)
        host.menu = nil
        // 允许左键点各自按钮，右键弹菜单（使用右键监听器绑定在 container 上）
        let rightClick = NSClickGestureRecognizer(target: self, action: #selector(handleRightClick(_:)))
        rightClick.buttonMask = 0x2
        container.addGestureRecognizer(rightClick)
        self.contextMenu = menu

        self.statusItem = item
    }

    func update(elapsed: TimeInterval, paused: Bool) {
        lastElapsedSeconds = elapsed
        let formatted = ScreenRecordingPolicy.formatDuration(elapsed)
        if formatted != lastTimeText {
            lastTimeText = formatted
            timeLabel.stringValue = formatted
            let desiredLength = ScreenRecordingPolicy.statusBarWidth(for: elapsed)
            if desiredLength != currentLength, let item = statusItem {
                currentLength = desiredLength
                item.length = desiredLength
            }
        }
        if paused != isPausedState {
            isPausedState = paused
            dotView.isPaused = paused
            pauseButton.image = NSImage(systemSymbolName: paused ? "play.fill" : "pause.fill", accessibilityDescription: paused ? "继续" : "暂停")
        }
    }

    func hideAndDestroy() {
        if let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
        }
        contextMenu = nil
    }

    @objc private func pauseTapped() { onTogglePause?() }
    @objc private func stopTapped() { onStop?() }
    @objc private func annotateTapped() { onToggleAnnotate?() }
    @objc private func cancelTapped() {
        // 超过 5 秒的录制轻确认防误触（默认聚焦「继续录制」，按 Enter 不会误删）
        if lastElapsedSeconds >= 5.0 {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "确定丢弃本次录屏吗？"
            alert.informativeText = "已录制 \(ScreenRecordingPolicy.formatDuration(lastElapsedSeconds))，丢弃后无法恢复。"
            let keepBtn = alert.addButton(withTitle: "继续录制")
            keepBtn.keyEquivalent = "\r"
            let discardBtn = alert.addButton(withTitle: "取消并丢弃")
            discardBtn.hasDestructiveAction = true
            NSApp.activate(ignoringOtherApps: true)
            if alert.runModal() != .alertSecondButtonReturn {
                return
            }
        }
        onCancel?()
    }

    @objc private func handleRightClick(_ recognizer: NSClickGestureRecognizer) {
        guard let view = recognizer.view, let menu = contextMenu else { return }
        NSMenu.popUpContextMenu(menu, with: NSApp.currentEvent ?? NSEvent(), for: view)
    }
}

private final class StatusDotView: NSView {
    var isPaused: Bool = false {
        didSet { syncDotColor() }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 3.5
        syncDotColor()
    }

    required init?(coder: NSCoder) { return nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        syncDotColor()
    }

    private func syncDotColor() {
        let color = isPaused ? ToolboxGlassTheme.warningOrange : ToolboxGlassTheme.dangerRed
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = color.cgColor
        }
    }
}

// MARK: - 2. 仅录制期生效的 Carbon 全局热键（默认 ⌘1 停止 / ⌘2 暂停继续 / ⌃⌥D 屏幕批注）

final class ScreenRecordingHotkeys {

    private static let signature: OSType = 0x5442_5243 // 'TBRC'
    private static let stopID: UInt32 = 1
    private static let pauseID: UInt32 = 2
    private static let annotateID: UInt32 = 3

    private var stopRef: EventHotKeyRef?
    private var pauseRef: EventHotKeyRef?
    private var annotateRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    private static weak var activeInstance: ScreenRecordingHotkeys?

    var onStop: (() -> Void)?
    var onTogglePause: (() -> Void)?
    var onToggleAnnotate: (() -> Void)?

    @discardableResult
    func register(
        stopCombo: HotkeyCombo,
        pauseCombo: HotkeyCombo,
        annotateCombo: HotkeyCombo
    ) -> (stopOK: Bool, pauseOK: Bool, annotateOK: Bool) {
        unregister()
        Self.activeInstance = self

        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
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
                guard err == noErr, hotKeyID.signature == ScreenRecordingHotkeys.signature else {
                    return OSStatus(eventNotHandledErr)
                }
                let id = hotKeyID.id
                DispatchQueue.main.async {
                    guard let inst = ScreenRecordingHotkeys.activeInstance else { return }
                    if id == ScreenRecordingHotkeys.stopID {
                        inst.onStop?()
                    } else if id == ScreenRecordingHotkeys.pauseID {
                        inst.onTogglePause?()
                    } else if id == ScreenRecordingHotkeys.annotateID {
                        inst.onToggleAnnotate?()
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
            return (false, false, false)
        }

        let stopKeyID = EventHotKeyID(signature: Self.signature, id: Self.stopID)
        let stopStatus = RegisterEventHotKey(stopCombo.keyCode, stopCombo.modifiers, stopKeyID, GetApplicationEventTarget(), 0, &stopRef)

        let pauseKeyID = EventHotKeyID(signature: Self.signature, id: Self.pauseID)
        let pauseStatus = RegisterEventHotKey(pauseCombo.keyCode, pauseCombo.modifiers, pauseKeyID, GetApplicationEventTarget(), 0, &pauseRef)

        let annotateKeyID = EventHotKeyID(signature: Self.signature, id: Self.annotateID)
        let annotateStatus = RegisterEventHotKey(annotateCombo.keyCode, annotateCombo.modifiers, annotateKeyID, GetApplicationEventTarget(), 0, &annotateRef)

        return (stopStatus == noErr, pauseStatus == noErr, annotateStatus == noErr)
    }

    func unregister() {
        if let r = stopRef { UnregisterEventHotKey(r); stopRef = nil }
        if let r = pauseRef { UnregisterEventHotKey(r); pauseRef = nil }
        if let r = annotateRef { UnregisterEventHotKey(r); annotateRef = nil }
        if let h = handlerRef { RemoveEventHandler(h); handlerRef = nil }
        if Self.activeInstance === self {
            Self.activeInstance = nil
        }
    }

    deinit {
        unregister()
    }
}
