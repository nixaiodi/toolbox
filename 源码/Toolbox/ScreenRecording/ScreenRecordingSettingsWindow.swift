// Copyright 2026 Toolbox. All rights reserved.
//
// ScreenRecordingSettingsWindow.swift
// 录屏设置与屏蔽列表弹窗（Apple Liquid Glass 明暗自适应风格；仅打开时创建，关闭即销毁）。

import AppKit
import SwiftUI

@MainActor
final class ScreenRecordingSettingsWindowController: NSObject, NSWindowDelegate {

    private var window: NSWindow?
    var onClose: (() -> Void)?

    func show(settingsService: SettingsService) {
        if let existing = window {
            NSApp.activate(ignoringOtherApps: true)
            existing.makeKeyAndOrderFront(nil)
            return
        }
        let view = ScreenRecordingSettingsView(settingsService: settingsService)
        let host = NSHostingController(rootView: view)
        let win = NSWindow(contentViewController: host)
        win.title = "录屏设置 — 工具箱"
        win.styleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
        win.titlebarAppearsTransparent = true
        win.isMovableByWindowBackground = true
        win.isReleasedWhenClosed = false
        win.isOpaque = false
        win.backgroundColor = .clear
        let desiredSize = NSSize(width: 480, height: 650)
        let targetScreen = NSScreen.main ?? NSScreen.screens.first
        let finalSize: NSSize
        if let vf = targetScreen?.visibleFrame {
            finalSize = NSSize(width: min(desiredSize.width, max(400, vf.width - 40)), height: min(desiredSize.height, max(420, vf.height - 60)))
        } else {
            finalSize = desiredSize
        }
        win.setContentSize(finalSize)
        win.center()
        win.level = .floating
        win.delegate = self
        WindowBackingScale.apply(win, for: targetScreen)
        self.window = win
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
    }

    func close() {
        guard let win = window else { return }
        win.delegate = nil
        win.orderOut(nil)
        win.contentViewController = nil
        win.close()
        window = nil
    }

    func windowWillClose(_ notification: Notification) {
        if let win = notification.object as? NSWindow {
            win.contentViewController = nil
        }
        window = nil
        onClose?()
    }

    func windowDidChangeScreen(_ notification: Notification) {
        guard let win = notification.object as? NSWindow else { return }
        WindowBackingScale.apply(win, for: win.screen)
    }
}

private struct ScreenRecordingSettingsView: View {

    @ObservedObject var settingsService: SettingsService
    @State private var runningApps: [RecordingAppItem] = []
    @State private var appIcons: [String: NSImage] = [:]
    @State private var blocklistSearch: String = ""
    @State private var hotkeyConflictText: String?
    @State private var recordingHotkeyTarget: String? // "stop" | "pause" | "annotate"
    @State private var hotkeyMonitor: Any?

    private var filteredRunningApps: [RecordingAppItem] {
        let q = blocklistSearch.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return runningApps }
        return runningApps.filter {
            $0.name.lowercased().contains(q) || $0.bundleID.lowercased().contains(q)
        }
    }

    private var currentOutputPath: String {
        let moviesDir = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Movies", isDirectory: true)
        return ScreenRecordingPolicy.resolveOutputDirectory(
            customPath: settingsService.screenRecordOutputDir,
            moviesDirectory: moviesDir
        ).path
    }

    var body: some View {
        let winCornerRadius: CGFloat = {
            if #available(macOS 26.0, *) { return 16 }
            return 10
        }()
        ZStack {
            ToolboxGlassBackdrop(
                cornerRadius: winCornerRadius,
                style: .clear,
                tint: ToolboxGlassTheme.panelTint
            )
            .ignoresSafeArea()
            VStack(spacing: 0) {
                HStack {
                    Text("录屏设置")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(ToolboxGlassTheme.swiftUILabelPrimary)
                    Spacer()
                }
                .padding(.horizontal, 20)
                .padding(.top, 30)
                .padding(.bottom, 10)

                ScrollView {
                    VStack(spacing: 10) {
                        encodingCard
                        hotkeyCard
                        captureCard
                        outputCard
                        blocklistCard
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 18)
                }
            }
        }
        .onAppear {
            reloadRunningApps()
        }
        .onDisappear {
            stopHotkeyRecording()
            appIcons.removeAll()
        }
    }

    private func reloadRunningApps() {
        let apps = ScreenRecordingService.fetchRunningAppsForBlocklist()
        runningApps = apps
        var iconMap: [String: NSImage] = [:]
        for running in NSWorkspace.shared.runningApplications where running.activationPolicy == .regular {
            guard let bid = running.bundleIdentifier, let icon = running.icon else { continue }
            iconMap[bid.lowercased()] = icon
        }
        appIcons = iconMap
    }

    private var encodingCard: some View {
        card("视频与编码") {
            VStack(spacing: 10) {
                pickerRow("输出格式") {
                    ToolboxGlassTabs(
                        items: RecordingContainer.allCases.map { ($0, $0.displayName) },
                        selection: Binding(
                            get: { RecordingContainer(rawValue: settingsService.screenRecordContainer) ?? .mp4 },
                            set: { settingsService.screenRecordContainer = $0.rawValue }
                        ),
                        height: 28
                    )
                    .frame(width: 150)
                }
                divider
                pickerRow("视频编码") {
                    ToolboxGlassTabs(
                        items: RecordingCodec.allCases.map { ($0, $0.shortName) },
                        selection: Binding(
                            get: { RecordingCodec(rawValue: settingsService.screenRecordCodec) ?? .hevc },
                            set: { settingsService.screenRecordCodec = $0.rawValue }
                        ),
                        height: 28
                    )
                    .frame(width: 150)
                }
                divider
                pickerRow("录制帧率") {
                    ToolboxGlassTabs(
                        items: RecordingFrameRate.allCases.map { ($0, $0.displayName) },
                        selection: Binding(
                            get: { RecordingFrameRate(rawValue: settingsService.screenRecordFPS) ?? .fps60 },
                            set: { settingsService.screenRecordFPS = $0.rawValue }
                        ),
                        height: 28
                    )
                    .frame(width: 150)
                }
                divider
                pickerRow("输出画质") {
                    ToolboxGlassTabs(
                        items: RecordingQuality.allCases.map { ($0, $0.displayName) },
                        selection: Binding(
                            get: { RecordingQuality(rawValue: settingsService.screenRecordQuality) ?? .medium },
                            set: { settingsService.screenRecordQuality = $0.rawValue }
                        ),
                        height: 28
                    )
                    .frame(width: 190)
                }
                divider
                pickerRow("输出清晰度") {
                    ToolboxGlassTabs(
                        items: ScreenRecordingPolicy.ResolutionCap.allCases.map { ($0, $0.displayName) },
                        selection: Binding(
                            get: { ScreenRecordingPolicy.ResolutionCap(rawValue: settingsService.screenRecordResolutionCap) ?? .p1080 },
                            set: { settingsService.screenRecordResolutionCap = $0.rawValue }
                        ),
                        height: 28
                    )
                    .frame(width: 190)
                }

                Text("默认 H.265 硬件画质优先 + 1080p 输出：静态画面自动极低码率，体积大幅缩小、文字依然清晰。")
                    .font(.system(size: 10))
                    .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var hotkeyCard: some View {
        card("录制期快捷键") {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    hotkeyCell(
                        title: "结束并保存",
                        combo: settingsService.screenRecordStopHotkey,
                        isRecording: recordingHotkeyTarget == "stop"
                    ) {
                        toggleHotkeyRecording("stop")
                    }
                    hotkeyCell(
                        title: "暂停 / 继续",
                        combo: settingsService.screenRecordPauseHotkey,
                        isRecording: recordingHotkeyTarget == "pause"
                    ) {
                        toggleHotkeyRecording("pause")
                    }
                    hotkeyCell(
                        title: "屏幕批注",
                        combo: settingsService.screenRecordAnnotateHotkey,
                        isRecording: recordingHotkeyTarget == "annotate"
                    ) {
                        toggleHotkeyRecording("annotate")
                    }
                }
                if let conflict = hotkeyConflictText {
                    HStack(spacing: 4) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 10))
                        Text(conflict)
                            .font(.system(size: 10, weight: .medium))
                    }
                    .foregroundColor(ToolboxGlassTheme.swiftUIWarningOrange)
                }
                HStack {
                    Text("仅在录屏进行期间监听生效，平时 0 占用且不冲突。")
                        .font(.system(size: 10))
                        .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
                    Spacer()
                    Button {
                        stopHotkeyRecording()
                        hotkeyConflictText = nil
                        settingsService.screenRecordStopHotkey = HotkeyCombo(keyCode: 18, modifiers: HotkeyCombo.command)
                        settingsService.screenRecordPauseHotkey = HotkeyCombo(keyCode: 19, modifiers: HotkeyCombo.command)
                        settingsService.screenRecordAnnotateHotkey = HotkeyCombo(keyCode: 2, modifiers: HotkeyCombo.control | HotkeyCombo.option)
                    } label: {
                        Text("恢复默认")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundColor(ToolboxGlassTheme.swiftUIAccentBlue)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                    }
                    .buttonStyle(.toolboxGlass(.subtle, cornerRadius: 8))
                }
            }
        }
    }

    private func hotkeyCell(title: String, combo: HotkeyCombo, isRecording: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Text(isRecording ? "请按键…" : title)
                    .font(.system(size: 10.5))
                    .foregroundColor(isRecording ? Color.white.opacity(0.92) : ToolboxGlassTheme.swiftUILabelSecondary)
                Text(isRecording ? "Esc 取消" : combo.displayFull)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundColor(isRecording ? .white : ToolboxGlassTheme.swiftUILabelPrimary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
        }
        .buttonStyle(.toolboxGlass(isRecording ? .tinted(ToolboxGlassTheme.swiftUIDangerRed) : .clear, cornerRadius: 10))
    }

    private func toggleHotkeyRecording(_ target: String) {
        if recordingHotkeyTarget == target {
            stopHotkeyRecording()
            return
        }
        stopHotkeyRecording()
        recordingHotkeyTarget = target
        HotkeyRecordingHelper.isRecording = true
        hotkeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == 53 {
                stopHotkeyRecording()
                return nil
            }
            let mods = HotkeyRecordingHelper.carbonModifiers(from: event.modifierFlags)
            let hasMod = (mods & (HotkeyCombo.control | HotkeyCombo.option | HotkeyCombo.command)) != 0
            let combo = HotkeyCombo(keyCode: UInt32(event.keyCode), modifiers: mods)
            guard hasMod || combo.isAllowedSingleKey else { return nil }
            let allRecordingKeys: [(id: String, label: String, combo: HotkeyCombo)] = [
                ("stop", "结束并保存", settingsService.screenRecordStopHotkey),
                ("pause", "暂停 / 继续", settingsService.screenRecordPauseHotkey),
                ("annotate", "屏幕批注", settingsService.screenRecordAnnotateHotkey),
            ]
            let otherRecordingKeys: [(label: String, keyCode: UInt32, modifiers: UInt32)] = allRecordingKeys
                .filter { $0.id != target }
                .map { ($0.label, $0.combo.keyCode, $0.combo.modifiers) }

            var appHotkeys: [(label: String, keyCode: UInt32, modifiers: UInt32)] = [
                (label: "剪贴板晾衣绳", keyCode: settingsService.clipboardHotkey.keyCode, modifiers: settingsService.clipboardHotkey.modifiers)
            ]
            let screenshotOverrides = HotkeyStore.loadAll()
            let screenshotActive = ScreenshotModule.active?.effectiveCombos ?? [:]
            for action in HotkeyAction.allCases {
                if let scCombo = screenshotActive[action] ?? screenshotOverrides[action] ?? action.fallbackCombos.first {
                    appHotkeys.append((label: "截图·\(action.displayName)", keyCode: scCombo.keyCode, modifiers: scCombo.modifiers))
                }
            }

            if let conflict = ScreenRecordingPolicy.hotkeyConflictMessage(
                keyCode: combo.keyCode,
                modifiers: combo.modifiers,
                otherRecordingKeys: otherRecordingKeys,
                otherAppHotkeys: appHotkeys
            ) {
                hotkeyConflictText = conflict
                if otherRecordingKeys.contains(where: { $0.keyCode == combo.keyCode && $0.modifiers == combo.modifiers }) {
                    // 三项录制快捷键互撞时拦截保存
                    stopHotkeyRecording()
                    return nil
                }
            } else if let reserved = HotkeyRecordingHelper.conflictsWithSystemOrModuleReserved(combo) {
                hotkeyConflictText = reserved
            } else {
                hotkeyConflictText = nil
            }
            switch target {
            case "stop":
                settingsService.screenRecordStopHotkey = combo
            case "pause":
                settingsService.screenRecordPauseHotkey = combo
            default:
                settingsService.screenRecordAnnotateHotkey = combo
            }
            stopHotkeyRecording()
            return nil
        }
    }

    private func stopHotkeyRecording() {
        recordingHotkeyTarget = nil
        HotkeyRecordingHelper.isRecording = false
        if let m = hotkeyMonitor {
            NSEvent.removeMonitor(m)
            hotkeyMonitor = nil
        }
    }

    private var captureCard: some View {
        card("录制行为") {
            VStack(spacing: 10) {
                toggleRow("录制系统声音（免驱动）", subtitle: "捕获应用播放的系统内声音", isOn: $settingsService.screenRecordSystemAudio)
                divider
                toggleRow("录制麦克风声音", subtitle: "与系统声音实时混音写入主音轨（首次需授权麦克风）", isOn: $settingsService.screenRecordMicrophone)
                divider
                toggleRow("录制鼠标光标", subtitle: "在画面中保留鼠标指针", isOn: $settingsService.screenRecordShowsCursor)
                divider
                toggleRow("排除工具箱自身窗口", subtitle: "全屏/区域录制时不录到控制条与边框", isOn: $settingsService.screenRecordExcludeSelf)
                divider
                toggleRow("完成后弹出预览悬浮窗", subtitle: "可立即播放、在访达显示、拷贝或删除", isOn: $settingsService.screenRecordShowPreview)
                divider
                pickerRow("开始前倒数") {
                    ToolboxGlassTabs(
                        items: [(0, "无"), (3, "3 秒"), (5, "5 秒")],
                        selection: $settingsService.screenRecordCountdown,
                        height: 28
                    )
                    .frame(width: 160)
                }
            }
        }
    }

    private var outputCard: some View {
        card("保存位置") {
            VStack(alignment: .leading, spacing: 8) {
                Text(currentOutputPath)
                    .font(.system(size: 11))
                    .foregroundColor(ToolboxGlassTheme.swiftUILabelPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                HStack(spacing: 8) {
                    actionButton("更改…") {
                        chooseOutputDirectory()
                    }
                    actionButton("在访达打开") {
                        let url = URL(fileURLWithPath: currentOutputPath, isDirectory: true)
                        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                        NSWorkspace.shared.open(url)
                    }
                    if !settingsService.screenRecordOutputDir.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        actionButton("恢复默认") {
                            settingsService.screenRecordOutputDir = ""
                        }
                    }
                    Spacer()
                }
            }
        }
    }

    private var blocklistCard: some View {
        card("屏蔽列表") {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("全屏/区域录制时排除以下应用（仅对开始录制前已运行的应用生效）。")
                        .font(.system(size: 10))
                        .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
                    Spacer()
                    Button {
                        reloadRunningApps()
                    } label: {
                        Text("刷新")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundColor(ToolboxGlassTheme.swiftUIAccentBlue)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                    }
                    .buttonStyle(.toolboxGlass(.subtle, cornerRadius: 8))
                }

                if !settingsService.screenRecordExcludedApps.isEmpty {
                    VStack(spacing: 4) {
                        ForEach(settingsService.screenRecordExcludedApps, id: \.self) { bid in
                            HStack(spacing: 6) {
                                if let icon = appIcons[bid.lowercased()] {
                                    Image(nsImage: icon)
                                        .resizable()
                                        .frame(width: 16, height: 16)
                                } else {
                                    Image(systemName: "app")
                                        .font(.system(size: 11))
                                        .foregroundColor(ToolboxGlassTheme.swiftUILabelMuted)
                                        .frame(width: 16, height: 16)
                                }
                                Text(displayName(for: bid))
                                    .font(.system(size: 11))
                                    .foregroundColor(ToolboxGlassTheme.swiftUILabelPrimary)
                                Text(bid)
                                    .font(.system(size: 10))
                                    .foregroundColor(ToolboxGlassTheme.swiftUILabelMuted)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer()
                                Button {
                                    removeExcluded(bid)
                                } label: {
                                    Image(systemName: "minus.circle.fill")
                                        .foregroundColor(ToolboxGlassTheme.swiftUIDangerRed)
                                        .padding(2)
                                }
                                .buttonStyle(.toolboxGlass(.subtle, cornerRadius: 10))
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(ToolboxGlassTheme.swiftUIPlainWellFill)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                                            .strokeBorder(ToolboxGlassTheme.swiftUISubtleDivider, lineWidth: 0.75)
                                    )
                            )
                        }
                    }
                } else {
                    Text("暂无已屏蔽应用")
                        .font(.system(size: 11))
                        .foregroundColor(ToolboxGlassTheme.swiftUILabelMuted)
                }

                if !runningApps.isEmpty {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 10.5))
                            .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
                        TextField("搜索运行中的应用…", text: $blocklistSearch)
                            .textFieldStyle(.plain)
                            .font(.system(size: 11))
                            .foregroundColor(ToolboxGlassTheme.swiftUILabelPrimary)
                        if !blocklistSearch.isEmpty {
                            Button {
                                blocklistSearch = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 11))
                                    .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
                            }
                            .buttonStyle(.toolboxGlass(.subtle, cornerRadius: 10))
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(ToolboxGlassTheme.swiftUIPlainWellFill)
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(ToolboxGlassTheme.swiftUISubtleDivider, lineWidth: 0.75)
                            )
                    )
                    .padding(.top, 2)

                    Text("从当前运行应用中快速添加：")
                        .font(.system(size: 10))
                        .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
                    VStack(spacing: 4) {
                        ForEach(filteredRunningApps) { app in
                            let isExcluded = containsExcluded(app.bundleID)
                            Button {
                                if isExcluded {
                                    removeExcluded(app.bundleID)
                                } else {
                                    addExcluded(app.bundleID)
                                }
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: isExcluded ? "checkmark.square.fill" : "square")
                                        .foregroundColor(isExcluded ? ToolboxGlassTheme.swiftUIAccentBlue : ToolboxGlassTheme.swiftUILabelMuted)
                                    if let icon = appIcons[app.bundleID.lowercased()] {
                                        Image(nsImage: icon)
                                            .resizable()
                                            .frame(width: 16, height: 16)
                                    } else {
                                        Image(systemName: "app")
                                            .font(.system(size: 11))
                                            .foregroundColor(ToolboxGlassTheme.swiftUILabelMuted)
                                            .frame(width: 16, height: 16)
                                    }
                                    Text(app.name)
                                        .font(.system(size: 11))
                                        .foregroundColor(ToolboxGlassTheme.swiftUILabelPrimary)
                                    Spacer()
                                    Text(isExcluded ? "已屏蔽" : "点击屏蔽")
                                        .font(.system(size: 10))
                                        .foregroundColor(isExcluded ? ToolboxGlassTheme.swiftUIAccentBlue : ToolboxGlassTheme.swiftUILabelMuted)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                            }
                            .buttonStyle(.toolboxGlass(.subtle, cornerRadius: 8, isActive: isExcluded))
                        }
                    }
                }
            }
        }
    }

    private func displayName(for bundleID: String) -> String {
        if let app = runningApps.first(where: { $0.bundleID.lowercased() == bundleID.lowercased() }) {
            return app.name
        }
        return bundleID.components(separatedBy: ".").last ?? bundleID
    }

    private func containsExcluded(_ bundleID: String) -> Bool {
        let lower = bundleID.lowercased()
        return settingsService.screenRecordExcludedApps.contains { $0.lowercased() == lower }
    }

    private func addExcluded(_ bundleID: String) {
        var list = settingsService.screenRecordExcludedApps
        list.append(bundleID)
        settingsService.screenRecordExcludedApps = ScreenRecordingPolicy.normalizedBlocklist(list)
    }

    private func removeExcluded(_ bundleID: String) {
        let lower = bundleID.lowercased()
        settingsService.screenRecordExcludedApps = settingsService.screenRecordExcludedApps.filter { $0.lowercased() != lower }
    }

    private func chooseOutputDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "选择保存目录"
        panel.directoryURL = URL(fileURLWithPath: currentOutputPath, isDirectory: true)
        if panel.runModal() == .OK, let url = panel.url {
            settingsService.screenRecordOutputDir = url.path
        }
    }

    private func card<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        ToolboxPlainWell(cornerRadius: 14) {
            VStack(alignment: .leading, spacing: 8) {
                Text(title)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
                    .textCase(.uppercase)
                content()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func pickerRow<Content: View>(_ title: String, @ViewBuilder picker: () -> Content) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 12.5))
                .foregroundColor(ToolboxGlassTheme.swiftUILabelPrimary)
            Spacer()
            picker()
        }
    }

    private func toggleRow(_ title: String, subtitle: String, isOn: Binding<Bool>) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 12.5))
                    .foregroundColor(ToolboxGlassTheme.swiftUILabelPrimary)
                Text(subtitle)
                    .font(.system(size: 10))
                    .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
            }
            Spacer()
            ToolboxGlassToggle(isOn: isOn, size: .compact)
        }
    }

    private func actionButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
        }
        .buttonStyle(.toolboxGlass(.clear))
    }

    private var divider: some View {
        Rectangle()
            .fill(ToolboxGlassTheme.swiftUISubtleDivider)
            .frame(height: 0.75)
    }
}
