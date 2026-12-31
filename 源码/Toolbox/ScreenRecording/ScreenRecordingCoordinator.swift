// Copyright 2026 Toolbox. All rights reserved.
//
// ScreenRecordingCoordinator.swift
// 录屏会话总编排器（严格 0 驻留设计）：
// - 平时未打开录屏时 `active` 恒为 nil，无常驻对象 / Stream / Timer / EventTap / 热键 / 缓存
// - 支持一级「全屏 / 区域 / 窗口」与二级「选择显示器」「选择窗口（缩略图网格）」
// - 单窗口录制时自动激活并前置目标窗口，按用户开关自动隐藏其他可见应用并在结束/取消/异常退出时恢复

import AppKit
import ApplicationServices
import AVFoundation
import Darwin
import Foundation

@MainActor
final class ScreenRecordingCoordinator {

    /// 当前活跃的录屏会话（平时恒为 nil，零驻留）
    nonisolated(unsafe) static private(set) var active: ScreenRecordingCoordinator?
    /// 仅在录制期间指向当前引擎，供 SIGTERM / applicationWillTerminate 无锁安全同步收尾
    nonisolated(unsafe) static private(set) var activeService: ScreenRecordingService?

    /// 供设置页在不启动录屏的情况下直接打开「录制设置与屏蔽列表」弹窗（关闭即释放）
    private static var standaloneSettingsWindow: ScreenRecordingSettingsWindowController?

    static var isActivelyRecording: Bool {
        guard let cur = active else { return false }
        return cur.state == .recording || cur.state == .paused || cur.state == .finalizing
    }

    static var currentElapsedFormatted: String {
        guard let cur = active, let svc = cur.service else { return "00:00" }
        return ScreenRecordingPolicy.formatDuration(svc.currentElapsedSeconds)
    }

    static func openLauncher(settings: SettingsService) {
        if let existing = active {
            if let launcher = existing.launcherPanel {
                NSApp.activate(ignoringOtherApps: true)
                launcher.makeKeyAndOrderFront(nil)
            } else if existing.state == .recording || existing.state == .paused {
                ToastHUD.show("正在录屏中，请先停止当前录制")
            } else if existing.state == .finalizing {
                ToastHUD.show("正在保存上一段录屏，请稍候")
            } else if case .countdown = existing.state {
                ToastHUD.show("即将开始录屏，按 Esc 可取消")
            } else if existing.regionPicker != nil {
                ToastHUD.show("正在框选录屏区域，请先完成或按 Esc 取消")
            } else if existing.permissionGate != nil {
                ToastHUD.show("正在等待系统授权，请先完成")
            } else if let card = existing.cornerCardPanel {
                card.orderFrontRegardless()
            } else if let preview = existing.previewPanel {
                NSApp.activate(ignoringOtherApps: true)
                preview.makeKeyAndOrderFront(nil)
            }
            return
        }
        guard !settings.isCleaningModeActive else { return }
        let coord = ScreenRecordingCoordinator(settings: settings)
        active = coord
        coord.showLauncher()
    }

    /// 菜单栏右键菜单便捷入口：正在录屏时直接停止保存，否则弹出启动选择面板。
    static func toggleFromMenuBar(settings: SettingsService) {
        if let existing = active, existing.state == .recording || existing.state == .paused {
            existing.stopAndSave()
        } else {
            openLauncher(settings: settings)
        }
    }

    /// 供截图选区工具栏调用：直接以当前选区启动区域录屏。
    static func startRegionDirectly(
        globalRect: CGRect,
        screen: NSScreen,
        displayID: CGDirectDisplayID,
        scaleFactor: CGFloat,
        settings: SettingsService
    ) {
        if let existing = active {
            switch existing.state {
            case .recording, .paused:
                ToastHUD.show("正在录屏中，请先停止当前录制")
                return
            case .finalizing:
                ToastHUD.show("正在保存上一段录屏，请稍候")
                return
            case .countdown:
                ToastHUD.show("即将开始录屏，请先等待或按 Esc 取消")
                return
            default:
                break
            }
        }
        active?.forceCleanupAll()
        NotificationCenter.default.post(name: MenuBarController.requestCloseNotification, object: nil)
        let coord = ScreenRecordingCoordinator(settings: settings)
        active = coord
        let target = RecordingTarget.region(
            displayID: displayID,
            globalRect: globalRect,
            screenFrame: screen.frame,
            scaleFactor: scaleFactor
        )
        coord.beginWithCountdownIfNeeded(target: target, hostScreen: screen, borderRect: globalRect, badgeTitle: nil)
    }

    static func openSettings(settings: SettingsService) {
        if standaloneSettingsWindow == nil {
            let ctrl = ScreenRecordingSettingsWindowController()
            ctrl.onClose = {
                standaloneSettingsWindow = nil
            }
            standaloneSettingsWindow = ctrl
        }
        standaloneSettingsWindow?.show(settingsService: settings)
    }

    /// 供 AppDelegate.applicationWillTerminate 与 SIGTERM 调用的有界同步收尾。
    nonisolated static func stopSynchronouslyForTermination() {
        activeService?.finishSynchronouslyForTermination(timeout: 1.8)
    }

    // MARK: - 实例状态（仅会话期存在）

    private weak var settings: SettingsService?
    private(set) var state: RecordingState = .idle
    private var service: ScreenRecordingService?
    private var launcherPanel: ScreenRecordingLauncherPanel?
    private var regionPicker: ScreenRecordingRegionPicker?
    private var borderPanel: ScreenRecordingBorderPanel?
    private var countdownPanel: ScreenRecordingCountdownPanel?
    private var statusBarControl: ScreenRecordingStatusBarController?
    private var recordingHotkeys: ScreenRecordingHotkeys?
    private var annotationController: ScreenRecordingAnnotationController?
    private var activeTarget: RecordingTarget?
    private var cornerCardPanel: ScreenRecordingCornerCardPanel?
    private var previewPanel: ScreenRecordingPreviewPanel?
    private var lastHostScreenID: CGDirectDisplayID = CGMainDisplayID()
    private var settingsWindow: ScreenRecordingSettingsWindowController?
    private var timer: Timer?
    private var countdownTimer: Timer?
    private var countdownLocalEscMonitor: Any?
    private var countdownGlobalEscMonitor: Any?
    private var sleepObserver: NSObjectProtocol?
    private var screenLockObserver: NSObjectProtocol?
    private var displayParamsObserver: NSObjectProtocol?
    private var screenSnapshotAtStart: [(id: CGDirectDisplayID, frame: CGRect, scale: CGFloat)] = []
    private var sleepAssertion: NSObjectProtocol?
    private var permissionGate: PermissionGate?

    private init(settings: SettingsService) {
        self.settings = settings
    }

    // MARK: - 1. 启动选择面板（一级模式 / 二级显示器 / 二级窗口）

    private func showLauncher() {
        guard let settings else { releaseIfIdle(); return }
        NotificationCenter.default.post(name: MenuBarController.requestCloseNotification, object: nil)
        state = .selecting
        let panel = ScreenRecordingLauncherPanel(
            settingsService: settings,
            onSelectDisplay: { [weak self] info in
                self?.handlePickDisplay(info)
            },
            onSelectRegion: { [weak self] in
                self?.handlePickRegion()
            },
            onSelectWindow: { [weak self] candidate in
                self?.handlePickWindow(candidate)
            },
            onOpenSettings: { [weak self] in
                self?.openSettingsInsideSession()
            },
            onClose: { [weak self] in
                self?.forceCleanupAll()
            }
        )
        launcherPanel = panel
        panel.present()
    }

    private func openSettingsInsideSession() {
        guard let settings else { return }
        if settingsWindow == nil {
            let ctrl = ScreenRecordingSettingsWindowController()
            ctrl.onClose = { [weak self] in
                self?.settingsWindow = nil
            }
            settingsWindow = ctrl
        }
        settingsWindow?.show(settingsService: settings)
    }

    private func dismissLauncher() {
        launcherPanel?.dismiss()
        launcherPanel = nil
    }

    private func handlePickDisplay(_ info: RecordingDisplayInfo) {
        dismissLauncher()
        let screen = NSScreen.screens.first(where: { $0.displayID == info.id }) ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen else {
            releaseIfIdle()
            return
        }
        let target = RecordingTarget.display(displayID: info.id, frame: info.frame, scaleFactor: info.scaleFactor)
        beginWithCountdownIfNeeded(target: target, hostScreen: screen, borderRect: nil, badgeTitle: info.name)
    }

    private func handlePickRegion() {
        guard let settings else { releaseIfIdle(); return }
        NotificationCenter.default.post(name: MenuBarController.requestCloseNotification, object: nil)
        dismissLauncher()
        let picker = ScreenRecordingRegionPicker()
        picker.onConfirm = { [weak self] globalRect, screen, displayID, scale in
            self?.regionPicker = nil
            let target = RecordingTarget.region(
                displayID: displayID,
                globalRect: globalRect,
                screenFrame: screen.frame,
                scaleFactor: scale
            )
            self?.beginWithCountdownIfNeeded(target: target, hostScreen: screen, borderRect: globalRect, badgeTitle: nil)
        }
        picker.onCancel = { [weak self] in
            guard let self else { return }
            self.regionPicker = nil
            // 从启动面板进入区域框选时，按 Esc 退回启动面板便于改选全屏/窗口
            self.showLauncher()
        }
        regionPicker = picker
        picker.start(settingsService: settings)
    }

    private func handlePickWindow(_ candidate: RecordingWindowCandidate) {
        dismissLauncher()
        let screen = NSScreen.screens.first(where: { $0.frame.intersects(candidate.globalRect) }) ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen else {
            releaseIfIdle()
            return
        }
        let badge = candidate.title.isEmpty ? candidate.appName : "\(candidate.appName) · \(candidate.title)"
        let target = RecordingTarget.window(
            windowID: candidate.windowID,
            ownerPID: candidate.ownerPID,
            frame: candidate.globalRect,
            scaleFactor: candidate.scaleFactor,
            title: candidate.title
        )
        // 单窗口模式不画覆盖全屏的虚线红框（避免在用户切出其他窗口时穿帮/挡视线），
        // 画面层由 SCContentFilter(desktopIndependentWindow:) 严格隔离。
        beginWithCountdownIfNeeded(target: target, hostScreen: screen, borderRect: nil, badgeTitle: badge)
    }

    // MARK: - 2. 权限检查 + 目标窗口聚焦隐藏 + 倒数 + 正式录屏

    private func beginWithCountdownIfNeeded(
        target: RecordingTarget,
        hostScreen: NSScreen,
        borderRect: CGRect?,
        badgeTitle: String?
    ) {
        // 复用现有屏幕录制权限门禁，不新增任何 Info.plist 权限键
        if !CGPreflightScreenCaptureAccess() {
            let gate = PermissionGate()
            gate.onAbandon = { [weak self] in
                self?.permissionGate = nil
                self?.releaseIfIdle()
            }
            self.permissionGate = gate
            _ = gate.ensure { [weak self] in
                self?.permissionGate = nil
                self?.beginWithCountdownIfNeeded(target: target, hostScreen: hostScreen, borderRect: borderRect, badgeTitle: badgeTitle)
            } onGranted: { [weak self] in
                self?.permissionGate = nil
                self?.beginWithCountdownIfNeeded(target: target, hostScreen: hostScreen, borderRect: borderRect, badgeTitle: badgeTitle)
            }
            return
        }

        settingsWindow?.close()
        settingsWindow = nil

        guard let settings else { releaseIfIdle(); return }
        var config = RecordingConfig.from(settings: settings)

        // 若开启了麦克风：按需检查/请求麦克风权限（拒授时不阻断录屏，仅提示并继续录画面+系统音）
        if config.recordMicrophone {
            let status = AVCaptureDevice.authorizationStatus(for: .audio)
            if status == .notDetermined {
                let hostScreenID = hostScreen.displayID
                AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                    Task { @MainActor in
                        if !granted {
                            ToastHUD.show("未授予麦克风权限，本次仅录制画面与系统声音", duration: 2.6)
                        }
                        guard let self,
                              let resolvedScreen = NSScreen.screens.first(where: { $0.displayID == hostScreenID })
                                ?? NSScreen.main ?? NSScreen.screens.first else {
                            self?.releaseIfIdle()
                            return
                        }
                        self.beginWithCountdownIfNeeded(target: target, hostScreen: resolvedScreen, borderRect: borderRect, badgeTitle: badgeTitle)
                    }
                }
                return
            } else if status == .denied || status == .restricted {
                config.recordMicrophone = false
                ToastHUD.show("麦克风未授权（可在系统设置开启），本次仅录制画面与系统声音", duration: 2.6)
            }
        }

        // 若为单窗口录制：仅前置目标窗口，不隐藏其他应用（画面层由 SCContentFilter 严格隔离）
        if case .window(_, let ownerPID, _, _, let winTitle) = target {
            focusWindow(ownerPID: ownerPID, title: winTitle)
        }

        let countdown = config.countdownSeconds
        if countdown > 0 {
            let hostScreenID = hostScreen.displayID
            let panel = ScreenRecordingCountdownPanel(screen: hostScreen)
            var remaining = countdown
            panel.update(seconds: remaining)
            panel.orderFront(nil)
            countdownPanel = panel
            state = .countdown(remaining: remaining)
            installSystemEventObservers()
            let cTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] t in
                Task { @MainActor in
                    guard let self else { t.invalidate(); return }
                    remaining -= 1
                    if remaining <= 0 {
                        t.invalidate()
                        self.countdownTimer = nil
                        self.removeCountdownEscMonitors()
                        self.countdownPanel?.orderOut(nil)
                        self.countdownPanel?.close()
                        self.countdownPanel = nil
                        guard let resolvedScreen = NSScreen.screens.first(where: { $0.displayID == hostScreenID })
                                ?? NSScreen.main ?? NSScreen.screens.first else {
                            self.releaseIfIdle()
                            return
                        }
                        self.startCapture(target: target, config: config, hostScreen: resolvedScreen, borderRect: borderRect, badgeTitle: badgeTitle)
                    } else {
                        self.state = .countdown(remaining: remaining)
                        self.countdownPanel?.update(seconds: remaining)
                    }
                }
            }
            cTimer.tolerance = 0.15
            countdownTimer = cTimer
            installCountdownEscMonitors()
        } else {
            startCapture(target: target, config: config, hostScreen: hostScreen, borderRect: borderRect, badgeTitle: badgeTitle)
        }
    }

    private func installCountdownEscMonitors() {
        removeCountdownEscMonitors()
        countdownLocalEscMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 {
                self?.cancelCountdown()
                return nil
            }
            return event
        }
        countdownGlobalEscMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 {
                Task { @MainActor in
                    self?.cancelCountdown()
                }
            }
        }
    }

    private func removeCountdownEscMonitors() {
        if let m = countdownLocalEscMonitor {
            NSEvent.removeMonitor(m)
            countdownLocalEscMonitor = nil
        }
        if let m = countdownGlobalEscMonitor {
            NSEvent.removeMonitor(m)
            countdownGlobalEscMonitor = nil
        }
    }

    private func cancelCountdown(notice: String = "已取消录屏") {
        guard case .countdown = state else { return }
        countdownTimer?.invalidate()
        countdownTimer = nil
        removeCountdownEscMonitors()
        releaseSystemObservers()
        countdownPanel?.orderOut(nil)
        countdownPanel?.close()
        countdownPanel = nil
        ToastHUD.show(notice, duration: 1.6)
        releaseIfIdle()
    }

    private func focusWindow(ownerPID: pid_t, title: String) {
        if let targetApp = NSRunningApplication(processIdentifier: ownerPID) {
            if targetApp.isHidden {
                targetApp.unhide()
            }
            targetApp.activate(options: [])
        }
        // 通过辅助功能把匹配标题的具体窗口 raise 到最前（无权限时静默跳过）
        if AXIsProcessTrusted() {
            let axApp = AXUIElementCreateApplication(ownerPID)
            var value: CFTypeRef?
            if AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &value) == .success,
               let axWindows = value as? [AXUIElement] {
                if !title.isEmpty,
                   let match = axWindows.first(where: { win in
                       var tRef: CFTypeRef?
                       if AXUIElementCopyAttributeValue(win, kAXTitleAttribute as CFString, &tRef) == .success,
                          let t = tRef as? String {
                           return t == title
                       }
                       return false
                   }) {
                    AXUIElementPerformAction(match, kAXRaiseAction as CFString)
                } else if let first = axWindows.first {
                    AXUIElementPerformAction(first, kAXRaiseAction as CFString)
                }
            }
        }
        Logger.info("单窗口录屏：已前置目标窗口(pid=\(ownerPID))，不隐藏其他应用", module: "ScreenRecording")
    }

    private func startCapture(
        target: RecordingTarget,
        config: RecordingConfig,
        hostScreen: NSScreen,
        borderRect: CGRect?,
        badgeTitle: String?
    ) {
        // 区域录制仅显示鼠标穿透虚线边框（hasShadow = false），不再在屏幕上放置悬浮控制窗
        var excludedWinNums: [Int] = []
        if let rect = borderRect {
            let border = ScreenRecordingBorderPanel(globalRect: rect)
            border.orderFront(nil)
            borderPanel = border
            if border.windowNumber > 0 {
                excludedWinNums.append(border.windowNumber)
            }
        }

        // 记录本次录制所在显示器，完成后把右下角卡片放到同一块屏的右下角
        lastHostScreenID = hostScreen.displayID
        activeTarget = target

        // 时间、暂停/继续、结束、批注按钮全部放到顶部菜单栏临时状态项中，结束即销毁
        let stopCombo = settings?.screenRecordStopHotkey ?? HotkeyCombo(keyCode: 18, modifiers: HotkeyCombo.command)
        let pauseCombo = settings?.screenRecordPauseHotkey ?? HotkeyCombo(keyCode: 19, modifiers: HotkeyCombo.command)
        let annotateCombo = settings?.screenRecordAnnotateHotkey ?? HotkeyCombo(keyCode: 2, modifiers: HotkeyCombo.control | HotkeyCombo.option)

        let barCtrl = ScreenRecordingStatusBarController()
        barCtrl.onTogglePause = { [weak self] in self?.togglePause() }
        barCtrl.onToggleAnnotate = { [weak self] in self?.toggleAnnotation() }
        barCtrl.onStop = { [weak self] in self?.stopAndSave() }
        barCtrl.onCancel = { [weak self] in self?.cancelAndDiscard() }
        barCtrl.show(stopHint: stopCombo.displayFull, pauseHint: pauseCombo.displayFull, annotateHint: annotateCombo.displayFull)
        statusBarControl = barCtrl

        // 仅在录制期间注册全局快捷键（默认 ⌘1 停止保存 / ⌘2 暂停继续 / ⌃⌥D 屏幕批注），平时 0 监听
        let hotkeys = ScreenRecordingHotkeys()
        hotkeys.onStop = { [weak self] in self?.stopAndSave() }
        hotkeys.onTogglePause = { [weak self] in self?.togglePause() }
        hotkeys.onToggleAnnotate = { [weak self] in self?.toggleAnnotation() }
        let regResult = hotkeys.register(stopCombo: stopCombo, pauseCombo: pauseCombo, annotateCombo: annotateCombo)
        if !regResult.stopOK || !regResult.pauseOK || !regResult.annotateOK {
            var failed: [String] = []
            if !regResult.stopOK { failed.append("结束(\(stopCombo.displayFull))") }
            if !regResult.pauseOK { failed.append("暂停(\(pauseCombo.displayFull))") }
            if !regResult.annotateOK { failed.append("批注(\(annotateCombo.displayFull))") }
            ToastHUD.show("快捷键被占用：\(failed.joined(separator: "、"))，请使用顶部菜单栏控制", duration: 3.2)
        }
        recordingHotkeys = hotkeys

        // 防睡眠断言（仅录屏会话期持有，停止即释放）
        if sleepAssertion == nil {
            sleepAssertion = ProcessInfo.processInfo.beginActivity(
                options: [.idleSystemSleepDisabled, .idleDisplaySleepDisabled],
                reason: "工具箱正在进行屏幕录制"
            )
        }
        installSystemEventObservers()

        let svc = ScreenRecordingService()
        svc.onLog = { msg in Logger.info(msg, module: "ScreenRecording") }
        svc.onNotice = { msg in
            Task { @MainActor in
                ToastHUD.show(msg, duration: 2.8)
            }
        }
        svc.onUnexpectedStop = { [weak self] err in
            self?.stopAndSave(unexpected: true, notice: "录制已结束：\(err.localizedDescription)")
        }
        service = svc
        Self.activeService = svc
        state = .recording

        startDurationTimer()

        Task {
            do {
                _ = try await svc.start(
                    target: target,
                    config: config,
                    excludedOverlayWindowNumbers: excludedWinNums
                )
                if self.state == .recording,
                   let ctrl = self.annotationController,
                   ctrl.isOpen {
                    await svc.updateAnnotationWindows(
                        ctrl.activeOverlayWindowNumbers,
                        excludingToolbarWindowNumbers: ctrl.activeToolbarWindowNumbers
                    )
                }
            } catch {
                Logger.warning("启动录屏失败：\(error.localizedDescription)", module: "ScreenRecording")
                ToastHUD.show("启动录屏失败：\(error.localizedDescription)", duration: 3.0)
                self.forceCleanupAll()
            }
        }
    }

    private func toggleAnnotation() {
        guard state == .recording || state == .paused, let target = activeTarget else { return }
        let hostScreen: NSScreen?
        let overlayFrame: CGRect?
        switch target {
        case .display(let displayID, _, _), .region(let displayID, _, _, _):
            hostScreen = NSScreen.screens.first(where: { $0.displayID == displayID })
                ?? NSScreen.screens.first(where: { $0.displayID == lastHostScreenID })
                ?? NSScreen.main ?? NSScreen.screens.first
            overlayFrame = nil
        case .window(_, _, let winFrame, _, _):
            let screen = NSScreen.screens.first(where: { $0.frame.intersects(winFrame) })
                ?? NSScreen.screens.first(where: { $0.displayID == lastHostScreenID })
                ?? NSScreen.main ?? NSScreen.screens.first
            hostScreen = screen
            if let screen {
                let clipped = winFrame.intersection(screen.frame)
                overlayFrame = clipped.isNull || clipped.width < 40 || clipped.height < 40 ? nil : clipped
            } else {
                overlayFrame = nil
            }
        }
        guard let screen = hostScreen else { return }

        if annotationController == nil {
            let ctrl = ScreenRecordingAnnotationController()
            ctrl.onWindowVisibilityChanged = { [weak self] included, excluded in
                guard let svc = self?.service else { return }
                Task {
                    await svc.updateAnnotationWindows(included, excludingToolbarWindowNumbers: excluded)
                }
            }
            annotationController = ctrl
        }
        let hint = settings?.screenRecordAnnotateHotkey.displayFull ?? "⌃⌥D"
        annotationController?.toggle(on: screen, overlayFrame: overlayFrame, hotkeyHint: hint)
    }

    // MARK: - 3. 会话控制

    private func togglePause() {
        guard let svc = service else { return }
        if state == .recording {
            svc.pause()
            state = .paused
            stopDurationTimer()
            statusBarControl?.update(elapsed: svc.currentElapsedSeconds, paused: true)
        } else if state == .paused {
            svc.resume()
            state = .recording
            startDurationTimer()
            statusBarControl?.update(elapsed: svc.currentElapsedSeconds, paused: false)
        }
    }

    func stopAndSave(unexpected: Bool = false, notice: String? = nil) {
        guard state == .recording || state == .paused, let svc = service else {
            return
        }
        state = .finalizing
        stopDurationTimer()
        let showPreview = settings?.screenRecordShowPreview ?? true
        teardownCaptureUI()
        releaseSleepHooks()

        Task {
            do {
                let result = try await svc.stopAndFinalize(unexpected: unexpected, notice: notice)
                self.service = nil
                Self.activeService = nil
                if !showPreview, let finalNotice = result.notice, !finalNotice.isEmpty {
                    ToastHUD.show(finalNotice, duration: 3.2)
                } else if !showPreview {
                    ToastHUD.show("✓ 录屏已保存：\(result.fileURL.lastPathComponent)", duration: 2.6)
                }
                if showPreview {
                    self.presentPreview(result: result)
                } else {
                    self.releaseIfIdle()
                }
            } catch {
                self.service = nil
                Self.activeService = nil
                ToastHUD.show(error.localizedDescription, duration: 2.8)
                self.releaseIfIdle()
            }
        }
    }

    private func cancelAndDiscard() {
        guard let svc = service else {
            forceCleanupAll()
            return
        }
        state = .finalizing
        stopDurationTimer()
        teardownCaptureUI()
        releaseSleepHooks()
        Task {
            await svc.cancelAndDiscard()
            self.service = nil
            Self.activeService = nil
            ToastHUD.show("已取消录屏", duration: 1.6)
            self.releaseIfIdle()
        }
    }

    // MARK: - 4. 右下角悬浮缩略卡片 + 播放预览悬浮窗 + 彻底释放

    private func presentPreview(result: RecordingCompletedResult) {
        state = .idle
        let screen = NSScreen.screens.first(where: { $0.displayID == lastHostScreenID })
            ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen else {
            openFullPreviewWindow(result: result)
            return
        }
        cornerCardPanel?.tearDown()
        let card = ScreenRecordingCornerCardPanel(result: result, on: screen)
        card.onOpenPreview = { [weak self] res in
            self?.cornerCardPanel = nil
            self?.openFullPreviewWindow(result: res)
        }
        card.onDismissOnly = { [weak self] in
            self?.cornerCardPanel = nil
            self?.releaseIfIdle()
        }
        cornerCardPanel = card
        card.present()
    }

    private func openFullPreviewWindow(result: RecordingCompletedResult) {
        state = .idle
        let panel = ScreenRecordingPreviewPanel(result: result)
        panel.onClose = { [weak self] in
            self?.previewPanel = nil
            self?.releaseIfIdle()
        }
        previewPanel = panel
        panel.present()
    }

    private func startDurationTimer() {
        stopDurationTimer()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] t in
            Task { @MainActor in
                guard let self, let svc = self.service, self.state == .recording else {
                    t.invalidate()
                    return
                }
                self.statusBarControl?.update(elapsed: svc.currentElapsedSeconds, paused: false)
            }
        }
        timer?.tolerance = 0.25
    }

    private func stopDurationTimer() {
        timer?.invalidate()
        timer = nil
    }

    private func teardownCaptureUI() {
        countdownTimer?.invalidate()
        countdownTimer = nil
        removeCountdownEscMonitors()
        countdownPanel?.orderOut(nil)
        countdownPanel?.close()
        countdownPanel = nil
        annotationController?.tearDown()
        annotationController = nil
        activeTarget = nil
        borderPanel?.orderOut(nil)
        borderPanel?.close()
        borderPanel = nil
        recordingHotkeys?.unregister()
        recordingHotkeys = nil
        statusBarControl?.hideAndDestroy()
        statusBarControl = nil
        releaseSystemObservers()
    }

    private static func captureScreenSnapshot() -> [(id: CGDirectDisplayID, frame: CGRect, scale: CGFloat)] {
        NSScreen.screens.map { ($0.displayID, $0.frame, $0.backingScaleFactor) }
    }

    private static func screensChanged(from baseline: [(id: CGDirectDisplayID, frame: CGRect, scale: CGFloat)]) -> Bool {
        let current = captureScreenSnapshot()
        guard current.count == baseline.count else { return true }
        for (a, b) in zip(baseline, current) {
            if a.id != b.id || a.frame != b.frame || abs(a.scale - b.scale) > 0.001 {
                return true
            }
        }
        return false
    }

    private func installSystemEventObservers() {
        screenSnapshotAtStart = Self.captureScreenSnapshot()
        if sleepObserver == nil {
            sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    if case .countdown = self.state {
                        self.cancelCountdown(notice: "系统即将休眠，已取消录屏")
                    } else {
                        self.stopAndSave(unexpected: true, notice: "系统即将休眠，已自动保存录屏")
                    }
                }
            }
        }
        if screenLockObserver == nil {
            screenLockObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    if case .countdown = self.state {
                        self.cancelCountdown(notice: "系统已锁屏，已取消录屏")
                    } else {
                        self.stopAndSave(unexpected: true, notice: "系统已锁屏，已自动保存录屏")
                    }
                }
            }
        }
        if displayParamsObserver == nil {
            displayParamsObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    guard Self.screensChanged(from: self.screenSnapshotAtStart) else { return }
                    if case .countdown = self.state {
                        self.cancelCountdown(notice: "显示器配置已变化，已取消录屏")
                    } else {
                        self.stopAndSave(unexpected: true, notice: "显示器配置已变化，已自动保存录屏")
                    }
                }
            }
        }
    }

    private func releaseSystemObservers() {
        if let obs = sleepObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            sleepObserver = nil
        }
        if let obs = screenLockObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            screenLockObserver = nil
        }
        if let obs = displayParamsObserver {
            NotificationCenter.default.removeObserver(obs)
            displayParamsObserver = nil
        }
        screenSnapshotAtStart = []
    }

    private func releaseSleepHooks() {
        releaseSystemObservers()
        if let act = sleepAssertion {
            ProcessInfo.processInfo.endActivity(act)
            sleepAssertion = nil
        }
    }

    private func forceCleanupAll() {
        dismissLauncher()
        regionPicker?.stop()
        regionPicker = nil
        settingsWindow?.close()
        settingsWindow = nil
        permissionGate?.cancelOnboarding()
        permissionGate = nil
        stopDurationTimer()
        teardownCaptureUI()
        releaseSleepHooks()
        if let svc = service {
            service = nil
            Self.activeService = nil
            Task { await svc.cancelAndDiscard() }
        }
        cornerCardPanel?.tearDown()
        cornerCardPanel = nil
        previewPanel?.tearDown()
        previewPanel = nil
        releaseIfIdle()
    }

    private func releaseIfIdle() {
        state = .idle
        malloc_zone_pressure_relief(nil, 0)
        if cornerCardPanel == nil, previewPanel == nil, launcherPanel == nil, regionPicker == nil, service == nil {
            if Self.active === self {
                Self.active = nil
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                if Self.active == nil {
                    malloc_zone_pressure_relief(nil, 0)
                }
            }
        }
    }
}
