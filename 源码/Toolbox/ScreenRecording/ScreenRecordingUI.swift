// Copyright 2026 Toolbox. All rights reserved.
//
// ScreenRecordingUI.swift
// 录屏会话期 UI 组件集合（统一工具箱 BlurView + GlassCard + GlassToggle 深色毛玻璃风格）：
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
        ZStack {
            BlurView()
                .ignoresSafeArea()

            VStack(spacing: 0) {
                headerBar
                contentBody
                Divider().background(Color.white.opacity(0.08))
                footerBar
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            displays = ScreenRecordingService.fetchDisplays()
            refreshMicAuthStatus()
            installConfirmKeyHook()
            onStepResize(NSSize(width: 520, height: 326))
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
                onStepResize(NSSize(width: 520, height: 326))
            case .displays:
                windowThumbs.removeAll()
                appIcons.removeAll()
                selectedWindowID = nil
                onStepResize(NSSize(width: 620, height: 460))
                loadDisplaysAndThumbs()
            case .windows:
                displayThumbs.removeAll()
                selectedDisplayID = nil
                onStepResize(NSSize(width: 720, height: 580))
                loadWindowsAndThumbs()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                    isSearchFocused = true
                }
            }
        }
        .onChange(of: selectedDisplayID) { _, _ in installConfirmKeyHook() }
        .onChange(of: selectedWindowID) { _, _ in installConfirmKeyHook() }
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
                    .foregroundColor(.white.opacity(0.85))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(Color.white.opacity(0.10)))
                }
                .buttonStyle(.plain)
            }

            Text(headerTitle)
                .font(.system(size: 16, weight: .semibold))
                .foregroundColor(.white.opacity(0.94))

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
                        .foregroundColor(.white.opacity(0.8))
                        .frame(width: 26, height: 26)
                        .background(Circle().fill(Color.white.opacity(0.09)))
                }
                .buttonStyle(.plain)
                .help("刷新列表")
            }

            Button(action: onOpenSettings) {
                HStack(spacing: 4) {
                    Image(systemName: "slider.horizontal.3")
                    Text("设置")
                }
                .font(.system(size: 11.5, weight: .medium))
                .foregroundColor(.white.opacity(0.88))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule().fill(Color.white.opacity(0.10)))
            }
            .buttonStyle(.plain)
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
        VStack(spacing: 12) {
            HStack(spacing: 10) {
                modeCard(
                    title: "录制全屏",
                    subtitle: displays.count > 1 ? "共 \(displays.count) 块显示器可选" : "选择显示器全屏录制",
                    symbol: "display",
                    tint: Color(red: 0.4, green: 0.8, blue: 1.0)
                ) {
                    nav.step = .displays
                }

                modeCard(
                    title: "录制区域",
                    subtitle: "拖拽框选指定区域",
                    symbol: "viewfinder.rectangular",
                    tint: Color(red: 0.36, green: 0.88, blue: 0.72)
                ) {
                    onSelectRegion()
                }

                modeCard(
                    title: "录制窗口",
                    subtitle: "选定单窗隔离录制",
                    symbol: "macwindow",
                    tint: Color(red: 0.75, green: 0.45, blue: 1.0)
                ) {
                    nav.step = .windows
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 6)
            .padding(.bottom, 12)

            GlassCard {
                HStack(spacing: 8) {
                    HStack(spacing: 5) {
                        Image(systemName: settingsService.screenRecordSystemAudio ? "speaker.wave.2.fill" : "speaker.slash")
                            .font(.system(size: 11.5))
                            .foregroundColor(settingsService.screenRecordSystemAudio ? Color(red: 0.4, green: 0.8, blue: 1.0) : .white.opacity(0.4))
                        Text("系统音")
                            .font(.system(size: 11.5))
                            .foregroundColor(.white.opacity(0.9))
                        GlassToggle(isOn: $settingsService.screenRecordSystemAudio)
                    }

                    Spacer(minLength: 4)

                    HStack(spacing: 5) {
                        let micActive = settingsService.screenRecordMicrophone && !micAuthDenied
                        Image(systemName: micActive ? "mic.fill" : "mic.slash")
                            .font(.system(size: 11.5))
                            .foregroundColor(micActive ? Color(red: 0.4, green: 0.8, blue: 1.0) : (micAuthDenied && settingsService.screenRecordMicrophone ? Color.orange : .white.opacity(0.4)))
                        Text("麦克风")
                            .font(.system(size: 11.5))
                            .foregroundColor(.white.opacity(0.9))
                        if micAuthDenied {
                            Button("未授权") {
                                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                                    NSWorkspace.shared.open(url)
                                }
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundColor(Color(red: 1.0, green: 0.78, blue: 0.30))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Color.orange.opacity(0.18)))
                            .help("点击打开系统设置授予麦克风权限")
                        } else {
                            GlassToggle(isOn: $settingsService.screenRecordMicrophone)
                        }
                    }

                    Spacer(minLength: 4)

                    HStack(spacing: 5) {
                        Image(systemName: "cursorarrow")
                            .font(.system(size: 11.5))
                            .foregroundColor(settingsService.screenRecordShowsCursor ? Color(red: 0.4, green: 0.8, blue: 1.0) : .white.opacity(0.4))
                        Text("光标")
                            .font(.system(size: 11.5))
                            .foregroundColor(.white.opacity(0.9))
                        GlassToggle(isOn: $settingsService.screenRecordShowsCursor)
                    }

                    Spacer(minLength: 4)

                    Button {
                        let next = settingsService.screenRecordCountdown == 0 ? 3 : (settingsService.screenRecordCountdown == 3 ? 5 : 0)
                        settingsService.screenRecordCountdown = next
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "timer")
                                .font(.system(size: 10.5))
                            Text(settingsService.screenRecordCountdown == 0 ? "无倒数" : "\(settingsService.screenRecordCountdown)s")
                                .font(.system(size: 11, weight: .medium))
                        }
                        .foregroundColor(.white.opacity(0.88))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(Color.white.opacity(0.10)))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 14)
        }
    }

    private func modeCard(title: String, subtitle: String, symbol: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            GlassCard {
                VStack(spacing: 10) {
                    Image(systemName: symbol)
                        .font(.system(size: 24, weight: .medium))
                        .foregroundColor(tint)
                        .frame(width: 48, height: 48)
                        .background(RoundedRectangle(cornerRadius: 12).fill(tint.opacity(0.14)))
                    VStack(spacing: 3) {
                        Text(title)
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundColor(.white)
                        Text(subtitle)
                            .font(.system(size: 10.5))
                            .foregroundColor(.white.opacity(0.55))
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 18)
                .padding(.horizontal, 8)
            }
        }
        .buttonStyle(.plain)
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
                            GlassCard {
                                VStack(alignment: .leading, spacing: 8) {
                                    ZStack {
                                        RoundedRectangle(cornerRadius: 9)
                                            .fill(Color.black.opacity(0.35))
                                            .frame(height: 128)
                                        if let img = displayThumbs[info.id] {
                                            Image(nsImage: img)
                                                .resizable()
                                                .aspectRatio(contentMode: .fit)
                                                .frame(height: 124)
                                                .clipShape(RoundedRectangle(cornerRadius: 7))
                                        } else {
                                            Image(systemName: "display")
                                                .font(.system(size: 32))
                                                .foregroundColor(.white.opacity(0.35))
                                        }
                                        VStack {
                                            HStack {
                                                Text(info.isMain ? "主屏" : "外接屏")
                                                    .font(.system(size: 10, weight: .semibold))
                                                    .foregroundColor(.white)
                                                    .padding(.horizontal, 7)
                                                    .padding(.vertical, 3)
                                                    .background(Capsule().fill(info.isMain ? Color(red: 0.16, green: 0.56, blue: 1.0).opacity(0.9) : Color.black.opacity(0.6)))
                                                Spacer()
                                                if isSelected {
                                                    Image(systemName: "checkmark.circle.fill")
                                                        .font(.system(size: 18))
                                                        .foregroundColor(Color(red: 0.35, green: 0.78, blue: 1.0))
                                                        .background(Circle().fill(Color.black.opacity(0.6)))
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
                                                .foregroundColor(.white)
                                                .lineLimit(1)
                                            Text("\(info.pixelWidth)×\(info.pixelHeight) · \(Int(info.scaleFactor))x")
                                                .font(.system(size: 10.5))
                                                .foregroundColor(.white.opacity(0.55))
                                        }
                                        Spacer()
                                        if isSelected {
                                            Text("已选中")
                                                .font(.system(size: 10.5, weight: .semibold))
                                                .foregroundColor(Color(red: 0.4, green: 0.82, blue: 1.0))
                                        }
                                    }
                                }
                                .padding(10)
                            }
                            .overlay(
                                RoundedRectangle(cornerRadius: 14)
                                    .stroke(isSelected ? Color(red: 0.35, green: 0.78, blue: 1.0) : Color.clear, lineWidth: 2)
                            )
                        }
                        .buttonStyle(.plain)
                        .simultaneousGesture(TapGesture(count: 2).onEnded {
                            selectedDisplayID = info.id
                            onSelectDisplay(info)
                        })
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            }

            HStack {
                Text(selectedDisplay.map { "已选择：\($0.name)（\($0.pixelWidth)×\($0.pixelHeight)）· 双击或按回车直接开始" } ?? "请先点击选择一块要录制的显示器")
                    .font(.system(size: 11.5))
                    .foregroundColor(.white.opacity(selectedDisplay == nil ? 0.5 : 0.88))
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
                    .foregroundColor(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 7)
                    .background(Capsule().fill(selectedDisplay == nil ? Color.white.opacity(0.14) : Color(red: 0.94, green: 0.27, blue: 0.27)))
                }
                .buttonStyle(.plain)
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
                        .foregroundColor(.white.opacity(0.45))
                    TextField("搜索应用或窗口标题…", text: $searchText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12))
                        .foregroundColor(.white)
                        .focused($isSearchFocused)
                    if !searchText.isEmpty {
                        Button {
                            searchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 12))
                                .foregroundColor(.white.opacity(0.45))
                        }
                        .buttonStyle(.plain)
                        .help("清空搜索")
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.black.opacity(0.35)))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.white.opacity(0.1), lineWidth: 0.5))
            }
            .padding(.horizontal, 16)

            if isLoadingWindows && windows.isEmpty {
                Spacer()
                ProgressView()
                    .controlSize(.small)
                Text("正在获取窗口列表…")
                    .font(.system(size: 11))
                    .foregroundColor(.white.opacity(0.55))
                Spacer()
            } else if filteredWindows.isEmpty {
                Spacer()
                Text(searchText.isEmpty ? "未找到可录制的窗口" : "没有匹配「\(searchText)」的窗口")
                    .font(.system(size: 12))
                    .foregroundColor(.white.opacity(0.5))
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
                            .buttonStyle(.plain)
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

            HStack {
                Text(selectedWindow.map { "已选择：\($0.appName)\($0.title.isEmpty ? "" : " · \($0.title)") · 双击或按回车开始" } ?? "请先点击选择一个窗口（单窗隔离：覆盖其他窗口也录不到）")
                    .font(.system(size: 11))
                    .foregroundColor(.white.opacity(selectedWindow == nil ? 0.5 : 0.88))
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
                    .foregroundColor(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 7)
                    .background(Capsule().fill(selectedWindow == nil ? Color.white.opacity(0.14) : Color(red: 0.94, green: 0.27, blue: 0.27)))
                }
                .buttonStyle(.plain)
                .disabled(selectedWindow == nil)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 10)
        }
    }

    private func windowCard(_ cand: RecordingWindowCandidate, isSelected: Bool) -> some View {
        let dims = ScreenRecordingPolicy.pixelDimensions(
            pointSize: cand.globalRect.size,
            scaleFactor: cand.scaleFactor,
            maxLongEdge: ScreenRecordingPolicy.recommendedMaxLongEdge(isHEVC: true)
        )
        return GlassCard {
            VStack(alignment: .leading, spacing: 6) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color.black.opacity(0.38))
                        .frame(height: 110)
                    if let thumb = windowThumbs[cand.windowID] {
                        Image(nsImage: thumb)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(height: 106)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                    } else {
                        Image(systemName: "macwindow")
                            .font(.system(size: 26))
                            .foregroundColor(.white.opacity(0.28))
                    }
                    VStack {
                        HStack {
                            if isSelected {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.system(size: 17))
                                    .foregroundColor(Color(red: 0.35, green: 0.78, blue: 1.0))
                                    .background(Circle().fill(Color.black.opacity(0.6)))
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
                            .foregroundColor(.white.opacity(0.6))
                            .frame(width: 18, height: 18)
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        Text(cand.appName)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundColor(.white)
                            .lineLimit(1)
                        Text(ScreenRecordingPolicy.windowSubtitle(title: cand.title, width: dims.width, height: dims.height))
                            .font(.system(size: 10))
                            .foregroundColor(.white.opacity(0.55))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer()
                }
            }
            .padding(8)
        }
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(isSelected ? Color(red: 0.35, green: 0.78, blue: 1.0) : Color.clear, lineWidth: 2)
        )
    }

    // MARK: 底栏

    private var footerBar: some View {
        let codecName = (RecordingCodec(rawValue: settingsService.screenRecordCodec) ?? .hevc).shortName
        let containerName = (RecordingContainer(rawValue: settingsService.screenRecordContainer) ?? .mp4).displayName
        let stopHint = settingsService.screenRecordStopHotkey.displayFull
        let pauseHint = settingsService.screenRecordPauseHotkey.displayFull
        return HStack(spacing: 8) {
            Text("\(codecName) · \(settingsService.screenRecordFPS)fps · \(containerName) · \(displayOutputPath)")
                .font(.system(size: 10.5))
                .foregroundColor(.white.opacity(0.5))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            Text("\(stopHint) 结束 · \(pauseHint) 暂停 · Esc \(nav.step == .modes ? "关闭" : "返回")")
                .font(.system(size: 10))
                .foregroundColor(.white.opacity(0.42))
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
        let initialSize = NSSize(width: 520, height: 326)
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
        self.appearance = NSAppearance(named: .darkAqua)
        self.backgroundColor = NSColor(white: 0.1, alpha: 0.92)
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
    }

    func present() {
        NSApp.activate(ignoringOtherApps: true)
        makeKeyAndOrderFront(nil)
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
            panel.makeKeyAndOrderFront(nil)
            panels.append(panel)
            views.append(view)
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
            p.contentView = nil
            p.close()
        }
        panels.removeAll()
        views.removeAll()
    }
}

private final class RegionPickerCanvasView: NSView {
    private let screen: NSScreen
    var onBeginDrag: (() -> Void)?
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

        NSGraphicsContext.saveGraphicsState()
        NSColor.clear.setFill()
        sel.fill(using: .copy)
        NSGraphicsContext.restoreGraphicsState()

        let path = NSBezierPath(rect: sel.insetBy(dx: -1, dy: -1))
        path.lineWidth = 2.0
        NSColor(srgbRed: 1.0, green: 0.34, blue: 0.32, alpha: 0.95).setStroke()
        path.stroke()

        let dims = ScreenRecordingPolicy.pixelDimensions(
            pointSize: sel.size,
            scaleFactor: screen.backingScaleFactor,
            maxLongEdge: ScreenRecordingPolicy.recommendedMaxLongEdge(isHEVC: true)
        )
        drawSizeBadge("\(dims.width) × \(dims.height)", above: sel)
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

    private func safeLocalFrame() -> CGRect {
        let vf = screen.visibleFrame
        let sf = screen.frame
        let x = vf.minX - sf.minX
        let y = vf.minY - sf.minY
        return CGRect(x: x, y: y, width: vf.width, height: vf.height)
    }

    private func drawSizeBadge(_ text: String, above sel: CGRect) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold),
            .foregroundColor: NSColor.white,
        ]
        let size = (text as NSString).size(withAttributes: attrs)
        let badgeSize = CGSize(width: size.width + 16, height: size.height + 8)
        let origin = ScreenRecordingPolicy.regionSizeBadgeOrigin(
            selection: sel,
            badgeSize: badgeSize,
            safeFrame: safeLocalFrame()
        )
        let pill = NSRect(origin: origin, size: badgeSize)
        NSColor(srgbRed: 0.08, green: 0.08, blue: 0.11, alpha: 0.85).setFill()
        NSBezierPath(roundedRect: pill, xRadius: 6, yRadius: 6).fill()
        (text as NSString).draw(at: CGPoint(x: pill.minX + 8, y: pill.minY + 4), withAttributes: attrs)
    }

    override func mouseDown(with event: NSEvent) {
        onBeginDrag?()
        hideActionBar()
        let p = convert(event.locationInWindow, from: nil)
        dragStart = p
        selectionRect = CGRect(origin: p, size: .zero)
        needsDisplay = true
    }

    func clearSelection() {
        guard selectionRect != nil || actionBar != nil else { return }
        hideActionBar()
        dragStart = nil
        selectionRect = nil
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
        let startBtn = makeActionButton("开始录制", color: NSColor(srgbRed: 0.94, green: 0.27, blue: 0.27, alpha: 1.0), action: #selector(confirmTapped))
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
        let origin = ScreenRecordingPolicy.regionActionBarOrigin(
            selection: sel,
            barSize: fit,
            safeFrame: safeLocalFrame()
        )
        stack.frame = NSRect(origin: origin, size: fit)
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

        let box = NSView(frame: NSRect(origin: .zero, size: size))
        box.wantsLayer = true
        box.layer?.backgroundColor = NSColor(white: 0.08, alpha: 0.86).cgColor
        box.layer?.cornerRadius = 28
        box.layer?.borderWidth = 0.8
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

        let root = CornerCardHostView(frame: NSRect(origin: .zero, size: size))
        root.material = .hudWindow
        root.blendingMode = .behindWindow
        root.state = .active
        root.wantsLayer = true
        root.layer?.cornerRadius = 14
        root.layer?.masksToBounds = true
        root.layer?.borderWidth = 0.6
        root.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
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
        thumbBox.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.45).cgColor
        thumbBox.layer?.cornerRadius = 9
        thumbBox.layer?.masksToBounds = true
        thumbBox.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(thumbBox)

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
        titleLabel.textColor = .white
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(titleLabel)

        let metaText = "\(result.pixelWidth)×\(result.pixelHeight) · \(ScreenRecordingPolicy.formatFileSize(result.fileSizeBytes))"
        statusHintLabel.stringValue = metaText
        statusHintLabel.font = NSFont.systemFont(ofSize: 10)
        statusHintLabel.textColor = NSColor.white.withAlphaComponent(0.70)
        statusHintLabel.lineBreakMode = .byTruncatingTail
        statusHintLabel.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(statusHintLabel)

        let actionHintLabel = NSTextField(labelWithString: "单击预览 · 右键更多")
        actionHintLabel.font = NSFont.systemFont(ofSize: 9.5)
        actionHintLabel.textColor = NSColor.white.withAlphaComponent(0.46)
        actionHintLabel.lineBreakMode = .byTruncatingTail
        actionHintLabel.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(actionHintLabel)

        var noticeLabel: NSTextField?
        if let notice = result.notice, !notice.isEmpty {
            let nl = NSTextField(labelWithString: notice)
            nl.font = NSFont.systemFont(ofSize: 9.5, weight: .medium)
            nl.textColor = NSColor(srgbRed: 1.0, green: 0.78, blue: 0.30, alpha: 0.96)
            nl.lineBreakMode = .byTruncatingTail
            nl.toolTip = notice
            nl.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(nl)
            noticeLabel = nl
        }

        var constraints: [NSLayoutConstraint] = [
            thumbBox.topAnchor.constraint(equalTo: root.topAnchor, constant: 8),
            thumbBox.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 8),
            thumbBox.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -8),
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
            titleLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            titleLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10),

            statusHintLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 2),
            statusHintLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            statusHintLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10),

            actionHintLabel.topAnchor.constraint(equalTo: statusHintLabel.bottomAnchor, constant: 1),
            actionHintLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            actionHintLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10),
        ]
        if let nl = noticeLabel {
            constraints.append(contentsOf: [
                nl.topAnchor.constraint(equalTo: actionHintLabel.bottomAnchor, constant: 2),
                nl.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
                nl.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10),
            ])
        }
        NSLayoutConstraint.activate(constraints)

        self.contentView = root
        self.setFrame(NSRect(origin: origin, size: size), display: true)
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

private final class CornerCardHostView: NSVisualEffectView {
    var onHoverChanged: ((Bool) -> Void)?
    var onLeftClick: (() -> Void)?
    var onRightClick: ((NSEvent, NSView) -> Void)?
    private var tracking: NSTrackingArea?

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

// MARK: - 6. 录制完成轻量预览浮窗（统一工具箱深色毛玻璃 + 静音提醒 + 转 GIF）

@MainActor
final class ScreenRecordingPreviewPanel: NSPanel {

    private var player: AVPlayer?
    private let playerView = AVPlayerView()
    private let result: RecordingCompletedResult
    var onClose: (() -> Void)?

    init(result: RecordingCompletedResult) {
        self.result = result
        let hasNotice = (result.notice?.isEmpty == false)
        let size = NSSize(width: 480, height: hasNotice ? 368 : 340)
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
        self.appearance = NSAppearance(named: .darkAqua)
        self.backgroundColor = NSColor(white: 0.1, alpha: 0.96)
        self.isReleasedWhenClosed = false
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let root = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
        root.material = .hudWindow
        root.blendingMode = .behindWindow
        root.state = .active

        let avPlayer = AVPlayer(url: result.fileURL)
        self.player = avPlayer
        playerView.player = avPlayer
        playerView.controlsStyle = .inline
        playerView.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(playerView)

        let infoText = "\(result.fileURL.lastPathComponent)  ·  \(ScreenRecordingPolicy.formatDuration(result.duration))  ·  \(result.pixelWidth)×\(result.pixelHeight)  ·  \(ScreenRecordingPolicy.formatFileSize(result.fileSizeBytes))"
        let infoLabel = NSTextField(labelWithString: infoText)
        infoLabel.font = NSFont.systemFont(ofSize: 11)
        infoLabel.textColor = NSColor.white.withAlphaComponent(0.75)
        infoLabel.lineBreakMode = .byTruncatingMiddle
        infoLabel.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(infoLabel)

        var noticeView: NSTextField?
        if let notice = result.notice, !notice.isEmpty {
            let nl = NSTextField(labelWithString: notice)
            nl.font = NSFont.systemFont(ofSize: 10.5)
            nl.textColor = NSColor(srgbRed: 1.0, green: 0.78, blue: 0.32, alpha: 0.95)
            nl.lineBreakMode = .byTruncatingTail
            nl.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(nl)
            noticeView = nl
        }

        let revealBtn = makeBtn("在访达显示", primary: true, action: #selector(revealTapped))
        let gifBtn = makeBtn("转为 GIF", primary: false, action: #selector(exportGIFTapped))
        let copyBtn = makeBtn("拷贝文件", primary: false, action: #selector(copyTapped))
        let trashBtn = makeBtn("移入废纸篓", primary: false, action: #selector(trashTapped))
        let closeBtn = makeBtn("关闭", primary: false, action: #selector(closeTapped))

        let btnRow = NSStackView(views: [revealBtn, gifBtn, copyBtn, trashBtn, NSView(), closeBtn])
        btnRow.orientation = .horizontal
        btnRow.spacing = 8
        btnRow.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(btnRow)

        var constraints: [NSLayoutConstraint] = [
            playerView.topAnchor.constraint(equalTo: root.topAnchor, constant: 34),
            playerView.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            playerView.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),

            infoLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            infoLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),

            btnRow.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            btnRow.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            btnRow.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -14),
            btnRow.heightAnchor.constraint(equalToConstant: 28),
        ]

        if let nl = noticeView {
            constraints.append(contentsOf: [
                playerView.bottomAnchor.constraint(equalTo: infoLabel.topAnchor, constant: -10),
                infoLabel.bottomAnchor.constraint(equalTo: nl.topAnchor, constant: -4),
                nl.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
                nl.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
                nl.bottomAnchor.constraint(equalTo: btnRow.topAnchor, constant: -10),
            ])
        } else {
            constraints.append(contentsOf: [
                playerView.bottomAnchor.constraint(equalTo: infoLabel.topAnchor, constant: -10),
                infoLabel.bottomAnchor.constraint(equalTo: btnRow.topAnchor, constant: -10),
            ])
        }
        NSLayoutConstraint.activate(constraints)

        self.contentView = root
        self.minSize = NSSize(width: 400, height: 280)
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
        btn.layer?.cornerRadius = 13
        btn.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        btn.contentTintColor = .white
        btn.translatesAutoresizingMaskIntoConstraints = false
        btn.heightAnchor.constraint(equalToConstant: 26).isActive = true
        btn.widthAnchor.constraint(greaterThanOrEqualToConstant: 64).isActive = true
        return btn
    }

    func present() {
        NSApp.activate(ignoringOtherApps: true)
        makeKeyAndOrderFront(nil)
        player?.play()
    }

    func tearDown() {
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        playerView.player = nil
        player = nil
        delegate = nil
        orderOut(nil)
        contentView = nil
        close()
    }

    @objc private func revealTapped() {
        NSWorkspace.shared.activateFileViewerSelecting([result.fileURL])
    }

    @objc private func exportGIFTapped() {
        let url = result.fileURL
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
        player?.replaceCurrentItem(with: nil)
        playerView.player = nil
        player = nil
        contentView = nil
        onClose?()
    }
}
