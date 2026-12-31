// Copyright 2026 Toolbox. All rights reserved.
//
// ScreenRecordingUI.swift
// 录屏会话期 UI 组件集合（Apple Liquid Glass 明暗自适应风格）：
// - ScreenRecordingLauncherPanel：原生可拖拽窗口，含一级「全屏 / 区域 / 窗口」与二级「选择显示器」「选择窗口（缩略图网格 + 搜索）」
// - ScreenRecordingRegionPicker：跨屏暗幕拖拽选区（双屏联动清空）+ 刘海安全避让尺寸/确认条
// - ScreenRecordingBorderPanel：鼠标穿透的录制边框（hasShadow = false）
// - ScreenRecordingCountdownPanel：居中大数字倒数浮层（支持 Esc 取消）
// - ScreenRecordingCornerCardPanel：右下角完成缩略卡片（单击预览 / 右键访达・转GIF・删除 / 10s自隐 / 悬停关闭）
// - ScreenRecordingPreviewPanel：录制完成轻量预览浮窗（自动播放 / 访达 / 转为 GIF / 拷贝 / 删除 / 关闭）

import AppKit
import AVFoundation
import AVKit
import SwiftUI

// MARK: - 1. 启动选择面板（统一工具箱 UI + 原生可移动 + 二级显示器/窗口选择）

private enum LauncherStep: Equatable {
    case modes
    case displays
    case windows
}

@MainActor
private final class LauncherNavState: ObservableObject {
    @Published var step: LauncherStep = .modes
    var onConfirmKey: (() -> Void)?
}

// MARK: - 共用录制参数条（二级全屏 / 窗口 / 区域选区悬浮窗统一复用）

private struct ScreenRecordingQuickParamsBar: View {
    @ObservedObject var settingsService: SettingsService
    var micAuthDenied: Bool
    var isCompact: Bool = false
    var onOpenMicSettings: (() -> Void)? = nil
    var onSpecChanged: (() -> Void)? = nil

    private var selectedContainer: RecordingContainer {
        RecordingContainer(rawValue: settingsService.screenRecordContainer) ?? .mp4
    }

    private var selectedCodec: RecordingCodec {
        RecordingCodec(rawValue: settingsService.screenRecordCodec) ?? .hevc
    }

    private var selectedFPS: RecordingFrameRate {
        RecordingFrameRate(rawValue: settingsService.screenRecordFPS) ?? .fps30
    }

    private var selectedQuality: RecordingQuality {
        RecordingQuality(rawValue: settingsService.screenRecordQuality) ?? .medium
    }

    private var selectedCap: ScreenRecordingPolicy.ResolutionCap {
        ScreenRecordingPolicy.ResolutionCap(rawValue: settingsService.screenRecordResolutionCap) ?? .p1080
    }

    var body: some View {
        VStack(spacing: isCompact ? 7 : 8) {
            // 第 1 行：采集项 + 倒数 + 容器 + 编码
            HStack(spacing: isCompact ? 8 : 10) {
                HStack(spacing: 4) {
                    Image(systemName: settingsService.screenRecordSystemAudio ? "speaker.wave.2.fill" : "speaker.slash")
                        .font(.system(size: 11))
                        .foregroundColor(settingsService.screenRecordSystemAudio ? ToolboxGlassTheme.swiftUIAccentBlue : ToolboxGlassTheme.swiftUILabelMuted)
                    Text("系统音")
                        .font(.system(size: 11))
                        .foregroundColor(ToolboxGlassTheme.swiftUILabelPrimary)
                    ToolboxGlassToggle(isOn: $settingsService.screenRecordSystemAudio, size: .mini)
                }

                HStack(spacing: 4) {
                    let micActive = settingsService.screenRecordMicrophone && !micAuthDenied
                    Image(systemName: micActive ? "mic.fill" : "mic.slash")
                        .font(.system(size: 11))
                        .foregroundColor(micActive ? ToolboxGlassTheme.swiftUIAccentBlue : (micAuthDenied && settingsService.screenRecordMicrophone ? ToolboxGlassTheme.swiftUIWarningOrange : ToolboxGlassTheme.swiftUILabelMuted))
                    Text("麦克风")
                        .font(.system(size: 11))
                        .foregroundColor(ToolboxGlassTheme.swiftUILabelPrimary)
                    if micAuthDenied {
                        Button {
                            onOpenMicSettings?()
                            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                                NSWorkspace.shared.open(url)
                            }
                        } label: {
                            Text("未授权")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundColor(ToolboxGlassTheme.swiftUIWarningOrange)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                        }
                        .buttonStyle(.toolboxGlass(.subtle, cornerRadius: 10))
                        .help("点击打开系统设置授予麦克风权限")
                    } else {
                        ToolboxGlassToggle(isOn: $settingsService.screenRecordMicrophone, size: .mini)
                    }
                }

                HStack(spacing: 4) {
                    Image(systemName: "cursorarrow")
                        .font(.system(size: 11))
                        .foregroundColor(settingsService.screenRecordShowsCursor ? ToolboxGlassTheme.swiftUIAccentBlue : ToolboxGlassTheme.swiftUILabelMuted)
                    Text("光标")
                        .font(.system(size: 11))
                        .foregroundColor(ToolboxGlassTheme.swiftUILabelPrimary)
                    ToolboxGlassToggle(isOn: $settingsService.screenRecordShowsCursor, size: .mini)
                }

                Button {
                    let next = settingsService.screenRecordCountdown == 0 ? 3 : (settingsService.screenRecordCountdown == 3 ? 5 : 0)
                    settingsService.screenRecordCountdown = next
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "timer")
                            .font(.system(size: 10))
                        Text(settingsService.screenRecordCountdown == 0 ? "无倒数" : "\(settingsService.screenRecordCountdown)s")
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3.5)
                }
                .buttonStyle(.toolboxGlass(.clear, cornerRadius: 8))
                .help("点击切换录制前倒数（无倒数 / 3s / 5s）")

                Spacer(minLength: 4)

                inlineSegment(
                    options: RecordingContainer.allCases.map { ($0, $0.displayName) },
                    selection: selectedContainer,
                    onSelect: {
                        settingsService.screenRecordContainer = $0.rawValue
                        onSpecChanged?()
                    }
                )
                .help("输出文件格式")

                inlineSegment(
                    options: RecordingCodec.allCases.map { ($0, $0.shortName) },
                    selection: selectedCodec,
                    onSelect: {
                        settingsService.screenRecordCodec = $0.rawValue
                        onSpecChanged?()
                    }
                )
                .help("视频编码（H.265 体积更小）")
            }

            Rectangle()
                .fill(ToolboxGlassTheme.swiftUISubtleDivider)
                .frame(height: 0.5)

            // 第 2 行：清晰度 + 画质 + 帧率
            HStack(spacing: isCompact ? 10 : 12) {
                HStack(spacing: 5) {
                    Text("清晰度")
                        .font(.system(size: 10.5))
                        .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
                    inlineSegment(
                        options: [
                            (ScreenRecordingPolicy.ResolutionCap.p720, "720p"),
                            (ScreenRecordingPolicy.ResolutionCap.p1080, "1080p"),
                            (ScreenRecordingPolicy.ResolutionCap.native, "原始"),
                        ],
                        selection: selectedCap,
                        onSelect: {
                            settingsService.screenRecordResolutionCap = $0.rawValue
                            onSpecChanged?()
                        }
                    )
                    .help("输出分辨率上限（原始 = 屏幕 2x 原生像素）")
                }

                HStack(spacing: 5) {
                    Text("画质")
                        .font(.system(size: 10.5))
                        .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
                    inlineSegment(
                        options: RecordingQuality.allCases.map { ($0, $0.displayName) },
                        selection: selectedQuality,
                        onSelect: {
                            settingsService.screenRecordQuality = $0.rawValue
                            onSpecChanged?()
                        }
                    )
                    .help("H.265 画质优先档位（影响视频体积与细节）")
                }

                Spacer(minLength: 4)

                HStack(spacing: 5) {
                    Text("帧率")
                        .font(.system(size: 10.5))
                        .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
                    inlineSegment(
                        options: RecordingFrameRate.allCases.map { ($0, "\($0.rawValue)fps") },
                        selection: selectedFPS,
                        onSelect: {
                            settingsService.screenRecordFPS = $0.rawValue
                            onSpecChanged?()
                        }
                    )
                    .help("录制帧率")
                }
            }
        }
        .padding(.horizontal, isCompact ? 10 : 12)
        .padding(.vertical, isCompact ? 8 : 9)
    }

    private func inlineSegment<T: Hashable>(
        options: [(T, String)],
        selection: T,
        onSelect: @escaping (T) -> Void
    ) -> some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.0) { value, label in
                let isSelected = (value == selection)
                Button {
                    onSelect(value)
                } label: {
                    Text(label)
                        .font(.system(size: 10.5, weight: isSelected ? .semibold : .regular))
                        .foregroundColor(isSelected ? ToolboxGlassTheme.swiftUIAccentBlueText : ToolboxGlassTheme.swiftUILabelSecondary)
                        .padding(.horizontal, isCompact ? 6 : 7)
                        .padding(.vertical, 3)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(isSelected ? ToolboxGlassTheme.swiftUIAccentBlue.opacity(0.18) : Color.clear)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(ToolboxGlassTheme.swiftUIPlainWellFill)
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(ToolboxGlassTheme.swiftUISubtleDivider, lineWidth: 0.6)
                )
        )
    }
}

/// 区域框选完成后的悬浮设置与确认面板（默认加载上次设置，修改立即持久化）
private struct ScreenRecordingRegionBarView: View {
    @ObservedObject var settingsService: SettingsService
    let selectionPointSize: CGSize
    let scaleFactor: CGFloat
    let micAuthDenied: Bool
    let onSpecChanged: () -> Void
    let onConfirm: () -> Void
    let onReselect: () -> Void
    let onCancel: () -> Void

    private var previewDimensions: (width: Int, height: Int) {
        let isHEVC = (RecordingCodec(rawValue: settingsService.screenRecordCodec) ?? .hevc).isHEVC
        let maxLongEdge = ScreenRecordingPolicy.effectiveMaxLongEdge(
            isHEVC: isHEVC,
            capRawValue: settingsService.screenRecordResolutionCap
        )
        return ScreenRecordingPolicy.pixelDimensions(
            pointSize: selectionPointSize,
            scaleFactor: scaleFactor,
            maxLongEdge: maxLongEdge
        )
    }

    var body: some View {
        let dims = previewDimensions
        let codecName = (RecordingCodec(rawValue: settingsService.screenRecordCodec) ?? .hevc).shortName
        let containerName = (RecordingContainer(rawValue: settingsService.screenRecordContainer) ?? .mp4).displayName
        VStack(spacing: 0) {
            ScreenRecordingQuickParamsBar(
                settingsService: settingsService,
                micAuthDenied: micAuthDenied,
                isCompact: true,
                onOpenMicSettings: onCancel,
                onSpecChanged: onSpecChanged
            )

            Rectangle()
                .fill(ToolboxGlassTheme.swiftUISubtleDivider)
                .frame(height: 0.75)

            HStack(spacing: 8) {
                Text("预计 \(dims.width)×\(dims.height) · \(codecName) · \(settingsService.screenRecordFPS)fps · \(containerName)")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
                    .monospacedDigit()
                    .lineLimit(1)

                Spacer(minLength: 6)

                Button(action: onReselect) {
                    Text("重选")
                        .font(.system(size: 11.5, weight: .medium))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                }
                .buttonStyle(.toolboxGlass(.clear))

                Button(action: onCancel) {
                    Text("取消")
                        .font(.system(size: 11.5, weight: .medium))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                }
                .buttonStyle(.toolboxGlass(.clear))

                Button(action: onConfirm) {
                    HStack(spacing: 4) {
                        Image(systemName: "record.circle.fill")
                        Text("开始录制")
                    }
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 5)
                }
                .buttonStyle(.toolboxGlass(.tinted(ToolboxGlassTheme.swiftUIDangerRed)))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
        }
        .frame(width: 616)
    }
}

private struct ScreenRecordingLauncherView: View {
    @ObservedObject var settingsService: SettingsService
    @ObservedObject var nav: LauncherNavState
    @State private var displays: [RecordingDisplayInfo] = []
    @State private var displayThumbs: [CGDirectDisplayID: NSImage] = [:]
    @State private var windows: [RecordingWindowCandidate] = []
    @State private var windowThumbs: [CGWindowID: NSImage] = [:]
    @State private var appIcons: [pid_t: NSImage] = [:]
    @State private var searchText: String = ""
    @State private var isLoadingWindows = false
    @State private var selectedDisplayID: CGDirectDisplayID?
    @State private var selectedWindowID: CGWindowID?
    @State private var micAuthDenied = false
    @State private var displayLoadTask: Task<Void, Never>?
    @State private var windowLoadTask: Task<Void, Never>?
    @FocusState private var isSearchFocused: Bool

    let onSelectDisplay: (RecordingDisplayInfo) -> Void
    let onSelectRegion: () -> Void
    let onSelectWindow: (RecordingWindowCandidate) -> Void
    let onOpenSettings: () -> Void
    let onStepResize: (NSSize) -> Void

    private var filteredWindows: [RecordingWindowCandidate] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return windows }
        return windows.filter {
            $0.appName.lowercased().contains(q) || $0.title.lowercased().contains(q)
        }
    }

    private var displayOutputPath: String {
        let moviesDir = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Movies", isDirectory: true)
        let full = ScreenRecordingPolicy.resolveOutputDirectory(
            customPath: settingsService.screenRecordOutputDir,
            moviesDirectory: moviesDir
        ).path
        return ScreenRecordingPolicy.compactDisplayPath(
            full,
            homePath: FileManager.default.homeDirectoryForCurrentUser.path
        )
    }

    var body: some View {
        let panelCornerRadius: CGFloat = {
            if #available(macOS 26.0, *) { return 16 }
            return 10
        }()
        return ZStack {
            ToolboxGlassBackdrop(
                cornerRadius: panelCornerRadius,
                style: .regular,
                tint: ToolboxGlassTheme.panelTint
            )
            .ignoresSafeArea()

            VStack(spacing: 0) {
                headerBar
                contentBody
                Rectangle()
                    .fill(ToolboxGlassTheme.swiftUISubtleDivider)
                    .frame(height: 0.75)
                footerBar
            }
        }
        .onAppear {
            displays = ScreenRecordingService.fetchDisplays()
            refreshMicAuthStatus()
            installConfirmKeyHook()
            onStepResize(NSSize(width: 520, height: 252))
        }
        .onChange(of: nav.step) { _, newStep in
            cancelLoadingTasks()
            switch newStep {
            case .modes:
                displayThumbs.removeAll()
                windowThumbs.removeAll()
                appIcons.removeAll()
                selectedDisplayID = nil
                selectedWindowID = nil
                refreshMicAuthStatus()
                onStepResize(NSSize(width: 520, height: 252))
            case .displays:
                windowThumbs.removeAll()
                appIcons.removeAll()
                selectedWindowID = nil
                refreshMicAuthStatus()
                onStepResize(NSSize(width: 680, height: 552))
                loadDisplaysAndThumbs()
            case .windows:
                displayThumbs.removeAll()
                selectedDisplayID = nil
                refreshMicAuthStatus()
                onStepResize(NSSize(width: 740, height: 658))
                loadWindowsAndThumbs()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                    isSearchFocused = true
                }
            }
        }
        .onChange(of: selectedDisplayID) { _, _ in installConfirmKeyHook() }
        .onChange(of: selectedWindowID) { _, _ in installConfirmKeyHook() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshMicAuthStatus()
        }
        .onDisappear {
            cancelLoadingTasks()
            nav.onConfirmKey = nil
            displayThumbs.removeAll()
            windowThumbs.removeAll()
            appIcons.removeAll()
        }
    }

    private func cancelLoadingTasks() {
        displayLoadTask?.cancel()
        displayLoadTask = nil
        windowLoadTask?.cancel()
        windowLoadTask = nil
    }

    private func refreshMicAuthStatus() {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        micAuthDenied = (status == .denied || status == .restricted)
    }

    private func installConfirmKeyHook() {
        nav.onConfirmKey = {
            switch nav.step {
            case .modes:
                break
            case .displays:
                if let target = displays.first(where: { $0.id == selectedDisplayID }) {
                    onSelectDisplay(target)
                }
            case .windows:
                if let target = filteredWindows.first(where: { $0.windowID == selectedWindowID }) {
                    onSelectWindow(target)
                }
            }
        }
    }

    // MARK: 顶栏（与设置窗视觉高度和对齐方式统一）

    private var headerBar: some View {
        HStack(spacing: 10) {
            if nav.step != .modes {
                Button {
                    nav.step = .modes
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 11, weight: .semibold))
                        Text("返回")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                }
                .buttonStyle(.toolboxGlass(.clear))
            }

            Text(headerTitle)
                .font(.system(size: 16, weight: .semibold))
                .foregroundColor(ToolboxGlassTheme.swiftUILabelPrimary)

            Spacer()

            if nav.step == .displays || nav.step == .windows {
                Button {
                    if nav.step == .displays {
                        loadDisplaysAndThumbs()
                    } else {
                        loadWindowsAndThumbs()
                    }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 12, weight: .medium))
                        .frame(width: 26, height: 26)
                }
                .buttonStyle(.toolboxGlass(.clear))
                .help("刷新列表")
            }

            Button(action: onOpenSettings) {
                HStack(spacing: 4) {
                    Image(systemName: "slider.horizontal.3")
                    Text("设置")
                }
                .font(.system(size: 11.5, weight: .medium))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
            }
            .buttonStyle(.toolboxGlass(.clear))
        }
        .padding(.leading, 20)
        .padding(.trailing, 18)
        .padding(.top, 30)
        .padding(.bottom, 10)
    }

    private var headerTitle: String {
        switch nav.step {
        case .modes: return "屏幕录制"
        case .displays: return "选择显示器"
        case .windows: return "选择要录制的窗口"
        }
    }

    // MARK: 内容区

    @ViewBuilder
    private var contentBody: some View {
        switch nav.step {
        case .modes:
            modesSection
        case .displays:
            displaysSection
        case .windows:
            windowsSection
        }
    }

    private var modesSection: some View {
        HStack(spacing: 10) {
            modeCard(
                title: "录制全屏",
                subtitle: displays.count > 1 ? "共 \(displays.count) 块显示器可选" : "选择显示器全屏录制",
                symbol: "display",
                tint: ToolboxGlassTheme.swiftUIAccentBlue
            ) {
                nav.step = .displays
            }

            modeCard(
                title: "录制区域",
                subtitle: "拖拽框选指定区域",
                symbol: "viewfinder.rectangular",
                tint: Color(red: 0.08, green: 0.72, blue: 0.56)
            ) {
                onSelectRegion()
            }

            modeCard(
                title: "录制窗口",
                subtitle: "选定单窗隔离录制",
                symbol: "macwindow",
                tint: Color(red: 0.62, green: 0.34, blue: 0.92)
            ) {
                nav.step = .windows
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 16)
    }

    private func modeCard(title: String, subtitle: String, symbol: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 10) {
                Image(systemName: symbol)
                    .font(.system(size: 24, weight: .medium))
                    .foregroundColor(tint)
                    .frame(width: 48, height: 48)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(tint.opacity(0.14)))
                VStack(spacing: 3) {
                    Text(title)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(ToolboxGlassTheme.swiftUILabelPrimary)
                    Text(subtitle)
                        .font(.system(size: 10.5))
                        .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 18)
            .padding(.horizontal, 8)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(ToolboxGlassTheme.swiftUIPlainWellFill)
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(ToolboxGlassTheme.swiftUISubtleDivider, lineWidth: 0.75)
                    )
            )
        }
        .buttonStyle(.toolboxGlass(.clear, cornerRadius: 14))
    }

    // MARK: 二级：选择全屏显示器（单击高亮选中，必须点击「开始录制」才启动）

    private var displaysSection: some View {
        let selectedDisplay = displays.first(where: { $0.id == selectedDisplayID })
        return VStack(spacing: 0) {
            ScrollView {
                let columns = [GridItem(.adaptive(minimum: 250, maximum: 300), spacing: 12)]
                LazyVGrid(columns: columns, spacing: 12) {
                    ForEach(displays) { info in
                        let isSelected = selectedDisplayID == info.id
                        Button {
                            selectedDisplayID = info.id
                        } label: {
                            ToolboxPlainWell(cornerRadius: 14) {
                                VStack(alignment: .leading, spacing: 8) {
                                    ZStack {
                                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                                            .fill(Color.black.opacity(0.24))
                                            .frame(height: 128)
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                                    .strokeBorder(ToolboxGlassTheme.swiftUISubtleDivider, lineWidth: 0.75)
                                            )
                                        if let img = displayThumbs[info.id] {
                                            Image(nsImage: img)
                                                .resizable()
                                                .aspectRatio(contentMode: .fit)
                                                .frame(height: 124)
                                                .clipShape(RoundedRectangle(cornerRadius: 7))
                                        } else {
                                            Image(systemName: "display")
                                                .font(.system(size: 32))
                                                .foregroundColor(.white.opacity(0.45))
                                        }
                                        VStack {
                                            HStack {
                                                Text(info.isMain ? "主屏" : "外接屏")
                                                    .font(.system(size: 10, weight: .semibold))
                                                    .foregroundColor(.white)
                                                    .padding(.horizontal, 7)
                                                    .padding(.vertical, 3)
                                                    .background(Capsule().fill(info.isMain ? ToolboxGlassTheme.swiftUIAccentBlue.opacity(0.9) : Color.black.opacity(0.6)))
                                                Spacer()
                                                if isSelected {
                                                    Image(systemName: "checkmark.circle.fill")
                                                        .font(.system(size: 18))
                                                        .foregroundColor(ToolboxGlassTheme.swiftUIAccentBlue)
                                                        .background(Circle().fill(Color.white))
                                                }
                                            }
                                            Spacer()
                                        }
                                        .padding(8)
                                    }

                                    HStack {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(info.name)
                                                .font(.system(size: 13, weight: .semibold))
                                                .foregroundColor(ToolboxGlassTheme.swiftUILabelPrimary)
                                                .lineLimit(1)
                                            Text("\(info.pixelWidth)×\(info.pixelHeight) · \(Int(info.scaleFactor))x")
                                                .font(.system(size: 10.5))
                                                .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
                                        }
                                        Spacer()
                                        if isSelected {
                                            Text("已选中")
                                                .font(.system(size: 10.5, weight: .semibold))
                                                .foregroundColor(ToolboxGlassTheme.swiftUIAccentBlue)
                                        }
                                    }
                                }
                                .padding(10)
                            }
                            .overlay(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .stroke(isSelected ? ToolboxGlassTheme.swiftUIAccentBlue : Color.clear, lineWidth: 2)
                            )
                        }
                        .buttonStyle(.toolboxGlass(.subtle, cornerRadius: 14, isActive: isSelected))
                        .simultaneousGesture(TapGesture(count: 2).onEnded {
                            selectedDisplayID = info.id
                            onSelectDisplay(info)
                        })
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            }

            ToolboxPlainWell(cornerRadius: 12) {
                ScreenRecordingQuickParamsBar(
                    settingsService: settingsService,
                    micAuthDenied: micAuthDenied
                )
            }
            .padding(.horizontal, 16)
            .padding(.top, 4)

            HStack {
                Text(selectedDisplay.map {
                    let isHEVC = (RecordingCodec(rawValue: settingsService.screenRecordCodec) ?? .hevc).isHEVC
                    let maxEdge = ScreenRecordingPolicy.effectiveMaxLongEdge(isHEVC: isHEVC, capRawValue: settingsService.screenRecordResolutionCap)
                    let out = ScreenRecordingPolicy.pixelDimensions(pointSize: $0.frame.size, scaleFactor: $0.scaleFactor, maxLongEdge: maxEdge)
                    return "已选择：\($0.name)（预计 \(out.width)×\(out.height)）· 双击或回车开始"
                } ?? "请先点击选择一块要录制的显示器")
                    .font(.system(size: 11.5))
                    .foregroundColor(selectedDisplay == nil ? ToolboxGlassTheme.swiftUILabelSecondary : ToolboxGlassTheme.swiftUILabelPrimary)
                    .lineLimit(1)
                Spacer()
                Button {
                    if let target = selectedDisplay {
                        onSelectDisplay(target)
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "record.circle.fill")
                        Text("开始录制")
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(selectedDisplay == nil ? ToolboxGlassTheme.swiftUILabelMuted : .white)
                    .opacity(selectedDisplay == nil ? 0.55 : 1.0)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 7)
                }
                .buttonStyle(.toolboxGlass(selectedDisplay == nil ? .clear : .tinted(ToolboxGlassTheme.swiftUIDangerRed)))
                .disabled(selectedDisplay == nil)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
    }

    // MARK: 二级：选择窗口（单击高亮选中，双击/回车/点击「开始录制」启动）

    private var windowsSection: some View {
        let selectedWindow = windows.first(where: { $0.windowID == selectedWindowID })
        return VStack(spacing: 8) {
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11))
                        .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
                    TextField("搜索应用或窗口标题…", text: $searchText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12))
                        .foregroundColor(ToolboxGlassTheme.swiftUILabelPrimary)
                        .focused($isSearchFocused)
                    if !searchText.isEmpty {
                        Button {
                            searchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 12))
                                .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
                        }
                        .buttonStyle(.toolboxGlass(.subtle, cornerRadius: 10))
                        .help("清空搜索")
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(ToolboxGlassTheme.swiftUIPlainWellFill)
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(ToolboxGlassTheme.swiftUISubtleDivider, lineWidth: 0.75)
                        )
                )
            }
            .padding(.horizontal, 16)

            if isLoadingWindows && windows.isEmpty {
                Spacer()
                ProgressView()
                    .controlSize(.small)
                Text("正在获取窗口列表…")
                    .font(.system(size: 11))
                    .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
                Spacer()
            } else if filteredWindows.isEmpty {
                Spacer()
                Text(searchText.isEmpty ? "未找到可录制的窗口" : "没有匹配「\(searchText)」的窗口")
                    .font(.system(size: 12))
                    .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
                Spacer()
            } else {
                ScrollView {
                    let columns = [GridItem(.adaptive(minimum: 205, maximum: 240), spacing: 10)]
                    LazyVGrid(columns: columns, spacing: 10) {
                        ForEach(filteredWindows) { cand in
                            let isSelected = selectedWindowID == cand.windowID
                            Button {
                                selectedWindowID = cand.windowID
                            } label: {
                                windowCard(cand, isSelected: isSelected)
                            }
                            .buttonStyle(.toolboxGlass(.subtle, cornerRadius: 14, isActive: isSelected))
                            .simultaneousGesture(TapGesture(count: 2).onEnded {
                                selectedWindowID = cand.windowID
                                onSelectWindow(cand)
                            })
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                }
            }

            ToolboxPlainWell(cornerRadius: 12) {
                ScreenRecordingQuickParamsBar(
                    settingsService: settingsService,
                    micAuthDenied: micAuthDenied
                )
            }
            .padding(.horizontal, 16)

            HStack {
                Text(selectedWindow.map {
                    let isHEVC = (RecordingCodec(rawValue: settingsService.screenRecordCodec) ?? .hevc).isHEVC
                    let maxEdge = ScreenRecordingPolicy.effectiveMaxLongEdge(isHEVC: isHEVC, capRawValue: settingsService.screenRecordResolutionCap)
                    let out = ScreenRecordingPolicy.pixelDimensions(pointSize: $0.globalRect.size, scaleFactor: $0.scaleFactor, maxLongEdge: maxEdge)
                    return "已选择：\($0.appName)（预计 \(out.width)×\(out.height)）· 双击或回车开始"
                } ?? "请先点击选择一个窗口（单窗隔离：覆盖其他窗口也录不到）")
                    .font(.system(size: 11))
                    .foregroundColor(selectedWindow == nil ? ToolboxGlassTheme.swiftUILabelSecondary : ToolboxGlassTheme.swiftUILabelPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer()
                Button {
                    if let target = selectedWindow {
                        onSelectWindow(target)
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "record.circle.fill")
                        Text("开始录制")
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(selectedWindow == nil ? ToolboxGlassTheme.swiftUILabelMuted : .white)
                    .opacity(selectedWindow == nil ? 0.55 : 1.0)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 7)
                }
                .buttonStyle(.toolboxGlass(selectedWindow == nil ? .clear : .tinted(ToolboxGlassTheme.swiftUIDangerRed)))
                .disabled(selectedWindow == nil)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 10)
        }
    }

    private func windowCard(_ cand: RecordingWindowCandidate, isSelected: Bool) -> some View {
        let isHEVC = (RecordingCodec(rawValue: settingsService.screenRecordCodec) ?? .hevc).isHEVC
        let dims = ScreenRecordingPolicy.pixelDimensions(
            pointSize: cand.globalRect.size,
            scaleFactor: cand.scaleFactor,
            maxLongEdge: ScreenRecordingPolicy.effectiveMaxLongEdge(
                isHEVC: isHEVC,
                capRawValue: settingsService.screenRecordResolutionCap
            )
        )
        return ToolboxPlainWell(cornerRadius: 14) {
            VStack(alignment: .leading, spacing: 6) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.black.opacity(0.24))
                        .frame(height: 110)
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(ToolboxGlassTheme.swiftUISubtleDivider, lineWidth: 0.75)
                        )
                    if let thumb = windowThumbs[cand.windowID] {
                        Image(nsImage: thumb)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(height: 106)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                    } else {
                        Image(systemName: "macwindow")
                            .font(.system(size: 26))
                            .foregroundColor(.white.opacity(0.35))
                    }
                    VStack {
                        HStack {
                            if isSelected {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.system(size: 17))
                                    .foregroundColor(ToolboxGlassTheme.swiftUIAccentBlue)
                                    .background(Circle().fill(Color.white))
                            }
                            Spacer()
                            if !cand.isOnScreen {
                                Text("后台")
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Capsule().fill(Color.black.opacity(0.65)))
                            }
                        }
                        Spacer()
                    }
                    .padding(6)
                }

                HStack(spacing: 6) {
                    if let icon = appIcons[cand.ownerPID] {
                        Image(nsImage: icon)
                            .resizable()
                            .frame(width: 18, height: 18)
                    } else {
                        Image(systemName: "app")
                            .font(.system(size: 13))
                            .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
                            .frame(width: 18, height: 18)
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        Text(cand.appName)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundColor(ToolboxGlassTheme.swiftUILabelPrimary)
                            .lineLimit(1)
                        Text(ScreenRecordingPolicy.windowSubtitle(title: cand.title, width: dims.width, height: dims.height))
                            .font(.system(size: 10))
                            .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer()
                }
            }
            .padding(8)
        }
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(isSelected ? ToolboxGlassTheme.swiftUIAccentBlue : Color.clear, lineWidth: 2)
        )
    }

    // MARK: 底栏

    private var footerBar: some View {
        let codecName = (RecordingCodec(rawValue: settingsService.screenRecordCodec) ?? .hevc).shortName
        let capName = (ScreenRecordingPolicy.ResolutionCap(rawValue: settingsService.screenRecordResolutionCap) ?? .p1080).displayName
        let containerName = (RecordingContainer(rawValue: settingsService.screenRecordContainer) ?? .mp4).displayName
        let stopHint = settingsService.screenRecordStopHotkey.displayFull
        let pauseHint = settingsService.screenRecordPauseHotkey.displayFull
        return HStack(spacing: 8) {
            Text("\(codecName) · \(settingsService.screenRecordFPS)fps · \(capName) · \(containerName) · \(displayOutputPath)")
                .font(.system(size: 10.5))
                .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            Text("\(stopHint) 结束 · \(pauseHint) 暂停 · Esc \(nav.step == .modes ? "关闭" : "返回")")
                .font(.system(size: 10))
                .foregroundColor(ToolboxGlassTheme.swiftUILabelMuted)
                .lineLimit(1)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 9)
    }

    // MARK: 按需抓缩略图（离开或关闭即取消并释放）

    private func loadDisplaysAndThumbs() {
        displayLoadTask?.cancel()
        let list = ScreenRecordingService.fetchDisplays()
        displays = list
        if selectedDisplayID == nil || !list.contains(where: { $0.id == selectedDisplayID }) {
            let mouseLoc = NSEvent.mouseLocation
            let mouseScreenID = NSScreen.screens.first(where: { NSMouseInRect(mouseLoc, $0.frame, false) })?.displayID
            selectedDisplayID = mouseScreenID ?? list.first(where: { $0.isMain })?.id ?? list.first?.id
        }
        displayLoadTask = Task.detached(priority: .userInitiated) {
            var images: [CGDirectDisplayID: CGImage] = [:]
            for info in list {
                if Task.isCancelled { return }
                if let cg = ScreenRecordingService.captureDisplayThumbnail(displayID: info.id, maxWidth: 360) {
                    images[info.id] = cg
                }
            }
            if Task.isCancelled { return }
            let snapshot = images
            await MainActor.run {
                var nsMap: [CGDirectDisplayID: NSImage] = [:]
                for (id, cg) in snapshot {
                    nsMap[id] = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                }
                displayThumbs = nsMap
            }
        }
    }

    private func loadWindowsAndThumbs() {
        windowLoadTask?.cancel()
        isLoadingWindows = true
        windowLoadTask = Task.detached(priority: .userInitiated) {
            let fetched = await ScreenRecordingService.fetchAllWindowsAndThumbnails(maxWidth: 320)
            if Task.isCancelled { return }
            let cands = fetched.candidates
            let thumbs = fetched.thumbnails
            await MainActor.run {
                windows = cands
                var iconMap: [pid_t: NSImage] = [:]
                for w in cands {
                    if iconMap[w.ownerPID] == nil, let icon = NSRunningApplication(processIdentifier: w.ownerPID)?.icon {
                        iconMap[w.ownerPID] = icon
                    }
                }
                appIcons = iconMap
                var nsMap: [CGWindowID: NSImage] = [:]
                for (id, cg) in thumbs {
                    nsMap[id] = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                }
                windowThumbs = nsMap
                isLoadingWindows = false
            }
        }
    }
}

@MainActor
final class ScreenRecordingLauncherPanel: NSWindow, NSWindowDelegate {

    private var keyMonitor: Any?
    private let navState = LauncherNavState()
    var onCancel: (() -> Void)?

    init(
        settingsService: SettingsService,
        onSelectDisplay: @escaping (RecordingDisplayInfo) -> Void,
        onSelectRegion: @escaping () -> Void,
        onSelectWindow: @escaping (RecordingWindowCandidate) -> Void,
        onOpenSettings: @escaping () -> Void,
        onClose: @escaping () -> Void
    ) {
        let initialSize = NSSize(width: 520, height: 252)
        super.init(
            contentRect: NSRect(origin: .zero, size: initialSize),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        self.title = "屏幕录制"
        self.titleVisibility = .hidden
        self.titlebarAppearsTransparent = true
        self.isMovable = true
        self.isMovableByWindowBackground = true
        self.standardWindowButton(.miniaturizeButton)?.isHidden = true
        self.standardWindowButton(.zoomButton)?.isHidden = true
        self.level = .floating
        self.backgroundColor = .clear
        self.isOpaque = false
        self.hasShadow = true
        self.isReleasedWhenClosed = false
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        self.onCancel = onClose
        self.delegate = self

        let root = ScreenRecordingLauncherView(
            settingsService: settingsService,
            nav: navState,
            onSelectDisplay: onSelectDisplay,
            onSelectRegion: onSelectRegion,
            onSelectWindow: onSelectWindow,
            onOpenSettings: onOpenSettings,
            onStepResize: { [weak self] targetSize in
                self?.resizeKeepingCenter(to: targetSize)
            }
        )
        self.contentViewController = NSHostingController(rootView: root)
        self.setContentSize(initialSize)
        self.center()
    }

    private func resizeKeepingCenter(to newSize: NSSize) {
        let oldFrame = frame
        let rawFrame = frameRect(forContentRect: NSRect(origin: .zero, size: newSize))
        let desired = NSRect(
            x: oldFrame.midX - rawFrame.width / 2,
            y: oldFrame.midY - rawFrame.height / 2,
            width: rawFrame.width,
            height: rawFrame.height
        )
        let targetScreen = screen ?? NSScreen.main ?? NSScreen.screens.first
        let clamped: NSRect
        if let vf = targetScreen?.visibleFrame {
            clamped = ScreenRecordingPolicy.clampedFrame(desired, inside: vf)
        } else {
            clamped = desired
        }
        setFrame(clamped, display: true, animate: true)
        WindowBackingScale.apply(self, for: targetScreen)
    }

    func present() {
        NSApp.activate(ignoringOtherApps: true)
        makeKeyAndOrderFront(nil)
        WindowBackingScale.apply(self, for: screen ?? NSScreen.main ?? NSScreen.screens.first)
        if keyMonitor == nil {
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, self.isKeyWindow else { return event }
                if event.keyCode == 53 {
                    if self.navState.step != .modes {
                        self.navState.step = .modes
                    } else {
                        self.onCancel?()
                    }
                    return nil
                }
                if event.keyCode == 36 || event.keyCode == 76 { // Return / Numpad Enter
                    if self.navState.step != .modes {
                        self.navState.onConfirmKey?()
                        return nil
                    }
                }
                return event
            }
        }
    }

    func dismiss() {
        if let m = keyMonitor {
            NSEvent.removeMonitor(m)
            keyMonitor = nil
        }
        navState.onConfirmKey = nil
        delegate = nil
        orderOut(nil)
        contentViewController = nil
        close()
    }

    func windowWillClose(_ notification: Notification) {
        if let m = keyMonitor {
            NSEvent.removeMonitor(m)
            keyMonitor = nil
        }
        navState.onConfirmKey = nil
        contentViewController = nil
        onCancel?()
    }
}

// MARK: - 2. 跨屏区域框选器

@MainActor
final class ScreenRecordingRegionPicker {

    var onConfirm: ((CGRect, NSScreen, CGDirectDisplayID, CGFloat) -> Void)?
    var onCancel: (() -> Void)?

    private var panels: [NSPanel] = []
    private var views: [RegionPickerCanvasView] = []
    private var escMonitor: Any?

    func start(settingsService: SettingsService) {
        stop()
        for screen in NSScreen.screens {
            let panel = NSPanel(
                contentRect: screen.frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            panel.level = .screenSaver
            panel.hidesOnDeactivate = false
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            let view = RegionPickerCanvasView(
                frame: NSRect(origin: .zero, size: screen.frame.size),
                screen: screen,
                settingsService: settingsService
            )
            view.onBeginDrag = { [weak self, weak view] in
                guard let self, let activeView = view else { return }
                for other in self.views where other !== activeView {
                    other.clearSelection()
                }
            }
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
            WindowBackingScale.apply(panel, for: screen)
            panel.makeKeyAndOrderFront(nil)
            panel.invalidateCursorRects(for: view)
            panels.append(panel)
            views.append(view)
        }
        let mouseLoc = NSEvent.mouseLocation
        for v in views {
            v.syncImmediateCursorIfContains(globalMouseLocation: mouseLoc)
        }
        escMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            if event.keyCode == 53 {
                self.stop()
                self.onCancel?()
                return nil
            }
            if event.keyCode == 36 || event.keyCode == 76 { // Return / Numpad Enter
                if let activeView = self.views.first(where: { $0.hasActiveSelection }) {
                    activeView.confirmCurrentSelection()
                    return nil
                }
            }
            return event
        }
    }

    func stop() {
        let hadPanels = !panels.isEmpty
        if let m = escMonitor {
            NSEvent.removeMonitor(m)
            escMonitor = nil
        }
        for v in views {
            v.clearSelection()
        }
        for p in panels {
            p.orderOut(nil)
            p.contentView = nil
            p.close()
        }
        panels.removeAll()
        views.removeAll()
        if hadPanels {
            NSCursor.arrow.set()
        }
    }
}

private final class RegionPickerCanvasView: NSView {
    private enum ResizeHandle: CaseIterable {
        case topLeft, top, topRight
        case left, right
        case bottomLeft, bottom, bottomRight
    }

    private enum DragMode {
        case none
        case creating(start: CGPoint, previousSelection: CGRect?, didMove: Bool)
        case moving(startMouse: CGPoint, startRect: CGRect, didMove: Bool)
        case resizing(handle: ResizeHandle, startMouse: CGPoint, startRect: CGRect)
    }

    private let screen: NSScreen
    private let settingsService: SettingsService
    var onBeginDrag: (() -> Void)?
    var onConfirm: ((CGRect, NSScreen) -> Void)?
    var onCancel: (() -> Void)?

    private let handleHitRadius: CGFloat = 10
    private var dragMode: DragMode = .none
    private var selectionRect: CGRect?
    private var actionBar: ToolboxGlassView?
    private var actionBarHostingView: NSHostingView<ScreenRecordingRegionBarView>?

    var hasActiveSelection: Bool {
        guard let sel = selectionRect else { return false }
        return sel.width >= 32 && sel.height >= 32 && actionBar != nil
    }

    init(frame: NSRect, screen: NSScreen, settingsService: SettingsService) {
        self.screen = screen
        self.settingsService = settingsService
        super.init(frame: frame)
        wantsLayer = true
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func subtractRect(_ rect: CGRect, cutting hole: CGRect) -> [CGRect] {
        let cut = rect.intersection(hole)
        guard !cut.isEmpty else { return rect.isEmpty ? [] : [rect] }
        let pieces: [CGRect] = [
            CGRect(x: rect.minX, y: cut.maxY, width: rect.width, height: rect.maxY - cut.maxY),
            CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: cut.minY - rect.minY),
            CGRect(x: rect.minX, y: cut.minY, width: cut.minX - rect.minX, height: cut.height),
            CGRect(x: cut.maxX, y: cut.minY, width: rect.maxX - cut.maxX, height: cut.height),
        ]
        return pieces.filter { $0.width > 0.5 && $0.height > 0.5 }
    }

    private func addSafeCursorRect(_ rect: CGRect, cursor: NSCursor, excluding hole: CGRect?) {
        let clipped = rect.intersection(bounds)
        guard clipped.width > 0.5 && clipped.height > 0.5 else { return }
        guard let hole, !hole.isEmpty else {
            addCursorRect(clipped, cursor: cursor)
            return
        }
        for piece in subtractRect(clipped, cutting: hole) {
            addCursorRect(piece, cursor: cursor)
        }
    }

    private func handleCenter(_ handle: ResizeHandle, in sel: CGRect) -> CGPoint {
        switch handle {
        case .topLeft: return CGPoint(x: sel.minX, y: sel.maxY)
        case .top: return CGPoint(x: sel.midX, y: sel.maxY)
        case .topRight: return CGPoint(x: sel.maxX, y: sel.maxY)
        case .left: return CGPoint(x: sel.minX, y: sel.midY)
        case .right: return CGPoint(x: sel.maxX, y: sel.midY)
        case .bottomLeft: return CGPoint(x: sel.minX, y: sel.minY)
        case .bottom: return CGPoint(x: sel.midX, y: sel.minY)
        case .bottomRight: return CGPoint(x: sel.maxX, y: sel.minY)
        }
    }

    private func hitTestHandle(at p: CGPoint, in sel: CGRect) -> ResizeHandle? {
        guard sel.width >= 32 && sel.height >= 32 else { return nil }
        let r = handleHitRadius
        // 角点优先
        for h in [ResizeHandle.topLeft, .topRight, .bottomLeft, .bottomRight] {
            let c = handleCenter(h, in: sel)
            if abs(p.x - c.x) <= r && abs(p.y - c.y) <= r {
                return h
            }
        }
        // 边线热区
        let edgePad: CGFloat = 8
        if p.y >= sel.minY + edgePad && p.y <= sel.maxY - edgePad {
            if abs(p.x - sel.minX) <= r { return .left }
            if abs(p.x - sel.maxX) <= r { return .right }
        }
        if p.x >= sel.minX + edgePad && p.x <= sel.maxX - edgePad {
            if abs(p.y - sel.maxY) <= r { return .top }
            if abs(p.y - sel.minY) <= r { return .bottom }
        }
        return nil
    }

    private func cursorForPoint(_ local: CGPoint) -> NSCursor {
        if let bar = actionBar, !bar.isHidden, bar.frame.contains(local) {
            return .arrow
        }
        if case .moving = dragMode {
            return .closedHand
        }
        if let sel = selectionRect, sel.width >= 32 && sel.height >= 32 {
            if let handle = hitTestHandle(at: local, in: sel) {
                switch handle {
                case .left, .right: return .resizeLeftRight
                case .top, .bottom: return .resizeUpDown
                case .topLeft, .topRight, .bottomLeft, .bottomRight: return .crosshair
                }
            }
            if sel.contains(local) {
                return .openHand
            }
        }
        return .crosshair
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        guard !bounds.isEmpty else { return }
        let barHole: CGRect? = {
            guard let bar = actionBar, !bar.isHidden else { return nil }
            let h = bar.frame.intersection(bounds)
            return h.isEmpty ? nil : h
        }()

        // 1. 底层画布空白区：十字准星（挖掉悬浮面板与选区）
        addSafeCursorRect(bounds, cursor: .crosshair, excluding: barHole)

        // 2. 已有有效选区：内部可拖拽平移（openHand），4 边可缩放（resize*），4 角为十字
        if let sel = selectionRect, sel.width >= 32 && sel.height >= 32 {
            let inset: CGFloat = 6
            let inner = sel.insetBy(dx: inset, dy: inset)
            if inner.width > 4 && inner.height > 4 {
                let handCursor: NSCursor = {
                    if case .moving = dragMode { return .closedHand }
                    return .openHand
                }()
                addSafeCursorRect(inner, cursor: handCursor, excluding: barHole)
            }
            let r: CGFloat = 7
            let hSpan = max(4, sel.width - r * 2)
            let vSpan = max(4, sel.height - r * 2)
            addSafeCursorRect(CGRect(x: sel.minX - r, y: sel.minY + r, width: r * 2, height: vSpan), cursor: .resizeLeftRight, excluding: barHole)
            addSafeCursorRect(CGRect(x: sel.maxX - r, y: sel.minY + r, width: r * 2, height: vSpan), cursor: .resizeLeftRight, excluding: barHole)
            addSafeCursorRect(CGRect(x: sel.minX + r, y: sel.maxY - r, width: hSpan, height: r * 2), cursor: .resizeUpDown, excluding: barHole)
            addSafeCursorRect(CGRect(x: sel.minX + r, y: sel.minY - r, width: hSpan, height: r * 2), cursor: .resizeUpDown, excluding: barHole)
            for h in [ResizeHandle.topLeft, .topRight, .bottomLeft, .bottomRight] {
                let c = handleCenter(h, in: sel)
                addSafeCursorRect(CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2), cursor: .crosshair, excluding: barHole)
            }
        }

        // 3. 悬浮面板：始终为普通箭头（零重叠，绝不被十字准星盖住）
        if let barHole {
            addCursorRect(barHole, cursor: .arrow)
        }
    }

    func syncImmediateCursorIfContains(globalMouseLocation: NSPoint) {
        guard NSMouseInRect(globalMouseLocation, screen.frame, false) else { return }
        let local = CGPoint(x: globalMouseLocation.x - screen.frame.minX, y: globalMouseLocation.y - screen.frame.minY)
        cursorForPoint(local).set()
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.36).setFill()
        bounds.fill()

        guard let sel = selectionRect, sel.width >= 2, sel.height >= 2 else {
            drawHint("拖拽框选录屏区域，按 Esc 取消", at: CGPoint(x: bounds.midX, y: bounds.midY))
            return
        }

        // 挖空选区时保留极微弱 alpha=0.004，视觉全透明但防止点击穿透到底下窗口触发失活隐藏
        NSGraphicsContext.saveGraphicsState()
        NSColor.black.withAlphaComponent(0.004).setFill()
        sel.fill(using: .copy)
        NSGraphicsContext.restoreGraphicsState()

        let path = NSBezierPath(rect: sel.insetBy(dx: -1, dy: -1))
        path.lineWidth = 2.0
        ToolboxGlassTheme.dangerRed.setStroke()
        path.stroke()

        // 绘制 8 个白色圆点控制点（仅有效选区显示，提示可拖拽缩放）
        if sel.width >= 32 && sel.height >= 32 {
            let radius: CGFloat = 4.0
            for handle in ResizeHandle.allCases {
                let c = handleCenter(handle, in: sel)
                let dotRect = CGRect(x: c.x - radius, y: c.y - radius, width: radius * 2, height: radius * 2)
                let dotPath = NSBezierPath(ovalIn: dotRect)
                NSColor.white.setFill()
                dotPath.fill()
                ToolboxGlassTheme.dangerRed.setStroke()
                dotPath.lineWidth = 1.5
                dotPath.stroke()
            }
        }

        let isHEVC = (RecordingCodec(rawValue: settingsService.screenRecordCodec) ?? .hevc).isHEVC
        let dims = ScreenRecordingPolicy.pixelDimensions(
            pointSize: sel.size,
            scaleFactor: screen.backingScaleFactor,
            maxLongEdge: ScreenRecordingPolicy.effectiveMaxLongEdge(
                isHEVC: isHEVC,
                capRawValue: settingsService.screenRecordResolutionCap
            )
        )
        drawSizeBadge("\(dims.width) × \(dims.height)", above: sel)
    }

    private func drawHint(_ text: String, at center: CGPoint) {
        let dark = ToolboxGlassTheme.isDark(effectiveAppearance)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 15, weight: .medium),
            .foregroundColor: ToolboxGlassTheme.labelPrimary,
        ]
        let size = (text as NSString).size(withAttributes: attrs)
        let pill = NSRect(x: center.x - size.width / 2 - 16, y: center.y - size.height / 2 - 8, width: size.width + 32, height: size.height + 16)
        let bg = dark
            ? NSColor(srgbRed: 0.10, green: 0.11, blue: 0.14, alpha: 0.84)
            : NSColor.white.withAlphaComponent(0.86)
        bg.setFill()
        let path = NSBezierPath(roundedRect: pill, xRadius: pill.height / 2, yRadius: pill.height / 2)
        path.fill()
        ToolboxGlassTheme.panelBorder.setStroke()
        path.lineWidth = 0.75
        path.stroke()
        (text as NSString).draw(at: CGPoint(x: pill.minX + 16, y: pill.minY + 8), withAttributes: attrs)
    }

    private func safeLocalFrame() -> CGRect {
        let vf = screen.visibleFrame
        let sf = screen.frame
        let x = vf.minX - sf.minX
        let y = vf.minY - sf.minY
        return CGRect(x: x, y: y, width: vf.width, height: vf.height)
    }

    private func drawSizeBadge(_ text: String, above sel: CGRect) {
        let dark = ToolboxGlassTheme.isDark(effectiveAppearance)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold),
            .foregroundColor: ToolboxGlassTheme.labelPrimary,
        ]
        let size = (text as NSString).size(withAttributes: attrs)
        let badgeSize = CGSize(width: size.width + 16, height: size.height + 8)
        let origin = ScreenRecordingPolicy.regionSizeBadgeOrigin(
            selection: sel,
            badgeSize: badgeSize,
            safeFrame: safeLocalFrame()
        )
        let pill = NSRect(origin: origin, size: badgeSize)
        let bg = dark
            ? NSColor(srgbRed: 0.10, green: 0.11, blue: 0.14, alpha: 0.86)
            : NSColor.white.withAlphaComponent(0.88)
        bg.setFill()
        let path = NSBezierPath(roundedRect: pill, xRadius: 7, yRadius: 7)
        path.fill()
        ToolboxGlassTheme.panelBorder.setStroke()
        path.lineWidth = 0.75
        path.stroke()
        (text as NSString).draw(at: CGPoint(x: pill.minX + 8, y: pill.minY + 4), withAttributes: attrs)
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if let bar = actionBar, !bar.isHidden, bar.frame.contains(p) {
            return
        }
        onBeginDrag?()

        if let sel = selectionRect, sel.width >= 32 && sel.height >= 32 {
            // 1. 命中边/角控制点 → 调整选区大小
            if let handle = hitTestHandle(at: p, in: sel) {
                dragMode = .resizing(handle: handle, startMouse: p, startRect: sel)
                hideActionBar()
                window?.invalidateCursorRects(for: self)
                syncImmediateCursorIfContains(globalMouseLocation: NSEvent.mouseLocation)
                return
            }
            // 2. 命中选区内部 → 单击保留不变，拖拽整体平移
            if sel.contains(p) {
                dragMode = .moving(startMouse: p, startRect: sel, didMove: false)
                NSCursor.closedHand.set()
                return
            }
        }

        // 3. 选区外部 → 拖拽超过阈值才清空旧选区重画，纯单击误触保留原选区
        dragMode = .creating(start: p, previousSelection: selectionRect, didMove: false)
    }

    func clearSelection() {
        guard selectionRect != nil || actionBar != nil else { return }
        hideActionBar()
        dragMode = .none
        selectionRect = nil
        needsDisplay = true
        window?.invalidateCursorRects(for: self)
    }

    override func mouseDragged(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        switch dragMode {
        case .none:
            return

        case let .creating(start, prev, didMove):
            let moved = didMove || hypot(p.x - start.x, p.y - start.y) >= 4
            guard moved else { return }
            if !didMove {
                hideActionBar()
            }
            dragMode = .creating(start: start, previousSelection: prev, didMove: true)
            selectionRect = CGRect(
                x: min(start.x, p.x),
                y: min(start.y, p.y),
                width: abs(p.x - start.x),
                height: abs(p.y - start.y)
            ).intersection(bounds)
            needsDisplay = true

        case let .moving(startMouse, startRect, didMove):
            let dx = p.x - startMouse.x
            let dy = p.y - startMouse.y
            let moved = didMove || hypot(dx, dy) >= 2
            guard moved else { return }
            if !didMove {
                dragMode = .moving(startMouse: startMouse, startRect: startRect, didMove: true)
            }
            let maxX = max(bounds.minX, bounds.maxX - startRect.width)
            let maxY = max(bounds.minY, bounds.maxY - startRect.height)
            let clampedOrigin = CGPoint(
                x: max(bounds.minX, min(startRect.minX + dx, maxX)),
                y: max(bounds.minY, min(startRect.minY + dy, maxY))
            )
            let nextSel = CGRect(origin: clampedOrigin, size: startRect.size)
            selectionRect = nextSel
            // 拖动平移期间直接同步更新悬浮面板位置，无需重建 NSHostingView，丝滑零闪烁
            repositionActionBar(for: nextSel)
            NSCursor.closedHand.set()
            needsDisplay = true

        case let .resizing(handle, startMouse, startRect):
            let dx = p.x - startMouse.x
            let dy = p.y - startMouse.y
            var minX = startRect.minX
            var maxX = startRect.maxX
            var minY = startRect.minY
            var maxY = startRect.maxY
            switch handle {
            case .topLeft: minX += dx; maxY += dy
            case .top: maxY += dy
            case .topRight: maxX += dx; maxY += dy
            case .left: minX += dx
            case .right: maxX += dx
            case .bottomLeft: minX += dx; minY += dy
            case .bottom: minY += dy
            case .bottomRight: maxX += dx; minY += dy
            }
            selectionRect = CGRect(
                x: min(minX, maxX),
                y: min(minY, maxY),
                width: abs(maxX - minX),
                height: abs(maxY - minY)
            ).intersection(bounds)
            needsDisplay = true
        }
    }

    override func mouseUp(with event: NSEvent) {
        let mode = dragMode
        dragMode = .none

        switch mode {
        case .none:
            return

        case let .creating(_, prev, didMove):
            if !didMove {
                // 单击选区外未拖出新框：保留原选区和悬浮面板，不误删
                selectionRect = prev
                if let prev, prev.width >= 32, prev.height >= 32, actionBar == nil {
                    showActionBar(for: prev)
                }
                needsDisplay = true
                return
            }
            guard let sel = selectionRect, sel.width >= 32, sel.height >= 32 else {
                selectionRect = prev
                if let prev, prev.width >= 32, prev.height >= 32 {
                    showActionBar(for: prev)
                }
                needsDisplay = true
                return
            }
            showActionBar(for: sel)
            needsDisplay = true

        case let .moving(_, startRect, didMove):
            let finalSel = selectionRect ?? startRect
            selectionRect = finalSel
            if actionBar == nil {
                showActionBar(for: finalSel)
            } else if didMove {
                repositionActionBar(for: finalSel)
            }
            window?.invalidateCursorRects(for: self)
            syncImmediateCursorIfContains(globalMouseLocation: NSEvent.mouseLocation)
            needsDisplay = true

        case let .resizing(_, _, startRect):
            if let sel = selectionRect, sel.width >= 32, sel.height >= 32 {
                showActionBar(for: sel)
            } else {
                selectionRect = startRect
                showActionBar(for: startRect)
            }
            needsDisplay = true
        }
    }

    private func repositionActionBar(for sel: CGRect) {
        guard let bar = actionBar else { return }
        let safe = safeLocalFrame()
        let origin = ScreenRecordingPolicy.regionActionBarOrigin(
            selection: sel,
            barSize: bar.frame.size,
            safeFrame: safe
        )
        bar.frame = NSRect(origin: origin, size: bar.frame.size)
        window?.invalidateCursorRects(for: self)
    }

    private func showActionBar(for sel: CGRect) {
        hideActionBar()
        let micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        let micDenied = (micStatus == .denied || micStatus == .restricted)
        let rootView = ScreenRecordingRegionBarView(
            settingsService: settingsService,
            selectionPointSize: sel.size,
            scaleFactor: screen.backingScaleFactor,
            micAuthDenied: micDenied,
            onSpecChanged: { [weak self] in
                self?.needsDisplay = true
            },
            onConfirm: { [weak self] in
                self?.confirmTapped()
            },
            onReselect: { [weak self] in
                self?.reselectTapped()
            },
            onCancel: { [weak self] in
                self?.cancelTapped()
            }
        )
        let host = NSHostingView(rootView: rootView)
        host.translatesAutoresizingMaskIntoConstraints = false

        let bar = ToolboxGlassView(
            frame: .zero,
            cornerRadius: 14,
            style: .regular,
            tint: ToolboxGlassTheme.panelTint,
            interactive: true,
            mouseDownCanMoveWindow: false
        )
        bar.contentHost.addSubview(host)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: bar.contentHost.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: bar.contentHost.trailingAnchor),
            host.topAnchor.constraint(equalTo: bar.contentHost.topAnchor),
            host.bottomAnchor.constraint(equalTo: bar.contentHost.bottomAnchor),
        ])

        let rawFit = host.fittingSize
        let safe = safeLocalFrame()
        let barSize = CGSize(
            width: min(max(rawFit.width, 616), max(320, safe.width - 24)),
            height: min(max(rawFit.height, 108), max(108, safe.height - 24))
        )
        let origin = ScreenRecordingPolicy.regionActionBarOrigin(
            selection: sel,
            barSize: barSize,
            safeFrame: safe
        )
        bar.frame = NSRect(origin: origin, size: barSize)
        addSubview(bar)
        actionBar = bar
        actionBarHostingView = host
        window?.invalidateCursorRects(for: self)
        syncImmediateCursorIfContains(globalMouseLocation: NSEvent.mouseLocation)
    }

    private func hideActionBar() {
        let hadBar = (actionBar != nil)
        actionBarHostingView?.removeFromSuperview()
        actionBarHostingView = nil
        actionBar?.removeFromSuperview()
        actionBar = nil
        if hadBar {
            window?.invalidateCursorRects(for: self)
            syncImmediateCursorIfContains(globalMouseLocation: NSEvent.mouseLocation)
        }
    }

    func confirmCurrentSelection() {
        confirmTapped()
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

// MARK: - 3. 录制期间穿透边框（仅区域录制使用，hasShadow = false）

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
        self.hidesOnDeactivate = false
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = false
        self.ignoresMouseEvents = true
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        self.contentView = RecordingBorderView(frame: NSRect(origin: .zero, size: panelFrame.size), padding: pad)
        let hostScreen = NSScreen.screens.first(where: { $0.frame.intersects(globalRect) }) ?? NSScreen.main ?? NSScreen.screens.first
        WindowBackingScale.apply(self, for: hostScreen)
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
        ToolboxGlassTheme.dangerRed.withAlphaComponent(0.90).setStroke()
        path.stroke()
    }
}

// MARK: - 4. 居中倒数浮层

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

        let box = ToolboxGlassView(
            frame: NSRect(origin: .zero, size: size),
            cornerRadius: 28,
            style: .regular,
            tint: ToolboxGlassTheme.panelTint,
            interactive: false,
            mouseDownCanMoveWindow: false
        )

        label.font = NSFont.monospacedDigitSystemFont(ofSize: 64, weight: .bold)
        label.textColor = ToolboxGlassTheme.labelPrimary
        label.alignment = .center
        label.frame = NSRect(x: 0, y: 30, width: size.width, height: 80)
        box.contentHost.addSubview(label)
        self.contentView = box
        WindowBackingScale.apply(self, for: screen)
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func update(seconds: Int) {
        label.stringValue = "\(seconds)"
    }
}

// MARK: - 5. 录制完成右下角悬浮缩略卡片（单击预览 / 右键访达・转GIF・删除 / 10s自隐 / 悬停显示关闭）

@MainActor
final class ScreenRecordingCornerCardPanel: NSPanel {

    private let result: RecordingCompletedResult
    private let posterLayerView = NSView()
    private let closeButton = NSButton()
    private let playBadgeBox = NSView()
    private let statusHintLabel = NSTextField(labelWithString: "")
    private var autoDismissWorkItem: DispatchWorkItem?
    private var isHovered = false
    private var isMenuOpen = false
    private var isDismissing = false

    var onOpenPreview: ((RecordingCompletedResult) -> Void)?
    var onDismissOnly: (() -> Void)?

    init(result: RecordingCompletedResult, on screen: NSScreen) {
        self.result = result
        let hasNotice = (result.notice?.isEmpty == false)
        let size = NSSize(width: 268, height: hasNotice ? 210 : 192)
        let vf = screen.visibleFrame
        let origin = CGPoint(x: vf.maxX - size.width - 18, y: vf.minY + 18)
        super.init(
            contentRect: NSRect(origin: origin, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        self.level = .floating
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = true
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        self.hidesOnDeactivate = false

        let root = CornerCardHostView(frame: NSRect(origin: .zero, size: size))
        let contentHost = root.contentHost
        root.onHoverChanged = { [weak self] hovering in
            self?.handleHover(hovering)
        }
        root.onLeftClick = { [weak self] in
            self?.openPreviewTapped()
        }
        root.onRightClick = { [weak self] event, view in
            self?.showContextMenu(with: event, for: view)
        }

        // 上半部缩略图容器（纯 CALayer 渲染，零 intrinsicContentSize 撑爆风险）
        let thumbBox = NSView()
        thumbBox.wantsLayer = true
        thumbBox.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.22).cgColor
        thumbBox.layer?.cornerRadius = 9
        thumbBox.layer?.borderWidth = 0.75
        thumbBox.layer?.masksToBounds = true
        thumbBox.translatesAutoresizingMaskIntoConstraints = false
        contentHost.addSubview(thumbBox)
        root.borderedThumbBox = thumbBox

        posterLayerView.wantsLayer = true
        posterLayerView.layer?.contentsGravity = .resizeAspectFill
        posterLayerView.layer?.masksToBounds = true
        posterLayerView.translatesAutoresizingMaskIntoConstraints = false
        thumbBox.addSubview(posterLayerView)

        // 居中半透明播放圆章（浅/深背景均清晰）
        playBadgeBox.wantsLayer = true
        playBadgeBox.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.45).cgColor
        playBadgeBox.layer?.cornerRadius = 18
        playBadgeBox.translatesAutoresizingMaskIntoConstraints = false
        thumbBox.addSubview(playBadgeBox)

        let playIcon = NSImageView()
        playIcon.image = NSImage(systemSymbolName: "play.fill", accessibilityDescription: "预览")
        playIcon.contentTintColor = .white
        playIcon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
        playIcon.translatesAutoresizingMaskIntoConstraints = false
        playBadgeBox.addSubview(playIcon)

        // 右下角圆角时长胶囊
        let durPill = NSView()
        durPill.wantsLayer = true
        durPill.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.66).cgColor
        durPill.layer?.cornerRadius = 5
        durPill.translatesAutoresizingMaskIntoConstraints = false
        thumbBox.addSubview(durPill)

        let durLabel = NSTextField(labelWithString: ScreenRecordingPolicy.formatDuration(result.duration))
        durLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .semibold)
        durLabel.textColor = .white
        durLabel.translatesAutoresizingMaskIntoConstraints = false
        durPill.addSubview(durLabel)

        // 左上角悬停关闭按钮（深底衬确保浅色首帧下依然清晰）
        closeButton.bezelStyle = .inline
        closeButton.isBordered = false
        closeButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "关闭预览")
        closeButton.contentTintColor = .white
        closeButton.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 10, weight: .bold)
        closeButton.wantsLayer = true
        closeButton.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.62).cgColor
        closeButton.layer?.cornerRadius = 11
        closeButton.layer?.borderWidth = 0.5
        closeButton.layer?.borderColor = NSColor.white.withAlphaComponent(0.28).cgColor
        closeButton.target = self
        closeButton.action = #selector(closeOnlyTapped)
        closeButton.toolTip = "关闭预览（不会删除视频文件）"
        closeButton.alphaValue = 0
        closeButton.translatesAutoresizingMaskIntoConstraints = false
        thumbBox.addSubview(closeButton)

        let titleLabel = NSTextField(labelWithString: result.fileURL.lastPathComponent)
        titleLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        titleLabel.textColor = ToolboxGlassTheme.labelPrimary
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        contentHost.addSubview(titleLabel)

        let metaText = "\(result.pixelWidth)×\(result.pixelHeight) · \(ScreenRecordingPolicy.formatFileSize(result.fileSizeBytes))"
        statusHintLabel.stringValue = metaText
        statusHintLabel.font = NSFont.systemFont(ofSize: 10)
        statusHintLabel.textColor = ToolboxGlassTheme.labelSecondary
        statusHintLabel.lineBreakMode = .byTruncatingTail
        statusHintLabel.translatesAutoresizingMaskIntoConstraints = false
        contentHost.addSubview(statusHintLabel)

        let actionHintLabel = NSTextField(labelWithString: "单击预览 · 右键更多")
        actionHintLabel.font = NSFont.systemFont(ofSize: 9.5)
        actionHintLabel.textColor = ToolboxGlassTheme.labelMuted
        actionHintLabel.lineBreakMode = .byTruncatingTail
        actionHintLabel.translatesAutoresizingMaskIntoConstraints = false
        contentHost.addSubview(actionHintLabel)

        var noticeLabel: NSTextField?
        if let notice = result.notice, !notice.isEmpty {
            let nl = NSTextField(labelWithString: notice)
            nl.font = NSFont.systemFont(ofSize: 9.5, weight: .medium)
            nl.textColor = ToolboxGlassTheme.warningOrange
            nl.lineBreakMode = .byTruncatingTail
            nl.toolTip = notice
            nl.translatesAutoresizingMaskIntoConstraints = false
            contentHost.addSubview(nl)
            noticeLabel = nl
        }

        var constraints: [NSLayoutConstraint] = [
            thumbBox.topAnchor.constraint(equalTo: contentHost.topAnchor, constant: 8),
            thumbBox.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor, constant: 8),
            thumbBox.trailingAnchor.constraint(equalTo: contentHost.trailingAnchor, constant: -8),
            thumbBox.heightAnchor.constraint(equalToConstant: 126),

            posterLayerView.topAnchor.constraint(equalTo: thumbBox.topAnchor),
            posterLayerView.bottomAnchor.constraint(equalTo: thumbBox.bottomAnchor),
            posterLayerView.leadingAnchor.constraint(equalTo: thumbBox.leadingAnchor),
            posterLayerView.trailingAnchor.constraint(equalTo: thumbBox.trailingAnchor),

            playBadgeBox.centerXAnchor.constraint(equalTo: thumbBox.centerXAnchor),
            playBadgeBox.centerYAnchor.constraint(equalTo: thumbBox.centerYAnchor),
            playBadgeBox.widthAnchor.constraint(equalToConstant: 36),
            playBadgeBox.heightAnchor.constraint(equalToConstant: 36),
            playIcon.centerXAnchor.constraint(equalTo: playBadgeBox.centerXAnchor, constant: 1),
            playIcon.centerYAnchor.constraint(equalTo: playBadgeBox.centerYAnchor),

            durPill.trailingAnchor.constraint(equalTo: thumbBox.trailingAnchor, constant: -6),
            durPill.bottomAnchor.constraint(equalTo: thumbBox.bottomAnchor, constant: -6),
            durLabel.topAnchor.constraint(equalTo: durPill.topAnchor, constant: 2),
            durLabel.bottomAnchor.constraint(equalTo: durPill.bottomAnchor, constant: -2),
            durLabel.leadingAnchor.constraint(equalTo: durPill.leadingAnchor, constant: 5),
            durLabel.trailingAnchor.constraint(equalTo: durPill.trailingAnchor, constant: -5),

            closeButton.topAnchor.constraint(equalTo: thumbBox.topAnchor, constant: 6),
            closeButton.leadingAnchor.constraint(equalTo: thumbBox.leadingAnchor, constant: 6),
            closeButton.widthAnchor.constraint(equalToConstant: 22),
            closeButton.heightAnchor.constraint(equalToConstant: 22),

            titleLabel.topAnchor.constraint(equalTo: thumbBox.bottomAnchor, constant: 6),
            titleLabel.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor, constant: 10),
            titleLabel.trailingAnchor.constraint(equalTo: contentHost.trailingAnchor, constant: -10),

            statusHintLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 2),
            statusHintLabel.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor, constant: 10),
            statusHintLabel.trailingAnchor.constraint(equalTo: contentHost.trailingAnchor, constant: -10),

            actionHintLabel.topAnchor.constraint(equalTo: statusHintLabel.bottomAnchor, constant: 1),
            actionHintLabel.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor, constant: 10),
            actionHintLabel.trailingAnchor.constraint(equalTo: contentHost.trailingAnchor, constant: -10),
        ]
        if let nl = noticeLabel {
            constraints.append(contentsOf: [
                nl.topAnchor.constraint(equalTo: actionHintLabel.bottomAnchor, constant: 2),
                nl.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor, constant: 10),
                nl.trailingAnchor.constraint(equalTo: contentHost.trailingAnchor, constant: -10),
            ])
        }
        NSLayoutConstraint.activate(constraints)

        self.contentView = root
        self.setFrame(NSRect(origin: origin, size: size), display: true)
        WindowBackingScale.apply(self, for: screen)
        loadPosterAsync()
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func present() {
        alphaValue = 0
        orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.22
            animator().alphaValue = 1
        }
        scheduleAutoDismiss(seconds: 10.0)
    }

    func tearDown() {
        autoDismissWorkItem?.cancel()
        autoDismissWorkItem = nil
        posterLayerView.layer?.contents = nil
        orderOut(nil)
        contentView = nil
        close()
    }

    private func loadPosterAsync() {
        let url = result.fileURL
        Task { [weak self] in
            let cg = await ScreenRecordingGIFExporter.extractPosterFrame(from: url, maxWidth: 520)
            guard let cg else { return }
            guard let self else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.posterLayerView.layer?.contents = cg
            self.posterLayerView.layer?.contentsScale = self.backingScaleFactor
            CATransaction.commit()
        }
    }

    private func handleHover(_ hovering: Bool) {
        isHovered = hovering
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.16
            closeButton.animator().alphaValue = hovering ? 1.0 : 0.0
            playBadgeBox.animator().alphaValue = hovering ? 1.0 : 0.85
        }
        if hovering {
            autoDismissWorkItem?.cancel()
            autoDismissWorkItem = nil
        } else if !isMenuOpen && !isDismissing {
            scheduleAutoDismiss(seconds: 10.0)
        }
    }

    private func scheduleAutoDismiss(seconds: TimeInterval) {
        autoDismissWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                self?.dismissWithFade()
            }
        }
        autoDismissWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
    }

    private func dismissWithFade() {
        guard !isDismissing else { return }
        isDismissing = true
        autoDismissWorkItem?.cancel()
        autoDismissWorkItem = nil
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.24
            animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.tearDown()
                self.onDismissOnly?()
            }
        })
    }

    private func showContextMenu(with event: NSEvent, for view: NSView) {
        isMenuOpen = true
        autoDismissWorkItem?.cancel()
        autoDismissWorkItem = nil

        let menu = NSMenu()
        let previewItem = NSMenuItem(title: "打开播放预览", action: #selector(openPreviewTapped), keyEquivalent: "")
        previewItem.image = NSImage(systemSymbolName: "play.circle", accessibilityDescription: nil)
        previewItem.target = self
        menu.addItem(previewItem)

        let revealItem = NSMenuItem(title: "在访达中显示", action: #selector(revealTapped), keyEquivalent: "")
        revealItem.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
        revealItem.target = self
        menu.addItem(revealItem)

        let gifItem = NSMenuItem(title: "转为 GIF 动图（无声音）", action: #selector(exportGIFTapped), keyEquivalent: "")
        gifItem.image = NSImage(systemSymbolName: "photo.on.rectangle.angled", accessibilityDescription: nil)
        gifItem.target = self
        menu.addItem(gifItem)

        let copyItem = NSMenuItem(title: "拷贝文件", action: #selector(copyTapped), keyEquivalent: "")
        copyItem.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil)
        copyItem.target = self
        menu.addItem(copyItem)

        menu.addItem(NSMenuItem.separator())

        let deleteItem = NSMenuItem(title: "移入废纸篓（删除）", action: #selector(deleteTapped), keyEquivalent: "")
        deleteItem.image = NSImage(systemSymbolName: "trash", accessibilityDescription: nil)
        deleteItem.attributedTitle = NSAttributedString(
            string: "移入废纸篓（删除）",
            attributes: [.foregroundColor: NSColor.systemRed]
        )
        deleteItem.target = self
        menu.addItem(deleteItem)

        NSMenu.popUpContextMenu(menu, with: event, for: view)
        isMenuOpen = false
        if !isHovered && !isDismissing {
            scheduleAutoDismiss(seconds: 10.0)
        }
    }

    @objc private func openPreviewTapped() {
        guard !isDismissing else { return }
        isDismissing = true
        autoDismissWorkItem?.cancel()
        autoDismissWorkItem = nil
        let res = result
        tearDown()
        onOpenPreview?(res)
    }

    @objc private func closeOnlyTapped() {
        dismissWithFade()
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

    @objc private func exportGIFTapped() {
        let url = result.fileURL
        ToastHUD.show("正在转为 GIF 动图，请稍候…", duration: 30.0)
        dismissWithFade()
        Task.detached(priority: .utility) {
            do {
                let gifURL = try await ScreenRecordingGIFExporter.exportGIF(from: url)
                await MainActor.run {
                    ToastHUD.show("✓ GIF 已导出：\(gifURL.lastPathComponent)", duration: 3.0)
                    NSWorkspace.shared.activateFileViewerSelecting([gifURL])
                }
            } catch {
                await MainActor.run {
                    ToastHUD.show("GIF 导出失败：\(error.localizedDescription)", duration: 3.2)
                }
            }
        }
    }

    @objc private func deleteTapped() {
        do {
            try FileManager.default.trashItem(at: result.fileURL, resultingItemURL: nil)
            ToastHUD.show("已移入废纸篓")
            dismissWithFade()
        } catch {
            ToastHUD.show("删除失败：\(error.localizedDescription)")
        }
    }
}

private final class CornerCardHostView: NSView {
    let contentHost: NSView
    weak var borderedThumbBox: NSView? {
        didSet { syncThumbBorder() }
    }
    var onHoverChanged: ((Bool) -> Void)?
    var onLeftClick: (() -> Void)?
    var onRightClick: ((NSEvent, NSView) -> Void)?
    private var tracking: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        let temp = NSView(frame: NSRect(origin: .zero, size: frameRect.size))
        let installed = ToolboxGlass.installGlass(
            in: temp,
            cornerRadius: 16,
            style: .clear,
            tint: ToolboxGlassTheme.panelTint,
            interactive: true
        )
        self.contentHost = installed.contentHost
        super.init(frame: frameRect)
        wantsLayer = true
        for sub in temp.subviews {
            sub.removeFromSuperview()
            sub.frame = bounds
            addSubview(sub)
        }
    }

    required init?(coder: NSCoder) { return nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        syncThumbBorder()
    }

    private func syncThumbBorder() {
        guard let thumb = borderedThumbBox else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            thumb.layer?.borderColor = ToolboxGlassTheme.subtleDivider.cgColor
        }
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = tracking { removeTrackingArea(t) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        onHoverChanged?(false)
    }

    override func mouseDown(with event: NSEvent) {
        onLeftClick?()
    }

    override func rightMouseDown(with event: NSEvent) {
        onRightClick?(event, self)
    }
}

// MARK: - 6. 录制完成轻量预览浮窗（Apple Liquid Glass 明暗自适应 + 静音提醒 + 转 GIF）

private final class PreviewGlassHostView: NSView {
    let contentHost: NSView
    weak var borderedPlayerView: NSView? {
        didSet { syncPlayerBorder() }
    }

    override init(frame frameRect: NSRect) {
        let temp = NSView(frame: NSRect(origin: .zero, size: frameRect.size))
        let previewCornerRadius: CGFloat = {
            if #available(macOS 26.0, *) { return 16 }
            return 10
        }()
        let installed = ToolboxGlass.installGlass(
            in: temp,
            cornerRadius: previewCornerRadius,
            style: .clear,
            tint: ToolboxGlassTheme.panelTint
        )
        self.contentHost = installed.contentHost
        super.init(frame: frameRect)
        wantsLayer = true
        for sub in temp.subviews {
            sub.removeFromSuperview()
            sub.frame = bounds
            addSubview(sub)
        }
    }

    required init?(coder: NSCoder) { return nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        syncPlayerBorder()
    }

    private func syncPlayerBorder() {
        guard let pv = borderedPlayerView else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            pv.layer?.borderColor = ToolboxGlassTheme.subtleDivider.cgColor
        }
    }
}

/// 文件名重命名触发按钮：显式禁止触发窗口背景拖拽，悬停显示手型与柔和底色
private final class PreviewFileNameButton: NSButton {
    override var mouseDownCanMoveWindow: Bool { false }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 5
        addTrackingArea(NSTrackingArea(
            rect: .zero,
            options: [.activeInKeyWindow, .mouseEnteredAndExited, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
    }

    required init?(coder: NSCoder) { return nil }

    override func mouseEntered(with event: NSEvent) {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = ToolboxGlassTheme.plainWellFill.cgColor
        }
    }

    override func mouseExited(with event: NSEvent) {
        layer?.backgroundColor = nil
    }
}

/// 独立重命名输入框：显式禁止窗口拖拽，确保可流畅点选文字
private final class PreviewRenameTextField: NSTextField {
    override var mouseDownCanMoveWindow: Bool { false }
}

@MainActor
final class ScreenRecordingPreviewPanel: NSPanel {

    private var player: AVPlayer?
    private let playerView = AVPlayerView()
    private var trimBarView: ScreenRecordingTrimBarView?
    private let fileNameButton = PreviewFileNameButton(frame: .zero)
    private let renameField = PreviewRenameTextField(string: "")
    private let renameExtLabel = NSTextField(labelWithString: "")
    private let metaLabel = NSTextField(labelWithString: "")
    private var infoRow: NSStackView?
    private var isEditingFileName = false
    private var isCommittingRename = false
    private var renameOpenedAt: TimeInterval = 0
    private var currentResult: RecordingCompletedResult
    var onClose: (() -> Void)?

    private static func formatMetaText(for result: RecordingCompletedResult) -> String {
        "·  \(ScreenRecordingPolicy.formatDuration(result.duration))  ·  \(result.pixelWidth)×\(result.pixelHeight)  ·  \(ScreenRecordingPolicy.formatFileSize(result.fileSizeBytes))"
    }

    private func refreshInfoRow() {
        let name = currentResult.fileURL.lastPathComponent
        fileNameButton.title = name
        fileNameButton.toolTip = "点击修改文件名：\(name)"
        metaLabel.stringValue = Self.formatMetaText(for: currentResult)
    }

    init(result: RecordingCompletedResult) {
        self.currentResult = result
        let hasNotice = (result.notice?.isEmpty == false)
        let size = NSSize(width: 560, height: hasNotice ? 496 : 470)
        super.init(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        self.title = "录屏完成 — 工具箱"
        self.titlebarAppearsTransparent = true
        self.isMovableByWindowBackground = true
        self.level = .floating
        self.hidesOnDeactivate = false
        self.isOpaque = false
        self.backgroundColor = .clear
        self.isReleasedWhenClosed = false
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let root = PreviewGlassHostView(frame: NSRect(origin: .zero, size: size))
        let host = root.contentHost

        let initialItem = AVPlayerItem(asset: AVURLAsset(url: result.fileURL))
        initialItem.audioTimePitchAlgorithm = .timeDomain
        let avPlayer = AVPlayer(playerItem: initialItem)
        self.player = avPlayer
        playerView.player = avPlayer
        playerView.controlsStyle = .none
        playerView.wantsLayer = true
        playerView.layer?.cornerRadius = 10
        playerView.layer?.masksToBounds = true
        playerView.layer?.borderWidth = 0.75
        playerView.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(playerView)
        root.borderedPlayerView = playerView

        let trimBar = ScreenRecordingTrimBarView(
            fileURL: result.fileURL,
            duration: result.duration,
            pixelWidth: result.pixelWidth,
            pixelHeight: result.pixelHeight,
            player: avPlayer
        )
        trimBar.translatesAutoresizingMaskIntoConstraints = false
        trimBar.onPrepareForOverwrite = { [weak self] in
            guard let self else { return }
            self.player?.pause()
            self.player?.replaceCurrentItem(with: nil)
            self.playerView.player = nil
        }
        trimBar.onExportCompleted = { [weak self] res in
            guard let self else { return }
            self.currentResult = RecordingCompletedResult(
                fileURL: res.fileURL,
                duration: res.duration,
                fileSizeBytes: res.fileSizeBytes,
                pixelWidth: res.pixelWidth,
                pixelHeight: res.pixelHeight,
                stoppedUnexpectedly: self.currentResult.stoppedUnexpectedly,
                notice: nil
            )
            self.refreshInfoRow()
            let newItem = AVPlayerItem(asset: AVURLAsset(url: res.fileURL))
            newItem.audioTimePitchAlgorithm = .timeDomain
            let activePlayer = self.player ?? AVPlayer(playerItem: newItem)
            if self.player == nil {
                self.player = activePlayer
            } else {
                activePlayer.replaceCurrentItem(with: newItem)
            }
            self.playerView.player = activePlayer
            self.trimBarView?.reloadAsset(
                fileURL: res.fileURL,
                duration: res.duration,
                pixelWidth: res.pixelWidth,
                pixelHeight: res.pixelHeight,
                player: activePlayer
            )
            ToastHUD.show(res.didOverwriteOriginal ? "✓ 已保存剪辑并覆盖原文件" : "✓ 已另存为：\(res.fileURL.lastPathComponent)", duration: 2.6)
        }
        trimBar.onExportFailed = { [weak self] msg, needsReload in
            guard let self else { return }
            if needsReload {
                let restoreItem = AVPlayerItem(asset: AVURLAsset(url: self.currentResult.fileURL))
                restoreItem.audioTimePitchAlgorithm = .timeDomain
                let activePlayer = self.player ?? AVPlayer(playerItem: restoreItem)
                if self.player == nil {
                    self.player = activePlayer
                } else {
                    activePlayer.replaceCurrentItem(with: restoreItem)
                }
                self.playerView.player = activePlayer
                self.trimBarView?.rebindPlayer(activePlayer)
            }
            ToastHUD.show(msg, duration: 3.0)
        }
        host.addSubview(trimBar)
        self.trimBarView = trimBar

        // 文件名（点击即可行内重命名）+ 只读元数据
        fileNameButton.isBordered = false
        fileNameButton.setButtonType(.momentaryChange)
        fileNameButton.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        fileNameButton.contentTintColor = ToolboxGlassTheme.labelPrimary
        fileNameButton.alignment = .left
        fileNameButton.lineBreakMode = .byTruncatingMiddle
        fileNameButton.imagePosition = .imageTrailing
        fileNameButton.imageHugsTitle = true
        if let pencil = NSImage(systemSymbolName: "pencil", accessibilityDescription: "重命名")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 10, weight: .medium)) {
            pencil.isTemplate = true
            fileNameButton.image = pencil
        }
        fileNameButton.target = self
        fileNameButton.action = #selector(beginRenameTapped)
        fileNameButton.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        fileNameButton.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        fileNameButton.translatesAutoresizingMaskIntoConstraints = false
        fileNameButton.heightAnchor.constraint(equalToConstant: 20).isActive = true

        renameField.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        renameField.isEditable = true
        renameField.isSelectable = true
        renameField.isEnabled = true
        renameField.focusRingType = .default
        renameField.isBezeled = true
        renameField.bezelStyle = .roundedBezel
        renameField.drawsBackground = true
        renameField.isHidden = true
        renameField.delegate = self
        renameField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        renameField.translatesAutoresizingMaskIntoConstraints = false
        renameField.widthAnchor.constraint(greaterThanOrEqualToConstant: 140).isActive = true
        renameField.widthAnchor.constraint(lessThanOrEqualToConstant: 260).isActive = true
        renameField.heightAnchor.constraint(equalToConstant: 20).isActive = true

        renameExtLabel.font = NSFont.systemFont(ofSize: 11)
        renameExtLabel.textColor = ToolboxGlassTheme.labelSecondary
        renameExtLabel.isHidden = true
        renameExtLabel.setContentHuggingPriority(.required, for: .horizontal)
        renameExtLabel.translatesAutoresizingMaskIntoConstraints = false

        metaLabel.font = NSFont.systemFont(ofSize: 11)
        metaLabel.textColor = ToolboxGlassTheme.labelSecondary
        metaLabel.lineBreakMode = .byClipping
        metaLabel.setContentHuggingPriority(.required, for: .horizontal)
        metaLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        metaLabel.translatesAutoresizingMaskIntoConstraints = false

        let spacer = NSView()
        spacer.setContentHuggingPriority(.fittingSizeCompression, for: .horizontal)
        spacer.setContentCompressionResistancePriority(.fittingSizeCompression, for: .horizontal)

        let infoRow = NSStackView(views: [fileNameButton, renameField, renameExtLabel, metaLabel, spacer])
        infoRow.orientation = .horizontal
        infoRow.alignment = .centerY
        infoRow.spacing = 4
        infoRow.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(infoRow)
        self.infoRow = infoRow
        refreshInfoRow()

        var noticeView: NSTextField?
        if let notice = result.notice, !notice.isEmpty {
            let nl = NSTextField(labelWithString: notice)
            nl.font = NSFont.systemFont(ofSize: 10.5)
            nl.textColor = ToolboxGlassTheme.warningOrange
            nl.lineBreakMode = .byTruncatingTail
            nl.translatesAutoresizingMaskIntoConstraints = false
            host.addSubview(nl)
            noticeView = nl
        }

        let revealBtn = makeGlassBtn("在访达显示", variant: .clear, action: #selector(revealTapped))
        let gifBtn = makeGlassBtn("转为 GIF", variant: .groupItem, action: #selector(exportGIFTapped))
        let copyBtn = makeGlassBtn("拷贝文件", variant: .groupItem, action: #selector(copyTapped))
        let trashBtn = makeGlassBtn("移入废纸篓", variant: .groupItem, action: #selector(trashTapped))
        trashBtn.contentTintColor = ToolboxGlassTheme.dangerRed
        let actionGroup = ToolboxGlassButtonGroup(
            items: [gifBtn, copyBtn, trashBtn],
            spacing: 0,
            cornerRadius: 14,
            height: 28
        )
        actionGroup.translatesAutoresizingMaskIntoConstraints = false
        let closeBtn = makeGlassBtn("关闭", variant: .clear, action: #selector(closeTapped))

        let btnRow = NSStackView(views: [revealBtn, actionGroup, NSView(), closeBtn])
        btnRow.orientation = .horizontal
        btnRow.alignment = .centerY
        btnRow.spacing = 8
        btnRow.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(btnRow)

        var constraints: [NSLayoutConstraint] = [
            playerView.topAnchor.constraint(equalTo: host.topAnchor, constant: 34),
            playerView.leadingAnchor.constraint(equalTo: host.leadingAnchor, constant: 14),
            playerView.trailingAnchor.constraint(equalTo: host.trailingAnchor, constant: -14),
            playerView.bottomAnchor.constraint(equalTo: trimBar.topAnchor, constant: -8),

            trimBar.leadingAnchor.constraint(equalTo: host.leadingAnchor, constant: 14),
            trimBar.trailingAnchor.constraint(equalTo: host.trailingAnchor, constant: -14),

            infoRow.topAnchor.constraint(equalTo: trimBar.bottomAnchor, constant: 8),
            infoRow.leadingAnchor.constraint(equalTo: host.leadingAnchor, constant: 16),
            infoRow.trailingAnchor.constraint(equalTo: host.trailingAnchor, constant: -16),
            infoRow.heightAnchor.constraint(greaterThanOrEqualToConstant: 20),

            btnRow.leadingAnchor.constraint(equalTo: host.leadingAnchor, constant: 14),
            btnRow.trailingAnchor.constraint(equalTo: host.trailingAnchor, constant: -14),
            btnRow.bottomAnchor.constraint(equalTo: host.bottomAnchor, constant: -14),
            btnRow.heightAnchor.constraint(equalToConstant: 28),
        ]

        if let nl = noticeView {
            constraints.append(contentsOf: [
                infoRow.bottomAnchor.constraint(equalTo: nl.topAnchor, constant: -4),
                nl.leadingAnchor.constraint(equalTo: host.leadingAnchor, constant: 16),
                nl.trailingAnchor.constraint(equalTo: host.trailingAnchor, constant: -16),
                nl.bottomAnchor.constraint(equalTo: btnRow.topAnchor, constant: -10),
            ])
        } else {
            constraints.append(contentsOf: [
                infoRow.bottomAnchor.constraint(equalTo: btnRow.topAnchor, constant: -10),
            ])
        }
        NSLayoutConstraint.activate(constraints)

        self.contentView = root
        self.minSize = NSSize(width: 500, height: 420)
        self.center()
        self.delegate = self
        WindowBackingScale.apply(self, for: self.screen ?? NSScreen.main ?? NSScreen.screens.first)
    }

    private func makeGlassBtn(_ title: String, variant: ToolboxGlassButton.Variant, action: Selector) -> ToolboxGlassButton {
        let btn = ToolboxGlassButton(
            title: title,
            variant: variant,
            isPullEnabled: variant == .clear,
            target: self,
            action: action
        )
        btn.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        btn.contentInsets = NSEdgeInsets(top: 4, left: 11, bottom: 4, right: 11)
        btn.translatesAutoresizingMaskIntoConstraints = false
        if variant == .clear {
            btn.heightAnchor.constraint(equalToConstant: 28).isActive = true
            btn.widthAnchor.constraint(greaterThanOrEqualToConstant: 58).isActive = true
        }
        return btn
    }

    func present() {
        NSApp.activate(ignoringOtherApps: true)
        makeKeyAndOrderFront(nil)
        WindowBackingScale.apply(self, for: self.screen ?? NSScreen.main ?? NSScreen.screens.first)
        player?.play()
    }

    func tearDown() {
        trimBarView?.tearDown()
        trimBarView = nil
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        playerView.player = nil
        player = nil
        delegate = nil
        orderOut(nil)
        contentView = nil
        close()
    }

    @objc private func beginRenameTapped() {
        guard !isEditingFileName else { return }
        isEditingFileName = true
        renameOpenedAt = CFAbsoluteTimeGetCurrent()
        let url = currentResult.fileURL
        let ext = url.pathExtension
        let stem = url.deletingPathExtension().lastPathComponent
        renameField.stringValue = stem
        renameExtLabel.stringValue = ext.isEmpty ? "" : ".\(ext)"
        fileNameButton.layer?.backgroundColor = nil
        fileNameButton.isHidden = true
        renameField.isHidden = false
        renameExtLabel.isHidden = ext.isEmpty
        infoRow?.layoutSubtreeIfNeeded()
        contentView?.layoutSubtreeIfNeeded()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isEditingFileName else { return }
            self.makeKey()
            self.makeFirstResponder(self.renameField)
            self.renameField.currentEditor()?.selectAll(nil)
        }
        Logger.info("Preview rename started: \(url.lastPathComponent)", module: "ScreenRecord")
    }

    private func endRenameEditingUI() {
        isEditingFileName = false
        renameField.isHidden = true
        renameExtLabel.isHidden = true
        fileNameButton.isHidden = false
    }

    private func commitRename() {
        guard isEditingFileName, !isCommittingRename else { return }
        isCommittingRename = true
        defer { isCommittingRename = false }

        let oldURL = currentResult.fileURL
        let ext = oldURL.pathExtension
        let oldStem = oldURL.deletingPathExtension().lastPathComponent
        var rawStem = renameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)

        // 若用户顺手把扩展名也打进去了，自动去重避免出现 .mp4.mp4
        if !ext.isEmpty, rawStem.lowercased().hasSuffix(".\(ext.lowercased())") {
            rawStem = String(rawStem.dropLast(ext.count + 1)).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        endRenameEditingUI()
        makeFirstResponder(nil)

        guard !rawStem.isEmpty, rawStem != oldStem else { return }
        if rawStem.contains("/") || rawStem.contains(":") || rawStem.contains("\0") {
            ToastHUD.show("文件名不能包含 / 或 : 等特殊字符")
            return
        }

        let newFileName = ext.isEmpty ? rawStem : "\(rawStem).\(ext)"
        let dir = oldURL.deletingLastPathComponent()
        let newURL = dir.appendingPathComponent(newFileName)
        let fm = FileManager.default
        let isCaseOnlyRename = (oldURL.lastPathComponent.lowercased() == newFileName.lowercased())
        if !isCaseOnlyRename && fm.fileExists(atPath: newURL.path) {
            ToastHUD.show("已存在同名文件：\(newFileName)")
            return
        }

        let savedTime = player?.currentTime() ?? .zero
        let wasPlaying = (player?.rate ?? 0) > 0
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        playerView.player = nil

        do {
            if isCaseOnlyRename {
                let tmpURL = dir.appendingPathComponent(".rename-tmp-\(UUID().uuidString).\(ext)")
                try fm.moveItem(at: oldURL, to: tmpURL)
                do {
                    try fm.moveItem(at: tmpURL, to: newURL)
                } catch {
                    try? fm.moveItem(at: tmpURL, to: oldURL)
                    throw error
                }
            } else {
                try fm.moveItem(at: oldURL, to: newURL)
            }

            currentResult = RecordingCompletedResult(
                fileURL: newURL,
                duration: currentResult.duration,
                fileSizeBytes: currentResult.fileSizeBytes,
                pixelWidth: currentResult.pixelWidth,
                pixelHeight: currentResult.pixelHeight,
                stoppedUnexpectedly: currentResult.stoppedUnexpectedly,
                notice: currentResult.notice
            )
            refreshInfoRow()
            trimBarView?.updateFileURL(newURL)

            let reboundItem = AVPlayerItem(asset: AVURLAsset(url: newURL))
            reboundItem.audioTimePitchAlgorithm = .timeDomain
            let activePlayer = player ?? AVPlayer(playerItem: reboundItem)
            if player == nil {
                player = activePlayer
            } else {
                activePlayer.replaceCurrentItem(with: reboundItem)
            }
            playerView.player = activePlayer
            if savedTime.isValid && savedTime.isNumeric && CMTimeGetSeconds(savedTime) > 0.05 {
                activePlayer.seek(to: savedTime, toleranceBefore: .zero, toleranceAfter: .zero)
            }
            if wasPlaying {
                activePlayer.play()
            }
            ToastHUD.show("✓ 已重命名：\(newFileName)", duration: 2.0)
        } catch {
            let restoreItem = AVPlayerItem(asset: AVURLAsset(url: oldURL))
            restoreItem.audioTimePitchAlgorithm = .timeDomain
            let activePlayer = player ?? AVPlayer(playerItem: restoreItem)
            if player == nil {
                player = activePlayer
            } else {
                activePlayer.replaceCurrentItem(with: restoreItem)
            }
            playerView.player = activePlayer
            ToastHUD.show("重命名失败：\(error.localizedDescription)", duration: 2.8)
        }
    }

    @objc private func revealTapped() {
        NSWorkspace.shared.activateFileViewerSelecting([currentResult.fileURL])
    }

    @objc private func exportGIFTapped() {
        let url = currentResult.fileURL
        ToastHUD.show("正在转为 GIF 动图，请稍候…", duration: 30.0)
        Task.detached(priority: .utility) {
            do {
                let gifURL = try await ScreenRecordingGIFExporter.exportGIF(from: url)
                await MainActor.run {
                    ToastHUD.show("✓ GIF 已导出：\(gifURL.lastPathComponent)", duration: 3.0)
                    NSWorkspace.shared.activateFileViewerSelecting([gifURL])
                }
            } catch {
                await MainActor.run {
                    ToastHUD.show("GIF 导出失败：\(error.localizedDescription)", duration: 3.2)
                }
            }
        }
    }

    @objc private func copyTapped() {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects([currentResult.fileURL as NSURL])
        ToastHUD.show("✓ 已拷贝录屏文件")
    }

    @objc private func trashTapped() {
        do {
            try FileManager.default.trashItem(at: currentResult.fileURL, resultingItemURL: nil)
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

extension ScreenRecordingPreviewPanel: NSWindowDelegate, NSTextFieldDelegate {
    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            commitRename()
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            isCommittingRename = true
            endRenameEditingUI()
            makeFirstResponder(nil)
            isCommittingRename = false
            return true
        }
        return false
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard let field = obj.object as? NSTextField, field === renameField else { return }
        // 避免刚进入编辑态完成布局的首帧触发虚假失焦立刻关回按钮态
        if CFAbsoluteTimeGetCurrent() - renameOpenedAt < 0.15 { return }
        commitRename()
    }

    func windowDidChangeScreen(_ notification: Notification) {
        WindowBackingScale.apply(self, for: self.screen)
    }

    func windowWillClose(_ notification: Notification) {
        trimBarView?.tearDown()
        trimBarView = nil
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        playerView.player = nil
        player = nil
        contentView = nil
        onClose?()
    }
}
