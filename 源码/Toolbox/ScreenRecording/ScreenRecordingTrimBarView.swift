// Copyright 2026 Toolbox. All rights reserved.
//
// ScreenRecordingTrimBarView.swift
// 预览窗底部极简剪辑与变速条（深空玻璃质感，协调 ScreenRecordingPreviewPanel）。
// 功能：
// - 异步缩略图胶片轨道（AVAssetImageGenerator，6-10 张，maximumSize 160x88，容差 0.3s）；
// - 左右双端裁剪手柄 + 实时高亮选区 + 播放头拖动（拖动节流 seek，松手精确 seek）；
// - 播放/暂停按钮、当前/选区/预计输出时长显示；
// - 倍速切换（1x / 1.25x / 1.5x / 2x / 3x / 4x），>2x 默认静音（允许手动取消）；
// - 保存方式切换（默认「覆盖原文件」，可选「另存为新文件」）、应用导出与取消；
// - 仅用 player.addPeriodicTimeObserver(0.05s)，无额外常驻 Timer，关闭即彻底释放。

import AppKit
import AVFoundation
import CoreMedia

@MainActor
final class ScreenRecordingTrimBarView: NSView {

    // MARK: - 对外契约回调（对齐看板 #10 §2A）

    /// 覆盖原文件前（导出校验通过、即将调 replaceItemAt 前）回调：
    /// 宿主必须立即暂停并置空 AVPlayerItem 解除文件句柄占用
    var onPrepareForOverwrite: (() -> Void)?
    /// 导出并落盘成功后回调（覆盖原文件或另存新文件均触发）
    var onExportCompleted: ((RecordingEditExportResult) -> Void)?
    /// 若在 onPrepareForOverwrite 之后替换失败，回调恢复原文件播放态并提示中文错误
    var onExportFailed: ((_ message: String, _ needsReloadOriginal: Bool) -> Void)?

    // MARK: - 状态

    private var fileURL: URL
    private var duration: TimeInterval
    private var pixelWidth: Int
    private var pixelHeight: Int
    private weak var player: AVPlayer?

    private var trimStart: TimeInterval = 0
    private var trimEnd: TimeInterval = 0
    private var segments: [RecordingTimelineSegment] = []
    private var selectedSegmentID: Int?
    private var nextSegmentID: Int = 2
    private var selectedSpeed: RecordingPlaybackSpeed = .x1
    private var isMuted: Bool = false
    private var muteWasAutoEnabled: Bool = false
    private var saveMode: RecordingTrimSaveMode = .overwriteOriginal
    private var currentPlaybackTime: TimeInterval = 0
    private var isExporting: Bool = false
    private var isTornDown: Bool = false

    private var timeObserverToken: Any?
    private weak var timeObserverOwner: AVPlayer?

    private let editor = ScreenRecordingVideoEditor()
    private var exportTask: Task<Void, Never>?
    private var thumbnailTask: Task<Void, Never>?
    private var activeImageGenerator: AVAssetImageGenerator?
    private var activeThumbAsset: AVURLAsset?
    private var thumbnailGenerationID: UInt64 = 0

    // seek 节流与防重入锁
    private var lastSeekTimestamp: CFAbsoluteTime = 0
    private var isSeeking: Bool = false
    private var seekGeneration: UInt64 = 0
    private var lastExactSeekTarget: TimeInterval?

    // MARK: - UI 控件

    private let playPauseButton = ToolboxGlassButton(variant: .clear)
    private let currentTimeLabel = NonDraggableTextField(labelWithString: "00:00.0 / 00:00.0")
    private let splitButton = ToolboxGlassButton(variant: .groupItem)
    private let deleteSegmentButton = ToolboxGlassButton(variant: .groupItem)
    private let resetButton = ToolboxGlassButton(variant: .groupItem)
    private lazy var editActionGroup = ToolboxGlassButtonGroup(
        items: [splitButton, deleteSegmentButton, resetButton],
        spacing: 0,
        cornerRadius: 12,
        height: 24
    )
    private let selectionInfoLabel = NonDraggableTextField(labelWithString: "")

    private let timelineView = TrimTimelineTrackView()

    private let speedControl = ToolboxGlassSegmentedControl(
        titles: RecordingPlaybackSpeed.allCases.map(\.label),
        selectedIndex: 0,
        height: 24
    )
    private let muteButton = ToolboxGlassButton(variant: .clear)
    private let saveModePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let saveModeContainer = NonDraggableView()
    private let applyButton = ToolboxGlassButton(variant: .tinted(ToolboxGlassTheme.accentBlue))
    private let exportStatusLabel = NonDraggableTextField(labelWithString: "正在导出处理…")
    private let cancelExportButton = ToolboxGlassButton(variant: .clear)
    private let progressBar = NonDraggableProgressIndicator()
    private let progressLabel = NonDraggableTextField(labelWithString: "0%")
    private var hasLoadedThumbnails: Bool = false

    // 自适应液态玻璃语义色（随系统明暗自动切换）
    private var accentBlue: NSColor { ToolboxGlassTheme.accentBlue }
    private var dangerRed: NSColor { ToolboxGlassTheme.dangerRed }
    private var restoreGreen: NSColor { ToolboxGlassTheme.switchGreen }
    private var warningAmber: NSColor { ToolboxGlassTheme.warningOrange }

    // 彻底禁止在剪辑条任何区域拖动带动预览窗口移动
    override var mouseDownCanMoveWindow: Bool { false }

    override func mouseDown(with event: NSEvent) {
        // 兜底消费点击事件，不向父视图或窗口冒泡触发 background 拖窗
    }

    override func mouseDragged(with event: NSEvent) {
        // 兜底消费拖动事件
    }

    // MARK: - 初始化与生命周期

    init(
        fileURL: URL,
        duration: TimeInterval,
        pixelWidth: Int,
        pixelHeight: Int,
        player: AVPlayer
    ) {
        self.fileURL = fileURL
        self.duration = max(0, duration.isFinite ? duration : 0)
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.player = player
        self.trimStart = 0
        self.trimEnd = self.duration
        self.segments = ScreenRecordingEditPolicy.initialSegments(duration: self.duration)
        self.nextSegmentID = (self.segments.map(\.id).max() ?? 0) + 1
        self.selectedSegmentID = nil
        super.init(frame: .zero)

        self.translatesAutoresizingMaskIntoConstraints = false
        self.wantsLayer = true
        self.layer?.cornerRadius = 14
        self.layer?.borderWidth = 0.75
        applyAdaptiveWellStyle()

        buildLayout()
        configurePlayer(player)
        refreshAllUI()
        startThumbnailGeneration()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAdaptiveWellStyle()
        refreshAllUI()
        timelineView.needsDisplay = true
    }

    private func applyAdaptiveWellStyle() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.layer?.backgroundColor = ToolboxGlassTheme.plainWellFill.cgColor
            self.layer?.borderColor = ToolboxGlassTheme.subtleDivider.cgColor
            self.saveModeContainer.layer?.backgroundColor = ToolboxGlassTheme.clearControlBottom.cgColor
            self.saveModeContainer.layer?.borderColor = ToolboxGlassTheme.clearControlBorder.cgColor
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        return nil
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: 118)
    }

    /// 供预览窗重命名后原地更新文件路径（保留当前已选片段与倍速，无需重载缩略图）
    func updateFileURL(_ newURL: URL) {
        self.fileURL = newURL
    }

    /// 供预览窗绑定/重置当前视频（完成覆盖或另存后调用，重载缩略图并重置区间为全段、倍速 1x）
    func reloadAsset(
        fileURL: URL,
        duration: TimeInterval,
        pixelWidth: Int,
        pixelHeight: Int,
        player: AVPlayer
    ) {
        guard !isTornDown else { return }
        cancelThumbnailWork()
        removeTimeObserver()
        resetSeekState()

        self.fileURL = fileURL
        self.duration = max(0, duration.isFinite ? duration : 0)
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.player = player

        self.trimStart = 0
        self.trimEnd = self.duration
        self.segments = ScreenRecordingEditPolicy.initialSegments(duration: self.duration)
        self.nextSegmentID = (self.segments.map(\.id).max() ?? 0) + 1
        self.selectedSegmentID = nil
        self.currentPlaybackTime = 0
        self.selectedSpeed = .x1
        self.isMuted = false
        self.muteWasAutoEnabled = false

        configurePlayer(player)
        refreshAllUI()
        timelineView.window?.invalidateCursorRects(for: timelineView)
        startThumbnailGeneration()
    }

    /// 覆盖原文件取消/失败恢复原播放项后，重新绑定播放器并恢复时间观察、倍速与静音状态
    func rebindPlayer(_ targetPlayer: AVPlayer) {
        guard !isTornDown else { return }
        removeTimeObserver()
        resetSeekState()
        self.player = targetPlayer
        configurePlayer(targetPlayer)
        updatePlayPauseIcon()
        updateTimeLabels()
        if !hasLoadedThumbnails && thumbnailTask == nil {
            startThumbnailGeneration()
        }
    }

    /// 窗口关闭/销毁前调用：removeTimeObserver + 取消缩略图与导出任务 + 删除未完成 .tmp
    func tearDown() {
        guard !isTornDown else { return }
        isTornDown = true

        // 必须先 removeTimeObserver，再释放其他资源
        removeTimeObserver()
        resetSeekState()
        cancelThumbnailWork()

        exportTask?.cancel()
        exportTask = nil
        editor.cancel()

        player = nil
        onPrepareForOverwrite = nil
        onExportCompleted = nil
        onExportFailed = nil
        timelineView.setThumbnails([])
    }

    private func resetSeekState() {
        isSeeking = false
        seekGeneration &+= 1
        lastExactSeekTarget = nil
    }

    // MARK: - 布局构建

    private func buildLayout() {
        // 第 1 行：圆形玻璃播放键 + 时间戳 + [分割|删除|重置] 一体玻璃胶囊组 + 预计输出时长
        playPauseButton.cornerRadius = 12
        playPauseButton.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
        playPauseButton.image = NSImage(systemSymbolName: "play.fill", accessibilityDescription: "播放")
        playPauseButton.contentTintColor = ToolboxGlassTheme.labelPrimary
        playPauseButton.target = self
        playPauseButton.action = #selector(togglePlayPauseTapped)
        playPauseButton.translatesAutoresizingMaskIntoConstraints = false

        currentTimeLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)
        currentTimeLabel.textColor = ToolboxGlassTheme.labelPrimary
        currentTimeLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        currentTimeLabel.translatesAutoresizingMaskIntoConstraints = false

        configureGroupIconButton(
            splitButton,
            symbol: "scissors",
            accessibility: "分割",
            action: #selector(splitSegmentTapped)
        )
        splitButton.toolTip = "在当前播放头位置分割片段（距段首尾需 ≥ 0.25 秒）"

        configureGroupIconButton(
            deleteSegmentButton,
            symbol: "trash",
            accessibility: "删除或恢复片段",
            action: #selector(toggleDeleteSegmentTapped)
        )

        configureGroupIconButton(
            resetButton,
            symbol: "arrow.counterclockwise",
            accessibility: "重置全部剪辑",
            action: #selector(resetEditsTapped)
        )
        resetButton.toolTip = "重置：恢复全段、1x 倍速与默认有声"

        editActionGroup.setContentCompressionResistancePriority(.required, for: .horizontal)
        editActionGroup.translatesAutoresizingMaskIntoConstraints = false

        selectionInfoLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        selectionInfoLabel.textColor = ToolboxGlassTheme.labelSecondary
        selectionInfoLabel.lineBreakMode = .byTruncatingHead
        selectionInfoLabel.alignment = .right
        selectionInfoLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        selectionInfoLabel.translatesAutoresizingMaskIntoConstraints = false

        let topSpacer = NonDraggableView()
        topSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let topRow = NonDraggableStackView(views: [playPauseButton, currentTimeLabel, editActionGroup, topSpacer, selectionInfoLabel])
        topRow.orientation = .horizontal
        topRow.alignment = .centerY
        topRow.spacing = 8
        topRow.translatesAutoresizingMaskIntoConstraints = false

        // 第 2 行：缩略图胶片裁剪轨道
        timelineView.translatesAutoresizingMaskIntoConstraints = false
        timelineView.onDragStart = { [weak self] proposed in
            self?.handleDragTrimStart(proposed)
        }
        timelineView.onDragEnd = { [weak self] proposed in
            self?.handleDragTrimEnd(proposed)
        }
        timelineView.onScrubPlayhead = { [weak self] time, isFinal in
            self?.handleScrubPlayhead(to: time, exact: isFinal)
        }
        timelineView.onSelectSegmentAtTime = { [weak self] time in
            self?.handleSelectSegment(at: time)
        }
        timelineView.onHandleDragEnded = { [weak self] handle in
            self?.handleTrimDragFinished(handle)
        }

        // 第 3 行：编辑态控件组 ↔ 导出进度态控件组（互斥显隐，确保 minSize 500pt 下零冲突）
        speedControl.translatesAutoresizingMaskIntoConstraints = false
        speedControl.onSelect = { [weak self] idx in
            self?.handleSpeedSelected(index: idx)
        }

        muteButton.cornerRadius = 12
        muteButton.contentInsets = NSEdgeInsets(top: 0, left: 6, bottom: 0, right: 6)
        muteButton.imagePosition = .imageOnly
        muteButton.target = self
        muteButton.action = #selector(muteButtonTapped)
        muteButton.translatesAutoresizingMaskIntoConstraints = false
        muteButton.toolTip = "静音/有声（3x / 4x 倍速默认开启静音）"

        saveModeContainer.wantsLayer = true
        saveModeContainer.layer?.cornerRadius = 12
        saveModeContainer.layer?.borderWidth = 0.75
        saveModeContainer.translatesAutoresizingMaskIntoConstraints = false

        saveModePopup.addItems(withTitles: ["覆盖原文件", "另存为新文件"])
        saveModePopup.selectItem(at: 0) // 默认覆盖原文件
        saveModePopup.isBordered = false
        saveModePopup.controlSize = .small
        saveModePopup.font = NSFont.systemFont(ofSize: 10.5, weight: .medium)
        saveModePopup.target = self
        saveModePopup.action = #selector(saveModeChanged)
        saveModePopup.translatesAutoresizingMaskIntoConstraints = false
        saveModeContainer.addSubview(saveModePopup)

        applyButton.title = "应用"
        applyButton.cornerRadius = 12
        applyButton.contentInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 10)
        applyButton.font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        applyButton.target = self
        applyButton.action = #selector(applyExportTapped)
        applyButton.translatesAutoresizingMaskIntoConstraints = false

        exportStatusLabel.font = NSFont.systemFont(ofSize: 11.0, weight: .medium)
        exportStatusLabel.textColor = ToolboxGlassTheme.labelSecondary
        exportStatusLabel.isHidden = true
        exportStatusLabel.translatesAutoresizingMaskIntoConstraints = false

        progressBar.style = .bar
        progressBar.isIndeterminate = false
        progressBar.minValue = 0
        progressBar.maxValue = 1
        progressBar.doubleValue = 0
        progressBar.controlSize = .small
        progressBar.isHidden = true
        progressBar.translatesAutoresizingMaskIntoConstraints = false

        progressLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)
        progressLabel.textColor = ToolboxGlassTheme.labelPrimary
        progressLabel.isHidden = true
        progressLabel.translatesAutoresizingMaskIntoConstraints = false

        cancelExportButton.title = "取消"
        cancelExportButton.cornerRadius = 12
        cancelExportButton.contentInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 10)
        cancelExportButton.font = NSFont.systemFont(ofSize: 11.0, weight: .medium)
        cancelExportButton.contentTintColor = dangerRed
        cancelExportButton.isHidden = true
        cancelExportButton.target = self
        cancelExportButton.action = #selector(cancelExportTapped)
        cancelExportButton.translatesAutoresizingMaskIntoConstraints = false

        let spacer = NonDraggableView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let bottomRow = NonDraggableStackView(views: [
            speedControl,
            muteButton,
            exportStatusLabel,
            spacer,
            progressBar,
            progressLabel,
            saveModeContainer,
            cancelExportButton,
            applyButton,
        ])
        bottomRow.orientation = .horizontal
        bottomRow.alignment = .centerY
        bottomRow.spacing = 8
        bottomRow.translatesAutoresizingMaskIntoConstraints = false

        addSubview(topRow)
        addSubview(timelineView)
        addSubview(bottomRow)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 118),

            playPauseButton.widthAnchor.constraint(equalToConstant: 24),
            playPauseButton.heightAnchor.constraint(equalToConstant: 24),

            splitButton.widthAnchor.constraint(equalToConstant: 28),
            splitButton.heightAnchor.constraint(equalToConstant: 24),

            deleteSegmentButton.widthAnchor.constraint(equalToConstant: 28),
            deleteSegmentButton.heightAnchor.constraint(equalToConstant: 24),

            resetButton.widthAnchor.constraint(equalToConstant: 28),
            resetButton.heightAnchor.constraint(equalToConstant: 24),

            topRow.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            topRow.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            topRow.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            topRow.heightAnchor.constraint(equalToConstant: 24),

            timelineView.topAnchor.constraint(equalTo: topRow.bottomAnchor, constant: 6),
            timelineView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            timelineView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            timelineView.heightAnchor.constraint(equalToConstant: 40),

            speedControl.widthAnchor.constraint(equalToConstant: 232),
            speedControl.heightAnchor.constraint(equalToConstant: 24),

            muteButton.widthAnchor.constraint(equalToConstant: 28),
            muteButton.heightAnchor.constraint(equalToConstant: 24),

            saveModeContainer.widthAnchor.constraint(equalToConstant: 104),
            saveModeContainer.heightAnchor.constraint(equalToConstant: 24),
            saveModePopup.leadingAnchor.constraint(equalTo: saveModeContainer.leadingAnchor, constant: 6),
            saveModePopup.trailingAnchor.constraint(equalTo: saveModeContainer.trailingAnchor, constant: -4),
            saveModePopup.centerYAnchor.constraint(equalTo: saveModeContainer.centerYAnchor),

            progressBar.widthAnchor.constraint(equalToConstant: 148),
            cancelExportButton.widthAnchor.constraint(equalToConstant: 52),
            cancelExportButton.heightAnchor.constraint(equalToConstant: 24),

            applyButton.widthAnchor.constraint(equalToConstant: 58),
            applyButton.heightAnchor.constraint(equalToConstant: 24),

            bottomRow.topAnchor.constraint(equalTo: timelineView.bottomAnchor, constant: 8),
            bottomRow.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            bottomRow.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            bottomRow.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
        ])
        applyAdaptiveWellStyle()
    }

    private func configureGroupIconButton(
        _ button: ToolboxGlassButton,
        symbol: String,
        accessibility: String,
        action: Selector
    ) {
        button.title = ""
        button.imagePosition = .imageOnly
        button.cornerRadius = 11
        button.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
        if let img = NSImage(systemSymbolName: symbol, accessibilityDescription: accessibility) {
            let cfg = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .medium)
            button.image = img.withSymbolConfiguration(cfg) ?? img
        }
        button.contentTintColor = ToolboxGlassTheme.labelPrimary
        button.target = self
        button.action = action
        button.translatesAutoresizingMaskIntoConstraints = false
    }

    private func currentKeptRanges() -> [ClosedRange<TimeInterval>] {
        ScreenRecordingEditPolicy.keptRanges(
            segments: segments,
            trimStart: trimStart,
            trimEnd: trimEnd,
            duration: duration
        )
    }

    // MARK: - 播放器监听与同步

    private func configurePlayer(_ targetPlayer: AVPlayer) {
        targetPlayer.currentItem?.audioTimePitchAlgorithm = .timeDomain
        targetPlayer.defaultRate = Float(selectedSpeed.rawValue)
        targetPlayer.isMuted = isMuted

        let interval = CMTime(seconds: 0.05, preferredTimescale: 600)
        let token = targetPlayer.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] cmTime in
            MainActor.assumeIsolated {
                self?.handlePeriodicPlaybackTick(cmTime)
            }
        }
        timeObserverToken = token
        timeObserverOwner = targetPlayer
    }

    private func removeTimeObserver() {
        if let token = timeObserverToken, let owner = timeObserverOwner {
            owner.removeTimeObserver(token)
        }
        timeObserverToken = nil
        timeObserverOwner = nil
    }

    private func handlePeriodicPlaybackTick(_ cmTime: CMTime) {
        guard !isTornDown, let player else { return }
        // seek 进行中屏蔽跳段/回绕与旧帧时间回退，防止重复触发 seek 抖动或死循环
        guard !isSeeking else { return }

        let sec = cmTime.seconds
        guard sec.isFinite else { return }
        currentPlaybackTime = max(0, min(sec, duration))

        let ranges = currentKeptRanges()
        if ScreenRecordingEditPolicy.canTrim(duration: duration), ranges.isEmpty {
            if player.rate > 0 {
                player.pause()
            }
        } else if player.rate > 0, duration > 0, !ranges.isEmpty {
            // 若刚完成精准寻址至某保留段起点，且解码首帧时间在起点左侧 <= 0.005s 舍入容差内，不重复触发 seek
            var inStartRoundingTolerance = false
            if let exactTarget = lastExactSeekTarget {
                if currentPlaybackTime > exactTarget + 0.02 {
                    lastExactSeekTarget = nil
                } else if currentPlaybackTime >= exactTarget - 0.005,
                          ranges.contains(where: { abs($0.lowerBound - exactTarget) <= 0.001 }) {
                    inStartRoundingTolerance = true
                }
            }

            if let lastEnd = ranges.last?.upperBound, currentPlaybackTime >= lastEnd - 0.03 {
                let firstStart = ranges[0].lowerBound
                player.pause()
                currentPlaybackTime = firstStart
                seekPlayer(to: firstStart, exact: true, ceilToStart: true)
            } else if !inStartRoundingTolerance,
                      let jump = ScreenRecordingEditPolicy.nextPlayableTime(from: currentPlaybackTime, keptRanges: ranges) {
                if jump.wrapped {
                    player.pause()
                }
                currentPlaybackTime = jump.time
                seekPlayer(to: jump.time, exact: true, ceilToStart: true)
            } else if let currentIdx = ranges.firstIndex(where: { $0.contains(currentPlaybackTime) }),
                      currentIdx + 1 < ranges.count,
                      ranges[currentIdx].upperBound - currentPlaybackTime <= 0.025 {
                // 即将抵达中间已删段边界，提前无缝跳入下一保留段起点
                let nextStart = ranges[currentIdx + 1].lowerBound
                currentPlaybackTime = nextStart
                seekPlayer(to: nextStart, exact: true, ceilToStart: true)
            }
        } else if player.rate > 0, duration > 0, currentPlaybackTime >= trimEnd - 0.03 {
            player.pause()
            currentPlaybackTime = trimStart
            seekPlayer(to: trimStart, exact: true, ceilToStart: true)
        }

        updatePlayPauseIcon()
        updateTimeLabels()
        updateSegmentControlStates()
        timelineView.updateState(
            duration: duration,
            trimStart: trimStart,
            trimEnd: trimEnd,
            playhead: currentPlaybackTime,
            segments: segments,
            selectedSegmentID: selectedSegmentID,
            canTrim: ScreenRecordingEditPolicy.canTrim(duration: duration)
        )
    }

    private func seekPlayer(
        to seconds: TimeInterval,
        exact: Bool,
        ceilToStart: Bool = false,
        onComplete: ((Bool) -> Void)? = nil
    ) {
        guard !isTornDown, let player, player.currentItem != nil else {
            isSeeking = false
            onComplete?(false)
            return
        }
        let target = max(0, min(seconds, duration))
        if !exact {
            let now = CFAbsoluteTimeGetCurrent()
            if now - lastSeekTimestamp < 0.04 {
                onComplete?(false)
                return
            }
            lastSeekTimestamp = now
        }

        let itemDuration = player.currentItem?.duration
        let fallbackDuration = CMTime(seconds: max(0, duration), preferredTimescale: 60_000)
        let maxCM: CMTime = if let itemDuration, itemDuration.isNumeric, itemDuration.seconds.isFinite, itemDuration.seconds > 0 {
            itemDuration
        } else {
            fallbackDuration
        }

        let targetCM: CMTime = if ceilToStart {
            ScreenRecordingEditPolicy.ceilSeekCMTime(seconds: target, maxDurationTime: maxCM, timescale: 60_000)
        } else {
            CMTimeMinimum(
                CMTimeMaximum(.zero, CMTime(seconds: target, preferredTimescale: 60_000)),
                maxCM
            )
        }

        seekGeneration &+= 1
        let gen = seekGeneration
        isSeeking = true
        lastExactSeekTarget = exact ? target : nil

        let tol: CMTime = exact ? .zero : CMTime(seconds: 0.08, preferredTimescale: 600)
        player.seek(to: targetCM, toleranceBefore: tol, toleranceAfter: tol) { [weak self] finished in
            Task { @MainActor [weak self] in
                guard let self, !self.isTornDown, self.seekGeneration == gen else { return }
                self.isSeeking = false
                onComplete?(finished)
            }
        }
    }

    // MARK: - 交互事件

    @objc private func togglePlayPauseTapped() {
        guard let player, !isExporting else { return }
        if player.rate > 0 {
            player.pause()
            updatePlayPauseIcon()
            return
        }

        let ranges = currentKeptRanges()
        if ScreenRecordingEditPolicy.canTrim(duration: duration), ranges.isEmpty {
            player.pause()
            updatePlayPauseIcon()
            onExportFailed?("当前选区内没有可播放的有效片段", false)
            return
        }

        var neededStart: TimeInterval?
        if let firstRange = ranges.first, let lastRange = ranges.last {
            if currentPlaybackTime >= lastRange.upperBound - 0.05 {
                neededStart = firstRange.lowerBound
            } else if let jump = ScreenRecordingEditPolicy.nextPlayableTime(from: currentPlaybackTime, keptRanges: ranges) {
                if let exactTarget = lastExactSeekTarget,
                   abs(exactTarget - jump.time) <= 0.001,
                   currentPlaybackTime >= exactTarget - 0.005,
                   currentPlaybackTime <= exactTarget {
                    neededStart = nil
                } else {
                    neededStart = jump.time
                }
            }
        } else if currentPlaybackTime < trimStart - 0.05 || currentPlaybackTime >= trimEnd - 0.05 {
            neededStart = trimStart
        }

        if let targetStart = neededStart {
            currentPlaybackTime = targetStart
            updateTimeLabels()
            timelineView.updateState(
                duration: duration,
                trimStart: trimStart,
                trimEnd: trimEnd,
                playhead: currentPlaybackTime,
                segments: segments,
                selectedSegmentID: selectedSegmentID,
                canTrim: ScreenRecordingEditPolicy.canTrim(duration: duration)
            )
            seekPlayer(to: targetStart, exact: true, ceilToStart: true) { [weak self] finished in
                guard let self, !self.isTornDown, !self.isExporting, finished, let activePlayer = self.player else {
                    return
                }
                activePlayer.currentItem?.audioTimePitchAlgorithm = .timeDomain
                activePlayer.defaultRate = Float(self.selectedSpeed.rawValue)
                activePlayer.rate = Float(self.selectedSpeed.rawValue)
                self.updatePlayPauseIcon()
            }
        } else {
            player.currentItem?.audioTimePitchAlgorithm = .timeDomain
            player.defaultRate = Float(selectedSpeed.rawValue)
            player.rate = Float(selectedSpeed.rawValue)
            updatePlayPauseIcon()
        }
    }

    @objc private func splitSegmentTapped() {
        guard !isExporting, ScreenRecordingEditPolicy.canTrim(duration: duration) else { return }
        let createdID = nextSegmentID
        guard let updated = ScreenRecordingEditPolicy.splitSegments(
            segments,
            at: currentPlaybackTime,
            minSegmentDuration: 0.25,
            nextID: createdID
        ) else {
            return
        }
        nextSegmentID += 1
        segments = updated
        selectedSegmentID = createdID
        refreshAllUI()
    }

    @objc private func toggleDeleteSegmentTapped() {
        guard !isExporting, let targetID = selectedSegmentID else { return }
        guard let updated = ScreenRecordingEditPolicy.toggleSegmentDeleted(
            segments,
            segmentID: targetID,
            trimStart: trimStart,
            trimEnd: trimEnd,
            duration: duration
        ) else {
            onExportFailed?("当前选区内至少需保留一个有效片段", false)
            return
        }
        segments = updated
        refreshAllUI()
    }

    @objc private func resetEditsTapped() {
        guard !isExporting else { return }
        trimStart = 0
        trimEnd = duration
        segments = ScreenRecordingEditPolicy.initialSegments(duration: duration)
        nextSegmentID = (segments.map(\.id).max() ?? 0) + 1
        selectedSegmentID = nil
        selectedSpeed = .x1
        isMuted = false
        muteWasAutoEnabled = false

        if let player {
            player.currentItem?.audioTimePitchAlgorithm = .timeDomain
            player.defaultRate = 1.0
            player.isMuted = false
            if player.rate > 0 {
                player.rate = 1.0
            }
        }
        refreshAllUI()
        timelineView.window?.invalidateCursorRects(for: timelineView)
    }

    private func handleSelectSegment(at time: TimeInterval) {
        guard !isExporting, duration > 0 else { return }
        let clamped = max(0, min(time, duration))
        if let seg = segments.first(where: { clamped >= $0.start && clamped <= $0.end }) {
            selectedSegmentID = seg.id
            updateSegmentControlStates()
            timelineView.updateState(
                duration: duration,
                trimStart: trimStart,
                trimEnd: trimEnd,
                playhead: currentPlaybackTime,
                segments: segments,
                selectedSegmentID: selectedSegmentID,
                canTrim: ScreenRecordingEditPolicy.canTrim(duration: duration)
            )
        }
    }

    private func handleSpeedSelected(index: Int) {
        guard !isExporting else { return }
        let all = RecordingPlaybackSpeed.allCases
        guard index >= 0, index < all.count else { return }
        let newSpeed = all[index]
        selectedSpeed = newSpeed

        // >2x 默认开启静音（允许用户手动取消）；切回 <=2x 时若为自动静音则恢复有声
        if newSpeed.defaultsToMuted {
            if !isMuted {
                isMuted = true
                muteWasAutoEnabled = true
            }
        } else if muteWasAutoEnabled {
            isMuted = false
            muteWasAutoEnabled = false
        }

        // 重新钳制裁剪区间（满足最小输入跨度 max(0.5, 0.25 * speed)）
        let clamped = ScreenRecordingEditPolicy.clampRange(
            start: trimStart,
            end: trimEnd,
            duration: duration,
            speed: newSpeed.rawValue
        )
        trimStart = clamped.start
        trimEnd = clamped.end

        if let player {
            player.currentItem?.audioTimePitchAlgorithm = .timeDomain
            player.defaultRate = Float(newSpeed.rawValue)
            player.isMuted = isMuted
            if player.rate > 0 {
                player.rate = Float(newSpeed.rawValue)
            }
        }
        refreshAllUI()
        timelineView.window?.invalidateCursorRects(for: timelineView)
    }

    @objc private func muteButtonTapped() {
        guard !isExporting else { return }
        isMuted.toggle()
        muteWasAutoEnabled = false
        player?.isMuted = isMuted
        refreshAllUI()
    }

    @objc private func saveModeChanged() {
        saveMode = saveModePopup.indexOfSelectedItem == 1 ? .saveAsNew : .overwriteOriginal
    }

    private func handleDragTrimStart(_ proposed: TimeInterval) {
        guard !isExporting else { return }
        let next = ScreenRecordingEditPolicy.clampDragStart(
            proposedStart: proposed,
            currentStart: trimStart,
            currentEnd: trimEnd,
            segments: segments,
            duration: duration,
            speed: selectedSpeed.rawValue
        )
        trimStart = next
        currentPlaybackTime = next
        player?.pause()
        seekPlayer(to: next, exact: false)
        updatePlayPauseIcon()
        updateTimeLabels()
        updateSegmentControlStates()
        updateApplyButtonState()
        timelineView.updateState(
            duration: duration,
            trimStart: trimStart,
            trimEnd: trimEnd,
            playhead: currentPlaybackTime,
            segments: segments,
            selectedSegmentID: selectedSegmentID,
            canTrim: ScreenRecordingEditPolicy.canTrim(duration: duration)
        )
    }

    private func handleDragTrimEnd(_ proposed: TimeInterval) {
        guard !isExporting else { return }
        let next = ScreenRecordingEditPolicy.clampDragEnd(
            proposedEnd: proposed,
            currentStart: trimStart,
            currentEnd: trimEnd,
            segments: segments,
            duration: duration,
            speed: selectedSpeed.rawValue
        )
        trimEnd = next
        currentPlaybackTime = next
        player?.pause()
        seekPlayer(to: next, exact: false)
        updatePlayPauseIcon()
        updateTimeLabels()
        updateSegmentControlStates()
        updateApplyButtonState()
        timelineView.updateState(
            duration: duration,
            trimStart: trimStart,
            trimEnd: trimEnd,
            playhead: currentPlaybackTime,
            segments: segments,
            selectedSegmentID: selectedSegmentID,
            canTrim: ScreenRecordingEditPolicy.canTrim(duration: duration)
        )
    }

    private func handleTrimDragFinished(_ handle: TrimTimelineTrackView.DragHandle) {
        switch handle {
        case .left:
            seekPlayer(to: trimStart, exact: true, ceilToStart: true)
        case .right:
            seekPlayer(to: trimEnd, exact: true, ceilToStart: false)
        case .playhead, .none:
            break
        }
    }

    private func handleScrubPlayhead(to time: TimeInterval, exact: Bool) {
        guard !isExporting else { return }
        let clampedTime = max(0, min(time, duration))
        currentPlaybackTime = clampedTime
        player?.pause()
        seekPlayer(to: clampedTime, exact: exact)
        updatePlayPauseIcon()
        updateTimeLabels()
        updateSegmentControlStates()
        timelineView.updateState(
            duration: duration,
            trimStart: trimStart,
            trimEnd: trimEnd,
            playhead: currentPlaybackTime,
            segments: segments,
            selectedSegmentID: selectedSegmentID,
            canTrim: ScreenRecordingEditPolicy.canTrim(duration: duration)
        )
    }

    // MARK: - 导出应用与取消

    @objc private func applyExportTapped() {
        guard !isExporting else { return }
        let ranges = currentKeptRanges()
        guard ScreenRecordingEditPolicy.hasChanges(
            keptRanges: ranges,
            duration: duration,
            speed: selectedSpeed.rawValue,
            muteAudio: isMuted
        ) else {
            onExportFailed?("当前视频尚未进行任何剪辑、变速或静音改动", false)
            return
        }
        guard ScreenRecordingEditPolicy.validateKeptRanges(ranges, speed: selectedSpeed.rawValue) else {
            onExportFailed?("保留片段总时长过短（至少需 0.5 秒且输出 ≥ 0.25 秒），请恢复片段或扩大选区", false)
            return
        }

        player?.pause()
        updatePlayPauseIcon()

        let request = ScreenRecordingEditRequest(
            sourceURL: fileURL,
            keptRanges: ranges,
            speed: selectedSpeed,
            muteAudio: isMuted,
            saveMode: saveMode
        )

        setExportingUI(true)
        progressBar.doubleValue = 0
        progressLabel.stringValue = "0%"

        var didAttemptOverwrite = false

        exportTask = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await self.editor.export(
                    request,
                    onProgress: { [weak self] p in
                        guard let self, !self.isTornDown else { return }
                        self.progressBar.doubleValue = p
                        self.progressLabel.stringValue = "\(Int((p * 100).rounded()))%"
                    },
                    onPrepareForOverwrite: { [weak self] in
                        guard let self, !self.isTornDown else { return }
                        // 覆盖前先释放剪辑条自身的缩略图生成器与 AVURLAsset 句柄，避免文件锁冲突
                        self.cancelThumbnailWork()
                        self.removeTimeObserver()
                        self.resetSeekState()
                        self.onPrepareForOverwrite?()
                    },
                    onOverwriteAttempted: {
                        didAttemptOverwrite = true
                    }
                )
                guard !self.isTornDown else { return }
                self.setExportingUI(false)
                self.exportTask = nil
                self.onExportCompleted?(result)
            } catch is CancellationError {
                guard !self.isTornDown else { return }
                self.setExportingUI(false)
                self.exportTask = nil
                if didAttemptOverwrite {
                    self.startThumbnailGeneration()
                    self.onExportFailed?("已取消导出，原视频已保留", true)
                }
            } catch {
                guard !self.isTornDown else { return }
                self.setExportingUI(false)
                self.exportTask = nil
                let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                if didAttemptOverwrite {
                    self.startThumbnailGeneration()
                }
                self.onExportFailed?(message, didAttemptOverwrite)
            }
        }
    }

    @objc private func cancelExportTapped() {
        exportTask?.cancel()
        editor.cancel()
    }

    // MARK: - 缩略图胶片异步生成（低内存 + 及时取消释放句柄）

    private func startThumbnailGeneration() {
        cancelThumbnailWork()
        hasLoadedThumbnails = false
        guard duration > 0 else {
            timelineView.setThumbnails([])
            return
        }

        thumbnailGenerationID &+= 1
        let genID = thumbnailGenerationID
        let url = fileURL
        let times = ScreenRecordingEditPolicy.thumbnailSampleTimes(duration: duration, desiredCount: 8)
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 160, height: 88)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.3, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.3, preferredTimescale: 600)

        activeThumbAsset = asset
        activeImageGenerator = generator

        let genBox = ImageGeneratorBox(generator)
        thumbnailTask = Task { @MainActor [weak self] in
            let worker = Task.detached(priority: .utility) { () -> [CGImage] in
                var images: [CGImage] = []
                images.reserveCapacity(times.count)
                for seconds in times {
                    if Task.isCancelled { break }
                    guard let gen = genBox.generator else { break }
                    let cm = CMTime(seconds: seconds, preferredTimescale: 600)
                    let frame: CGImage? = autoreleasepool {
                        try? gen.copyCGImage(at: cm, actualTime: nil)
                    }
                    if let frame {
                        images.append(frame)
                    }
                }
                return images
            }
            let images = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
                genBox.generator?.cancelAllCGImageGeneration()
            }
            guard !Task.isCancelled else { return }
            guard let self, !self.isTornDown, self.thumbnailGenerationID == genID else { return }
            self.timelineView.setThumbnails(images)
            self.hasLoadedThumbnails = !images.isEmpty
            // 生成完毕即刻释放资产与生成器句柄
            self.activeImageGenerator = nil
            self.activeThumbAsset = nil
            self.thumbnailTask = nil
        }
    }

    private func cancelThumbnailWork() {
        thumbnailGenerationID &+= 1
        thumbnailTask?.cancel()
        thumbnailTask = nil
        activeImageGenerator?.cancelAllCGImageGeneration()
        activeImageGenerator = nil
        activeThumbAsset = nil
        hasLoadedThumbnails = false
    }

    // MARK: - UI 刷新

    private func refreshAllUI() {
        let canTrim = ScreenRecordingEditPolicy.canTrim(duration: duration)
        timelineView.updateState(
            duration: duration,
            trimStart: trimStart,
            trimEnd: trimEnd,
            playhead: currentPlaybackTime,
            segments: segments,
            selectedSegmentID: selectedSegmentID,
            canTrim: canTrim
        )

        let speedIdx = RecordingPlaybackSpeed.allCases.firstIndex(of: selectedSpeed) ?? 0
        speedControl.setSelectedIndex(speedIdx, animated: false)

        let muteSymbol = isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill"
        if let img = NSImage(systemSymbolName: muteSymbol, accessibilityDescription: isMuted ? "已静音" : "有声") {
            let cfg = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .medium)
            muteButton.image = img.withSymbolConfiguration(cfg) ?? img
        }
        muteButton.contentTintColor = isMuted ? warningAmber : ToolboxGlassTheme.labelPrimary
        muteButton.toolTip = isMuted ? "当前已静音（点击恢复有声）" : "当前有声（点击静音导出）"

        updatePlayPauseIcon()
        updateTimeLabels()
        updateSegmentControlStates()
        updateApplyButtonState()
    }

    private func updatePlayPauseIcon() {
        let isPlaying = (player?.rate ?? 0) > 0
        playPauseButton.image = NSImage(
            systemSymbolName: isPlaying ? "pause.fill" : "play.fill",
            accessibilityDescription: isPlaying ? "暂停" : "播放"
        )
        playPauseButton.contentTintColor = ToolboxGlassTheme.labelPrimary
    }

    private func updateTimeLabels() {
        currentTimeLabel.stringValue = "\(ScreenRecordingEditPolicy.formatPreciseDuration(currentPlaybackTime)) / \(ScreenRecordingEditPolicy.formatPreciseDuration(duration))"
        if !ScreenRecordingEditPolicy.canTrim(duration: duration) {
            selectionInfoLabel.stringValue = "过短(<0.5s)，仅可变速/静音"
            return
        }
        let ranges = currentKeptRanges()
        let est = ScreenRecordingEditPolicy.estimatedOutputDuration(
            keptRanges: ranges,
            speed: selectedSpeed.rawValue
        )
        let estStr = ScreenRecordingEditPolicy.formatPreciseDuration(est)
        let countPrefix = ranges.count > 1 ? "\(ranges.count)段 · " : ""
        if selectedSpeed == .x1 {
            selectionInfoLabel.stringValue = "\(countPrefix)预计 \(estStr)"
        } else {
            selectionInfoLabel.stringValue = "\(countPrefix)\(selectedSpeed.label) 预计 \(estStr)"
        }
    }

    private func updateSegmentControlStates() {
        let canTrim = ScreenRecordingEditPolicy.canTrim(duration: duration)
        let canSplit = !isExporting && canTrim && ScreenRecordingEditPolicy.splitSegments(
            segments,
            at: currentPlaybackTime,
            minSegmentDuration: 0.25,
            nextID: nextSegmentID
        ) != nil
        splitButton.isEnabled = canSplit
        splitButton.contentTintColor = canSplit ? ToolboxGlassTheme.labelPrimary : ToolboxGlassTheme.labelMuted

        let selectedSeg = selectedSegmentID.flatMap { id in segments.first(where: { $0.id == id }) }
        if let seg = selectedSeg, seg.isDeleted {
            if let img = NSImage(systemSymbolName: "arrow.uturn.backward", accessibilityDescription: "恢复") {
                let cfg = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .medium)
                deleteSegmentButton.image = img.withSymbolConfiguration(cfg) ?? img
            }
            let canRestore = !isExporting
            deleteSegmentButton.isEnabled = canRestore
            deleteSegmentButton.contentTintColor = canRestore ? restoreGreen : ToolboxGlassTheme.labelMuted
            deleteSegmentButton.toolTip = "恢复当前选中的已删除片段"
        } else {
            if let img = NSImage(systemSymbolName: "trash", accessibilityDescription: "删除") {
                let cfg = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .medium)
                deleteSegmentButton.image = img.withSymbolConfiguration(cfg) ?? img
            }
            let canDelete = !isExporting && canTrim && selectedSeg != nil && ScreenRecordingEditPolicy.canToggleSegmentDeleted(
                segments,
                segmentID: selectedSeg?.id ?? -1,
                trimStart: trimStart,
                trimEnd: trimEnd,
                duration: duration
            )
            deleteSegmentButton.isEnabled = canDelete
            deleteSegmentButton.contentTintColor = canDelete ? dangerRed : ToolboxGlassTheme.labelMuted
            let activeCount = segments.reduce(0) { $0 + ($1.isDeleted ? 0 : 1) }
            deleteSegmentButton.toolTip = if selectedSeg == nil {
                "请先在轨道上点击选择片段"
            } else if activeCount <= 1 {
                "至少需保留一个片段（请先分割出多余片段再删除）"
            } else if !canDelete {
                "当前选区内至少需保留一个有效片段"
            } else {
                "删除当前选中的片段"
            }
        }

        let hasSegmentEdit = segments.count > 1 || segments.contains(where: { $0.isDeleted })
        let dirty = hasSegmentEdit || ScreenRecordingEditPolicy.hasChanges(
            keptRanges: currentKeptRanges(),
            duration: duration,
            speed: selectedSpeed.rawValue,
            muteAudio: isMuted
        )
        resetButton.isEnabled = dirty && !isExporting
        resetButton.contentTintColor = (dirty && !isExporting) ? ToolboxGlassTheme.labelPrimary : ToolboxGlassTheme.labelMuted
    }

    private func updateApplyButtonState() {
        let ranges = currentKeptRanges()
        let dirty = ScreenRecordingEditPolicy.hasChanges(
            keptRanges: ranges,
            duration: duration,
            speed: selectedSpeed.rawValue,
            muteAudio: isMuted
        )
        let valid = ScreenRecordingEditPolicy.validateKeptRanges(ranges, speed: selectedSpeed.rawValue)
        let canApply = dirty && valid && !isExporting
        applyButton.isEnabled = canApply
        applyButton.variant = canApply ? .tinted(accentBlue) : .clear
        applyButton.contentTintColor = canApply ? .white : ToolboxGlassTheme.labelMuted
    }

    private func setExportingUI(_ exporting: Bool) {
        isExporting = exporting
        // 编辑态控件组与导出进度态控件组互斥显隐（避免 minSize 500pt 下宽度溢出）
        speedControl.isHidden = exporting
        muteButton.isHidden = exporting
        saveModeContainer.isHidden = exporting
        applyButton.isHidden = exporting

        exportStatusLabel.isHidden = !exporting
        progressBar.isHidden = !exporting
        progressLabel.isHidden = !exporting
        cancelExportButton.isHidden = !exporting

        playPauseButton.isEnabled = !exporting
        timelineView.isInteractionEnabled = !exporting
        updateSegmentControlStates()
        updateApplyButtonState()
    }
}

// MARK: - 禁止触发 isMovableByWindowBackground 拖窗的辅助容器

private final class NonDraggableView: NSView {
    override var mouseDownCanMoveWindow: Bool { false }
}

private final class NonDraggableStackView: NSStackView {
    override var mouseDownCanMoveWindow: Bool { false }
}

private final class NonDraggableTextField: NSTextField {
    override var mouseDownCanMoveWindow: Bool { false }
}

private final class NonDraggableProgressIndicator: NSProgressIndicator {
    override var mouseDownCanMoveWindow: Bool { false }
}

// MARK: - 后台缩略图生成器弱引用包装

private final class ImageGeneratorBox: @unchecked Sendable {
    weak var generator: AVAssetImageGenerator?
    init(_ generator: AVAssetImageGenerator) {
        self.generator = generator
    }
}

// MARK: - 缩略图胶片、多段中间剪辑可视化与双端裁剪手柄轨道

@MainActor
private final class TrimTimelineTrackView: NSView {

    enum DragHandle {
        case none
        case left
        case right
        case playhead
    }

    var isInteractionEnabled: Bool = true
    var onDragStart: ((TimeInterval) -> Void)?
    var onDragEnd: ((TimeInterval) -> Void)?
    var onScrubPlayhead: ((TimeInterval, Bool) -> Void)?
    var onSelectSegmentAtTime: ((TimeInterval) -> Void)?
    var onHandleDragEnded: ((DragHandle) -> Void)?

    private var thumbnails: [CGImage] = []
    private var duration: TimeInterval = 0
    private var trimStart: TimeInterval = 0
    private var trimEnd: TimeInterval = 0
    private var playhead: TimeInterval = 0
    private var segments: [RecordingTimelineSegment] = []
    private var selectedSegmentID: Int?
    private var canTrim: Bool = true

    private var activeDrag: DragHandle = .none
    private let handleWidth: CGFloat = 10
    private let handleHitHalfWidth: CGFloat = 10 // 命中总宽 20pt (>=14pt)，精简外观同时依然好抓
    private let trackCornerRadius: CGFloat = 8
    private let edgeThickness: CGFloat = 2.0

    override var mouseDownCanMoveWindow: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = trackCornerRadius
        layer?.masksToBounds = true
        layer?.borderWidth = 0.6
        syncTrackChrome()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        syncTrackChrome()
        needsDisplay = true
    }

    private func syncTrackChrome() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let dark = ToolboxGlassTheme.isDark(effectiveAppearance)
            layer?.backgroundColor = (dark ? NSColor.black.withAlphaComponent(0.32) : NSColor.black.withAlphaComponent(0.08)).cgColor
            layer?.borderColor = (dark ? NSColor.white.withAlphaComponent(0.14) : NSColor.black.withAlphaComponent(0.10)).cgColor
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        return nil
    }

    func setThumbnails(_ images: [CGImage]) {
        thumbnails = images
        needsDisplay = true
    }

    func updateState(
        duration: TimeInterval,
        trimStart: TimeInterval,
        trimEnd: TimeInterval,
        playhead: TimeInterval,
        segments: [RecordingTimelineSegment],
        selectedSegmentID: Int?,
        canTrim: Bool
    ) {
        self.duration = max(0, duration)
        self.trimStart = max(0, min(trimStart, self.duration))
        self.trimEnd = max(self.trimStart, min(trimEnd, self.duration))
        self.playhead = max(0, min(playhead, self.duration))
        self.segments = segments
        self.selectedSegmentID = selectedSegmentID
        self.canTrim = canTrim
        needsDisplay = true
    }

    private var usableTrackRect: CGRect {
        bounds.insetBy(dx: handleWidth, dy: edgeThickness)
    }

    private func xPosition(for time: TimeInterval) -> CGFloat {
        let track = usableTrackRect
        guard duration > 0, track.width > 0 else { return track.minX }
        let ratio = max(0, min(1, time / duration))
        return track.minX + track.width * CGFloat(ratio)
    }

    private func time(for x: CGFloat) -> TimeInterval {
        let track = usableTrackRect
        guard duration > 0, track.width > 0 else { return 0 }
        let ratio = max(0, min(1, (x - track.minX) / track.width))
        return duration * Double(ratio)
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        guard canTrim, duration > 0 else { return }
        let startX = xPosition(for: trimStart)
        let endX = xPosition(for: trimEnd)
        let leftCenter = startX - handleWidth * 0.5
        let rightCenter = endX + handleWidth * 0.5
        addCursorRect(
            CGRect(x: leftCenter - handleHitHalfWidth, y: 0, width: handleHitHalfWidth * 2, height: bounds.height),
            cursor: .resizeLeftRight
        )
        addCursorRect(
            CGRect(x: rightCenter - handleHitHalfWidth, y: 0, width: handleHitHalfWidth * 2, height: bounds.height),
            cursor: .resizeLeftRight
        )
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let track = usableTrackRect
        let innerCorner: CGFloat = 6.0
        let trackClipPath = CGPath(roundedRect: track, cornerWidth: innerCorner, cornerHeight: innerCorner, transform: nil)

        // 1. 铺画缩略图胶片条（统一裁切为柔和圆角，告别直角硬边）
        ctx.saveGState()
        ctx.addPath(trackClipPath)
        ctx.clip()
        if !thumbnails.isEmpty {
            let slotWidth = track.width / CGFloat(thumbnails.count)
            for (idx, cg) in thumbnails.enumerated() {
                let slotRect = CGRect(
                    x: track.minX + CGFloat(idx) * slotWidth,
                    y: track.minY,
                    width: slotWidth + 0.5,
                    height: track.height
                )
                ctx.saveGState()
                ctx.clip(to: slotRect)
                let imgW = CGFloat(cg.width)
                let imgH = CGFloat(cg.height)
                if imgW > 0, imgH > 0 {
                    let scale = max(slotRect.width / imgW, slotRect.height / imgH)
                    let drawW = imgW * scale
                    let drawH = imgH * scale
                    let drawRect = CGRect(
                        x: slotRect.midX - drawW * 0.5,
                        y: slotRect.midY - drawH * 0.5,
                        width: drawW,
                        height: drawH
                    )
                    ctx.draw(cg, in: drawRect)
                }
                ctx.restoreGState()
            }
        }

        // 2. 分段状态（已删除段红罩 + 斜条纹 +「已删」标签；选中段高亮内边框）
        if duration > 0 {
            for seg in segments {
                let segMinX = xPosition(for: seg.start)
                let segMaxX = xPosition(for: seg.end)
                let segW = segMaxX - segMinX
                guard segW > 0.5 else { continue }
                let segRect = CGRect(x: segMinX, y: track.minY, width: segW, height: track.height)

                if seg.isDeleted {
                    ctx.saveGState()
                    ctx.clip(to: segRect)
                    ctx.setFillColor(NSColor(srgbRed: 0.08, green: 0.09, blue: 0.14, alpha: 0.42).cgColor)
                    ctx.fill(segRect)

                    // 45° 通透警示红斜向细条纹
                    ctx.setStrokeColor(ToolboxGlassTheme.dangerRed.withAlphaComponent(0.36).cgColor)
                    ctx.setLineWidth(1.2)
                    let step: CGFloat = 7.0
                    let h = segRect.height
                    var x = segRect.minX - h
                    while x < segRect.maxX + h {
                        ctx.move(to: CGPoint(x: x, y: segRect.minY))
                        ctx.addLine(to: CGPoint(x: x + h, y: segRect.maxY))
                        x += step
                    }
                    ctx.strokePath()
                    ctx.restoreGState()

                    if segW >= 28 {
                        let attrs: [NSAttributedString.Key: Any] = [
                            .font: NSFont.systemFont(ofSize: 9.5, weight: .semibold),
                            .foregroundColor: NSColor.white.withAlphaComponent(0.98),
                        ]
                        let label = NSString(string: "已删")
                        let textSize = label.size(withAttributes: attrs)
                        let pillW = textSize.width + 10
                        let pillH = textSize.height + 2
                        let pillRect = CGRect(
                            x: segRect.midX - pillW * 0.5,
                            y: segRect.midY - pillH * 0.5,
                            width: pillW,
                            height: pillH
                        )
                        let pillPath = CGPath(roundedRect: pillRect, cornerWidth: pillH * 0.5, cornerHeight: pillH * 0.5, transform: nil)
                        ctx.addPath(pillPath)
                        ctx.setFillColor(ToolboxGlassTheme.dangerRed.withAlphaComponent(0.84).cgColor)
                        ctx.fillPath()
                        ctx.addPath(pillPath)
                        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.35).cgColor)
                        ctx.setLineWidth(0.6)
                        ctx.strokePath()
                        label.draw(
                            at: CGPoint(x: pillRect.minX + 5, y: pillRect.minY + 1),
                            withAttributes: attrs
                        )
                    }
                }

                if seg.id == selectedSegmentID {
                    let insetRect = segRect.insetBy(dx: 1.0, dy: 1.0)
                    if insetRect.width > 2, insetRect.height > 2 {
                        if !seg.isDeleted {
                            ctx.setFillColor(ToolboxGlassTheme.accentBlue.withAlphaComponent(0.14).cgColor)
                            ctx.fill(insetRect)
                            ctx.setStrokeColor(ToolboxGlassTheme.accentBlue.withAlphaComponent(0.90).cgColor)
                        } else {
                            ctx.setStrokeColor(ToolboxGlassTheme.dangerRed.withAlphaComponent(0.92).cgColor)
                        }
                        ctx.setLineWidth(1.8)
                        ctx.stroke(insetRect)
                    }
                }
            }

            // 3. 内部分割白线（带深色描边，亮暗底色均清晰）
            for seg in segments.dropFirst() {
                let splitX = xPosition(for: seg.start)
                ctx.setFillColor(NSColor.black.withAlphaComponent(0.55).cgColor)
                ctx.fill(CGRect(x: splitX - 1.5, y: track.minY, width: 3.0, height: track.height))
                ctx.setFillColor(NSColor.white.withAlphaComponent(0.96).cgColor)
                ctx.fill(CGRect(x: splitX - 0.75, y: track.minY, width: 1.5, height: track.height))
            }
        }

        let startX = xPosition(for: trimStart)
        let endX = xPosition(for: trimEnd)

        // 4. 头尾选区外暗幕遮罩（严格在圆角轨道内裁剪，零溢出）
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.46).cgColor)
        if startX > track.minX {
            ctx.fill(CGRect(x: track.minX, y: track.minY, width: startX - track.minX, height: track.height))
        }
        if endX < track.maxX {
            ctx.fill(CGRect(x: endX, y: track.minY, width: track.maxX - endX, height: track.height))
        }
        ctx.restoreGState() // 结束 trackClipPath 裁剪

        // 5. 精简高可视性一体化选区框：克制苹果蓝上下细边 + 外圆内直左右把手（零尖角缝隙）
        let frameColor = canTrim
            ? ToolboxGlassTheme.accentBlue
            : ToolboxGlassTheme.accentBlue.withAlphaComponent(0.42)
        ctx.setFillColor(frameColor.cgColor)
        let spanW = max(0, endX - startX)
        ctx.fill(CGRect(x: startX, y: bounds.height - edgeThickness, width: spanW, height: edgeThickness))
        ctx.fill(CGRect(x: startX, y: 0, width: spanW, height: edgeThickness))

        // 左把手（左圆右直，严密包裹轨道左端）
        let leftRect = CGRect(x: startX - handleWidth, y: 0, width: handleWidth, height: bounds.height)
        drawTrimHandle(in: ctx, rect: leftRect, isLeft: true, color: frameColor, canTrim: canTrim)

        // 右把手（右圆左直，严密包裹轨道右端）
        let rightRect = CGRect(x: endX, y: 0, width: handleWidth, height: bounds.height)
        drawTrimHandle(in: ctx, rect: rightRect, isLeft: false, color: frameColor, canTrim: canTrim)

        // 6. 播放头竖线与顶部圆点（带细深描边，白底/深底均锐利清晰）
        if duration > 0 {
            let phX = xPosition(for: playhead)
            ctx.setFillColor(NSColor.black.withAlphaComponent(0.40).cgColor)
            ctx.fill(CGRect(x: phX - 1.5, y: 0, width: 3.0, height: bounds.height))
            ctx.setFillColor(NSColor.white.cgColor)
            ctx.fill(CGRect(x: phX - 0.9, y: 0, width: 1.8, height: bounds.height))
            let dotRect = CGRect(x: phX - 3.5, y: bounds.height - 7.0, width: 7.0, height: 7.0)
            ctx.setFillColor(NSColor.white.cgColor)
            ctx.fillEllipse(in: dotRect)
            ctx.setStrokeColor(NSColor.black.withAlphaComponent(0.28).cgColor)
            ctx.setLineWidth(0.75)
            ctx.strokeEllipse(in: dotRect)
        }
    }

    /// 外圆内直精简把手（外侧圆角贴合轨道，内侧平直无缝贴合视频画面）
    private func drawTrimHandle(in ctx: CGContext, rect: CGRect, isLeft: Bool, color: NSColor, canTrim: Bool) {
        let r = min(trackCornerRadius, rect.width * 0.72)
        let path = CGMutablePath()
        if isLeft {
            path.move(to: CGPoint(x: rect.maxX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.minX + r, y: rect.minY))
            path.addArc(tangent1End: CGPoint(x: rect.minX, y: rect.minY),
                        tangent2End: CGPoint(x: rect.minX, y: rect.minY + r), radius: r)
            path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - r))
            path.addArc(tangent1End: CGPoint(x: rect.minX, y: rect.maxY),
                        tangent2End: CGPoint(x: rect.minX + r, y: rect.maxY), radius: r)
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        } else {
            path.move(to: CGPoint(x: rect.minX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX - r, y: rect.minY))
            path.addArc(tangent1End: CGPoint(x: rect.maxX, y: rect.minY),
                        tangent2End: CGPoint(x: rect.maxX, y: rect.minY + r), radius: r)
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - r))
            path.addArc(tangent1End: CGPoint(x: rect.maxX, y: rect.maxY),
                        tangent2End: CGPoint(x: rect.maxX - r, y: rect.maxY), radius: r)
            path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        }
        path.closeSubpath()

        ctx.addPath(path)
        ctx.setFillColor(color.cgColor)
        ctx.fillPath()

        // 把手中心极细白色竖线指示可拖动
        ctx.setFillColor(NSColor.white.withAlphaComponent(canTrim ? 0.94 : 0.65).cgColor)
        let grip = CGRect(x: rect.midX - 0.9, y: rect.midY - 7.0, width: 1.8, height: 14.0)
        let gripPath = CGPath(roundedRect: grip, cornerWidth: 0.9, cornerHeight: 0.9, transform: nil)
        ctx.addPath(gripPath)
        ctx.fillPath()
    }

    override func mouseDown(with event: NSEvent) {
        guard isInteractionEnabled, duration > 0 else { return }
        let p = convert(event.locationInWindow, from: nil)
        let startX = xPosition(for: trimStart)
        let endX = xPosition(for: trimEnd)
        let leftCenter = startX - handleWidth * 0.5
        let rightCenter = endX + handleWidth * 0.5
        let leftDist = abs(p.x - leftCenter)
        let rightDist = abs(p.x - rightCenter)
        let hitLeft = canTrim && leftDist <= handleHitHalfWidth
        let hitRight = canTrim && rightDist <= handleHitHalfWidth

        if hitLeft && (!hitRight || leftDist <= rightDist) {
            activeDrag = .left
            onDragStart?(time(for: p.x + handleWidth * 0.5))
        } else if hitRight {
            activeDrag = .right
            onDragEnd?(time(for: p.x - handleWidth * 0.5))
        } else {
            activeDrag = .playhead
            let clickedTime = time(for: p.x)
            onSelectSegmentAtTime?(clickedTime)
            onScrubPlayhead?(clickedTime, false)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard isInteractionEnabled, duration > 0 else { return }
        let p = convert(event.locationInWindow, from: nil)
        switch activeDrag {
        case .left:
            onDragStart?(time(for: p.x + handleWidth * 0.5))
        case .right:
            onDragEnd?(time(for: p.x - handleWidth * 0.5))
        case .playhead:
            onScrubPlayhead?(time(for: p.x), false)
        case .none:
            break
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard isInteractionEnabled, duration > 0 else {
            activeDrag = .none
            return
        }
        let p = convert(event.locationInWindow, from: nil)
        let finished = activeDrag
        activeDrag = .none

        switch finished {
        case .playhead:
            onScrubPlayhead?(time(for: p.x), true)
        case .left, .right:
            onHandleDragEnded?(finished)
            window?.invalidateCursorRects(for: self)
        case .none:
            break
        }
    }
}
