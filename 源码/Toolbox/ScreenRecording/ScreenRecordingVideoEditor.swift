// Copyright 2026 Toolbox. All rights reserved.
//
// ScreenRecordingVideoEditor.swift
// 纯公开 AVFoundation 剪辑与变速导出引擎（零私有 API、零 as!/try!/fatalError）。
// 特性：
// - 单并发锁防连点；
// - 导出前源可读性、区间合法性与磁盘空间（原大小 + 20MB）预检；
// - 仅切尾部且 1x 有声时优先 AVAssetExportPresetPassthrough，失败自动回退硬编一次；
// - 切开头 / 变速 / 静音统一走 AVMutableComposition + AVMutableVideoComposition(<=60fps) + 硬编；
// - 原子 replaceItemAt 覆盖原文件前回调宿主解除 AVPlayer 占用；
// - 导出校验新文件可读 / 非空 / 时长 > 0 / 含视频轨，失败或取消自动清理隐藏临时文件。

import AVFoundation
import CoreMedia
import Foundation
import os

/// 剪辑导出请求参数
struct ScreenRecordingEditRequest: Sendable {
    let sourceURL: URL
    let trimStart: TimeInterval
    let trimEnd: TimeInterval
    let keptRanges: [ClosedRange<TimeInterval>]
    let speed: RecordingPlaybackSpeed
    let muteAudio: Bool
    let saveMode: RecordingTrimSaveMode

    init(
        sourceURL: URL,
        trimStart: TimeInterval,
        trimEnd: TimeInterval,
        speed: RecordingPlaybackSpeed,
        muteAudio: Bool,
        saveMode: RecordingTrimSaveMode
    ) {
        self.sourceURL = sourceURL
        self.trimStart = trimStart
        self.trimEnd = trimEnd
        self.keptRanges = trimEnd > trimStart ? [trimStart...trimEnd] : []
        self.speed = speed
        self.muteAudio = muteAudio
        self.saveMode = saveMode
    }

    init(
        sourceURL: URL,
        keptRanges: [ClosedRange<TimeInterval>],
        speed: RecordingPlaybackSpeed,
        muteAudio: Bool,
        saveMode: RecordingTrimSaveMode
    ) {
        self.sourceURL = sourceURL
        self.trimStart = keptRanges.first?.lowerBound ?? 0
        self.trimEnd = keptRanges.last?.upperBound ?? 0
        self.keptRanges = keptRanges
        self.speed = speed
        self.muteAudio = muteAudio
        self.saveMode = saveMode
    }
}

/// 跨并发边界安全弱引用包装，防止 macOS 14/15 异步导出触发 Sendable 警告
private final class ExportSessionBox: @unchecked Sendable {
    weak var session: AVAssetExportSession?
    init(_ session: AVAssetExportSession?) {
        self.session = session
    }
}

/// 仅用于 macOS 14.x 兼容分支的旧异步导出封装（Swift 6 无警告隔离）
private final class LegacyExportErrorBox: @unchecked Sendable {
    var error: Error?
}

/// 录屏剪辑与变速导出器
final class ScreenRecordingVideoEditor: @unchecked Sendable {

    private struct LockState {
        var isExporting = false
        var isCancelled = false
        var isCommitting = false
        var activeSessionBox: ExportSessionBox?
        var activeTempURL: URL?
    }

    private let stateLock = OSAllocatedUnfairLock(initialState: LockState())

    /// 当前是否正在执行导出
    var isExporting: Bool {
        stateLock.withLock { $0.isExporting }
    }

    /// 取消当前正在进行的导出并删除未完成的隐藏临时文件（已进入原子提交阶段时不删文件）
    func cancel() {
        let (sessionBox, tempURL) = stateLock.withLock { st -> (ExportSessionBox?, URL?) in
            guard !st.isCommitting else { return (nil, nil) }
            st.isCancelled = true
            let box = st.activeSessionBox
            let url = st.activeTempURL
            st.activeSessionBox = nil
            return (box, url)
        }
        sessionBox?.session?.cancelExport()
        if let tempURL {
            try? FileManager.default.removeItem(at: tempURL)
        }
    }

    /// 执行剪辑与变速导出。
    /// - Parameters:
    ///   - request: 导出参数
    ///   - onProgress: 进度回调（0.0...1.0，主线程派发）
    ///   - onPrepareForOverwrite: 原子覆盖原文件前回调宿主解除播放占用
    ///   - onOverwriteAttempted: 标记已进入覆盖阶段，方便宿主在替换失败时恢复原文件播放
    func export(
        _ request: ScreenRecordingEditRequest,
        onProgress: (@MainActor @Sendable (Double) -> Void)? = nil,
        onPrepareForOverwrite: (@MainActor @Sendable () -> Void)? = nil,
        onOverwriteAttempted: (@MainActor @Sendable () -> Void)? = nil
    ) async throws -> RecordingEditExportResult {
        // 1. 单并发锁防连点
        let acquired = stateLock.withLock { st -> Bool in
            guard !st.isExporting else { return false }
            st.isExporting = true
            st.isCancelled = false
            st.isCommitting = false
            st.activeSessionBox = nil
            st.activeTempURL = nil
            return true
        }
        guard acquired else {
            throw ScreenRecordingEditError.exportBusy
        }

        defer {
            let leftover = stateLock.withLock { st -> URL? in
                let url = st.activeTempURL
                st.isExporting = false
                st.isCancelled = false
                st.isCommitting = false
                st.activeSessionBox = nil
                st.activeTempURL = nil
                return url
            }
            if let leftover, FileManager.default.fileExists(atPath: leftover.path) {
                try? FileManager.default.removeItem(at: leftover)
            }
        }

        let fm = FileManager.default
        let sourceURL = request.sourceURL

        // 2. 源可读性与磁盘可用空间校验
        guard fm.isReadableFile(atPath: sourceURL.path) else {
            throw ScreenRecordingEditError.sourceUnreadable
        }
        let sourceAttributes = try? fm.attributesOfItem(atPath: sourceURL.path)
        let sourceSizeBytes = (sourceAttributes?[.size] as? NSNumber)?.int64Value ?? 0
        guard sourceSizeBytes > 0 else {
            throw ScreenRecordingEditError.sourceUnreadable
        }

        let requiredBytes = ScreenRecordingEditPolicy.requiredDiskBytes(sourceFileSizeBytes: sourceSizeBytes)
        if let capValues = try? sourceURL.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let available = capValues.volumeAvailableCapacityForImportantUsage,
           available < requiredBytes {
            let requiredMB = max(1, Int((Double(requiredBytes) / (1024.0 * 1024.0)).rounded(.up)))
            throw ScreenRecordingEditError.insufficientDiskSpace(requiredMB: requiredMB)
        }

        // 3. 读取源资产信息并校验裁剪区间
        let sourceAsset = AVURLAsset(url: sourceURL)
        let sourceDurationTime: CMTime
        let allTracks: [AVAssetTrack]
        do {
            sourceDurationTime = try await sourceAsset.load(.duration)
            allTracks = try await sourceAsset.load(.tracks)
        } catch {
            throw ScreenRecordingEditError.sourceUnreadable
        }

        let sourceDuration = sourceDurationTime.seconds
        guard sourceDuration.isFinite, sourceDuration > 0 else {
            throw ScreenRecordingEditError.sourceUnreadable
        }
        guard let sourceVideoTrack = allTracks.first(where: { $0.mediaType == .video }) else {
            throw ScreenRecordingEditError.sourceUnreadable
        }
        let sourceAudioTrack = allTracks.first(where: { $0.mediaType == .audio })

        let effectiveRanges: [ClosedRange<TimeInterval>]
        if !request.keptRanges.isEmpty {
            let normalizedSegments = request.keptRanges.enumerated().compactMap { idx, range -> RecordingTimelineSegment? in
                guard range.lowerBound.isFinite, range.upperBound.isFinite else { return nil }
                let s = max(0, min(range.lowerBound, sourceDuration))
                let e = max(s, min(range.upperBound, sourceDuration))
                guard e - s >= 0.01 else { return nil }
                return RecordingTimelineSegment(id: idx + 1, start: s, end: e, isDeleted: false)
            }
            effectiveRanges = ScreenRecordingEditPolicy.keptRanges(
                segments: normalizedSegments,
                trimStart: 0,
                trimEnd: sourceDuration,
                duration: sourceDuration
            )
        } else {
            let clamped = ScreenRecordingEditPolicy.clampRange(
                start: request.trimStart,
                end: request.trimEnd,
                duration: sourceDuration,
                speed: request.speed.rawValue
            )
            effectiveRanges = clamped.end > clamped.start ? [clamped.start...clamped.end] : []
        }

        guard ScreenRecordingEditPolicy.validateKeptRanges(effectiveRanges, speed: request.speed.rawValue) else {
            throw ScreenRecordingEditError.emptySelection
        }

        let isHEVCSource = await Self.detectHEVCVideoTrack(sourceVideoTrack)
        let outputFileType = Self.outputFileType(for: sourceURL)
        let preferredPreset = await Self.chooseReencodePreset(
            for: sourceAsset,
            isHEVC: isHEVCSource,
            outputFileType: outputFileType
        )

        let strategy = ScreenRecordingEditPolicy.exportStrategy(
            keptRanges: effectiveRanges,
            speed: request.speed.rawValue,
            muteAudio: request.muteAudio
        )

        // 4. 导出到同目录隐藏临时文件（严格钳制 CMTime 边界防 timescale 舍入越界）
        let tempURL = ScreenRecordingEditPolicy.temporaryExportURL(for: sourceURL)
        registerActiveTempURL(tempURL)

        var exportedOK = false
        if strategy == .passthroughTailOnly, let onlyRange = effectiveRanges.first {
            let endCM = CMTimeMinimum(sourceDurationTime, CMTime(seconds: onlyRange.upperBound, preferredTimescale: 600))
            if endCM.seconds > 0.05 {
                do {
                    try await exportPassthrough(
                        asset: sourceAsset,
                        timeRange: CMTimeRangeFromTimeToTime(start: .zero, end: endCM),
                        outputURL: tempURL,
                        fileType: outputFileType,
                        onProgress: onProgress
                    )
                    exportedOK = true
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // Passthrough 失败：清掉临时文件并自动回退硬编一次
                    try? fm.removeItem(at: tempURL)
                    guard !isCancelledNow() && !Task.isCancelled else {
                        throw CancellationError()
                    }
                }
            }
        }

        if !exportedOK {
            try await exportReencode(
                sourceAsset: sourceAsset,
                sourceDurationTime: sourceDurationTime,
                sourceVideoTrack: sourceVideoTrack,
                sourceAudioTrack: sourceAudioTrack,
                keptRanges: effectiveRanges,
                speed: request.speed,
                muteAudio: request.muteAudio,
                presetName: preferredPreset,
                outputURL: tempURL,
                fileType: outputFileType,
                onProgress: onProgress
            )
        }

        guard !isCancelledNow() && !Task.isCancelled else {
            try? fm.removeItem(at: tempURL)
            throw CancellationError()
        }

        // 5. 校验新生成的文件：可读、size > 0、duration > 0、至少含 1 条视频轨
        let validated = try await Self.validateExportedFile(at: tempURL)

        // 6. 落盘（另存新文件 vs 原子覆盖原文件）
        switch request.saveMode {
        case .saveAsNew:
            guard let committedURL = takeTempURLForCommit() else {
                throw CancellationError()
            }
            let dirURL = sourceURL.deletingLastPathComponent()
            let existingNames = Set((try? fm.contentsOfDirectory(atPath: dirURL.path)) ?? [])
            let didTrim = ScreenRecordingEditPolicy.hasChanges(
                keptRanges: effectiveRanges,
                duration: sourceDuration,
                speed: 1.0,
                muteAudio: false
            )
            let destURL = ScreenRecordingEditPolicy.uniqueSaveAsURL(
                for: sourceURL,
                didTrim: didTrim,
                speed: request.speed.rawValue,
                existingNames: existingNames
            )
            do {
                try fm.moveItem(at: committedURL, to: destURL)
            } catch {
                try? fm.removeItem(at: committedURL)
                throw ScreenRecordingEditError.exportFailed(error.localizedDescription)
            }
            if let onProgress { await onProgress(1.0) }
            return RecordingEditExportResult(
                fileURL: destURL,
                duration: validated.duration,
                fileSizeBytes: validated.fileSizeBytes,
                pixelWidth: validated.pixelWidth,
                pixelHeight: validated.pixelHeight,
                didOverwriteOriginal: false
            )

        case .overwriteOriginal:
            if let onOverwriteAttempted {
                await onOverwriteAttempted()
            }
            if let onPrepareForOverwrite {
                await onPrepareForOverwrite()
            }
            // 给 AVPlayer/ImageGenerator 释放文件句柄留出极短让步时间
            try await Task.sleep(nanoseconds: 25_000_000)

            // 锁内原子取出并标记 isCommitting = true，杜绝 cancel() 与 replaceItemAt 竞态
            guard !Task.isCancelled, let committedURL = takeTempURLForCommit() else {
                throw CancellationError()
            }

            do {
                _ = try fm.replaceItemAt(
                    sourceURL,
                    withItemAt: committedURL,
                    backupItemName: nil,
                    options: []
                )
            } catch {
                try? fm.removeItem(at: committedURL)
                throw ScreenRecordingEditError.overwriteFailed(error.localizedDescription)
            }
            if let onProgress { await onProgress(1.0) }
            return RecordingEditExportResult(
                fileURL: sourceURL,
                duration: validated.duration,
                fileSizeBytes: validated.fileSizeBytes,
                pixelWidth: validated.pixelWidth,
                pixelHeight: validated.pixelHeight,
                didOverwriteOriginal: true
            )
        }
    }

    // MARK: - Passthrough（仅切尾部且 1x 有声）

    private func exportPassthrough(
        asset: AVURLAsset,
        timeRange: CMTimeRange,
        outputURL: URL,
        fileType: AVFileType,
        onProgress: (@MainActor @Sendable (Double) -> Void)?
    ) async throws {
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
            throw ScreenRecordingEditError.exportFailed("无法创建无损导出会话")
        }
        session.timeRange = timeRange
        session.shouldOptimizeForNetworkUse = true
        try await runExportSession(
            session,
            outputURL: outputURL,
            fileType: fileType,
            onProgress: onProgress
        )
    }

    // MARK: - Reencode（切开头 / 删中间 / 变速 / 静音统一硬编路径，保持多段音画绝对同步）

    private func exportReencode(
        sourceAsset: AVURLAsset,
        sourceDurationTime: CMTime,
        sourceVideoTrack: AVAssetTrack,
        sourceAudioTrack: AVAssetTrack?,
        keptRanges: [ClosedRange<TimeInterval>],
        speed: RecordingPlaybackSpeed,
        muteAudio: Bool,
        presetName: String,
        outputURL: URL,
        fileType: AVFileType,
        onProgress: (@MainActor @Sendable (Double) -> Void)?
    ) async throws {
        let composition = AVMutableComposition()
        guard let compVideoTrack = composition.addMutableTrack(
            withMediaType: .video,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ) else {
            throw ScreenRecordingEditError.exportFailed("无法创建视频轨道")
        }

        let preferredTransform = (try? await sourceVideoTrack.load(.preferredTransform)) ?? .identity
        compVideoTrack.preferredTransform = preferredTransform

        // 无音轨或开启静音时不创建音轨
        let compAudioTrack: AVMutableCompositionTrack? = (!muteAudio && sourceAudioTrack != nil)
            ? composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
            : nil

        let videoSourceTimeRange: CMTimeRange? = try? await sourceVideoTrack.load(.timeRange)
        let videoStartBound: CMTime = if let vRange = videoSourceTimeRange, vRange.isValid {
            CMTimeMaximum(.zero, vRange.start)
        } else {
            .zero
        }
        let videoEndBound: CMTime = if let vRange = videoSourceTimeRange, vRange.isValid {
            CMTimeMinimum(sourceDurationTime, vRange.end)
        } else {
            sourceDurationTime
        }

        let audioSourceTimeRange: CMTimeRange? = if let audioTrack = sourceAudioTrack {
            try? await audioTrack.load(.timeRange)
        } else {
            nil
        }

        // 以视频轨道 cursor 为唯一时间真源逐段拼接，杜绝累积音画漂移
        var cursor = CMTime.zero
        for range in keptRanges {
            let segStart = CMTimeMaximum(videoStartBound, CMTime(seconds: range.lowerBound, preferredTimescale: 600))
            let segEnd = CMTimeMinimum(videoEndBound, CMTime(seconds: range.upperBound, preferredTimescale: 600))
            guard CMTimeCompare(segEnd, segStart) > 0 else { continue }

            let segRange = CMTimeRangeFromTimeToTime(start: segStart, end: segEnd)
            do {
                try compVideoTrack.insertTimeRange(segRange, of: sourceVideoTrack, at: cursor)
            } catch {
                throw ScreenRecordingEditError.exportFailed(error.localizedDescription)
            }

            let newCursor = compVideoTrack.timeRange.end
            let actualVideoSegDuration = CMTimeSubtract(newCursor, cursor)
            guard CMTimeCompare(actualVideoSegDuration, .zero) > 0 else { continue }

            if let compAudioTrack, let audioTrack = sourceAudioTrack {
                let clampedAudioEndByVideo = CMTimeMinimum(segEnd, CMTimeAdd(segStart, actualVideoSegDuration))
                let clampedAudioEnd: CMTime
                if let audioRange = audioSourceTimeRange, audioRange.isValid {
                    clampedAudioEnd = CMTimeMinimum(clampedAudioEndByVideo, audioRange.end)
                } else {
                    clampedAudioEnd = clampedAudioEndByVideo
                }

                if CMTimeCompare(clampedAudioEnd, segStart) > 0 {
                    let audioSegRange = CMTimeRangeFromTimeToTime(start: segStart, end: clampedAudioEnd)
                    try? compAudioTrack.insertTimeRange(audioSegRange, of: audioTrack, at: cursor)
                    // 若编码帧边界导致音频略微越过视频段尾，裁剪多余部分以保持下段严格对齐 cursor
                    let audioTrackEnd = compAudioTrack.timeRange.end
                    if CMTimeCompare(audioTrackEnd, newCursor) > 0 {
                        compAudioTrack.removeTimeRange(CMTimeRangeFromTimeToTime(start: newCursor, end: audioTrackEnd))
                    }
                }
            }

            cursor = newCursor
        }

        guard CMTimeCompare(cursor, .zero) > 0 else {
            throw ScreenRecordingEditError.emptySelection
        }

        // 倍速缩放（以实际 composition.duration 为源区间，杜绝 timescale: 600 舍入误差）
        let actualDuration = composition.duration
        if abs(speed.rawValue - 1.0) > 0.001, actualDuration.isNumeric, actualDuration.seconds > 0 {
            let scaledSeconds = max(0.1, actualDuration.seconds / speed.rawValue)
            let scaledDuration = CMTime(seconds: scaledSeconds, preferredTimescale: 600)
            composition.scaleTimeRange(
                CMTimeRange(start: .zero, duration: actualDuration),
                toDuration: scaledDuration
            )
        }

        // 钳制输出帧率上限 60fps，杜绝 60fps × 4x = 240fps
        let nominalFPS = Double((try? await sourceVideoTrack.load(.nominalFrameRate)) ?? 30)
        let clampedFPS = ScreenRecordingEditPolicy.clampedOutputFPS(sourceFPS: nominalFPS)
        let videoComposition: AVMutableVideoComposition
        do {
            videoComposition = try await AVMutableVideoComposition.videoComposition(withPropertiesOf: composition)
        } catch {
            throw ScreenRecordingEditError.exportFailed(error.localizedDescription)
        }
        videoComposition.sourceTrackIDForFrameTiming = kCMPersistentTrackID_Invalid
        videoComposition.frameDuration = CMTime(value: 1, timescale: Int32(clampedFPS))

        guard let session = AVAssetExportSession(asset: composition, presetName: presetName)
            ?? AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality) else {
            throw ScreenRecordingEditError.exportFailed("无法创建编码导出会话")
        }
        session.videoComposition = videoComposition
        session.audioTimePitchAlgorithm = .timeDomain
        session.shouldOptimizeForNetworkUse = true

        try await runExportSession(
            session,
            outputURL: outputURL,
            fileType: fileType,
            onProgress: onProgress
        )
    }

    // MARK: - 跨版本零警告执行 AVAssetExportSession

    private func runExportSession(
        _ session: AVAssetExportSession,
        outputURL: URL,
        fileType: AVFileType,
        onProgress: (@MainActor @Sendable (Double) -> Void)?
    ) async throws {
        if isCancelledNow() || Task.isCancelled {
            throw CancellationError()
        }
        let box = ExportSessionBox(session)
        stateLock.withLock { st in
            st.activeSessionBox = box
        }
        defer {
            stateLock.withLock { st in
                if st.activeSessionBox === box {
                    st.activeSessionBox = nil
                }
            }
        }
        let progressTask: Task<Void, Never>? = onProgress.map { handler in
            Task.detached(priority: .utility) {
                while !Task.isCancelled {
                    guard let current = box.session else { break }
                    let p = max(0.0, min(0.99, Double(current.progress)))
                    await handler(p)
                    try? await Task.sleep(nanoseconds: 120_000_000)
                }
            }
        }
        defer { progressTask?.cancel() }

        if #available(macOS 15.0, *) {
            do {
                try await session.export(to: outputURL, as: fileType)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if isCancelledNow() || Task.isCancelled {
                    throw CancellationError()
                }
                throw ScreenRecordingEditError.exportFailed(error.localizedDescription)
            }
        } else {
            try await runLegacyExportSession(session, box: box, outputURL: outputURL, fileType: fileType)
        }
    }

    @available(macOS, introduced: 14.0, deprecated: 15.0, message: "macOS 14.x 兼容导出分支")
    private func runLegacyExportSession(
        _ session: AVAssetExportSession,
        box: ExportSessionBox,
        outputURL: URL,
        fileType: AVFileType
    ) async throws {
        session.outputURL = outputURL
        session.outputFileType = fileType

        let errBox = LegacyExportErrorBox()
        let resumeLock = NSLock()
        var didResume = false
        nonisolated(unsafe) let strongSession = session
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                strongSession.exportAsynchronously {
                    resumeLock.lock()
                    guard !didResume else {
                        resumeLock.unlock()
                        return
                    }
                    didResume = true
                    resumeLock.unlock()
                    switch strongSession.status {
                    case .completed:
                        continuation.resume(returning: ())
                    case .cancelled:
                        continuation.resume(throwing: CancellationError())
                    default:
                        errBox.error = strongSession.error
                        let msg = errBox.error?.localizedDescription ?? "导出中断"
                        continuation.resume(throwing: ScreenRecordingEditError.exportFailed(msg))
                    }
                }
            }
        } onCancel: {
            box.session?.cancelExport()
        }
    }

    // MARK: - 辅助校验与元数据读取

    private struct ValidatedVideoMeta {
        let duration: TimeInterval
        let fileSizeBytes: Int64
        let pixelWidth: Int
        let pixelHeight: Int
    }

    private static func validateExportedFile(at url: URL) async throws -> ValidatedVideoMeta {
        let fm = FileManager.default
        guard fm.isReadableFile(atPath: url.path) else {
            throw ScreenRecordingEditError.validationFailed("无法读取新文件")
        }
        let attrs = try? fm.attributesOfItem(atPath: url.path)
        let sizeBytes = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        guard sizeBytes > 0 else {
            throw ScreenRecordingEditError.validationFailed("导出文件为空")
        }

        let asset = AVURLAsset(url: url)
        let durationCM: CMTime
        let tracks: [AVAssetTrack]
        do {
            durationCM = try await asset.load(.duration)
            tracks = try await asset.load(.tracks)
        } catch {
            throw ScreenRecordingEditError.validationFailed("导出文件结构损坏")
        }

        let dur = durationCM.seconds
        guard dur.isFinite, dur > 0 else {
            throw ScreenRecordingEditError.validationFailed("导出视频时长无效")
        }
        guard let vTrack = tracks.first(where: { $0.mediaType == .video }) else {
            throw ScreenRecordingEditError.validationFailed("导出文件缺少视频轨道")
        }

        let naturalSize = (try? await vTrack.load(.naturalSize)) ?? .zero
        let transform = (try? await vTrack.load(.preferredTransform)) ?? .identity
        let transformed = naturalSize.applying(transform)
        let width = max(2, Int(abs(transformed.width).rounded()))
        let height = max(2, Int(abs(transformed.height).rounded()))

        return ValidatedVideoMeta(
            duration: dur,
            fileSizeBytes: sizeBytes,
            pixelWidth: width,
            pixelHeight: height
        )
    }

    private static func detectHEVCVideoTrack(_ track: AVAssetTrack) async -> Bool {
        guard let descriptions = try? await track.load(.formatDescriptions) else {
            return false
        }
        for desc in descriptions {
            if CMFormatDescriptionGetMediaSubType(desc) == kCMVideoCodecType_HEVC {
                return true
            }
        }
        return false
    }

    private static func chooseReencodePreset(
        for asset: AVAsset,
        isHEVC: Bool,
        outputFileType: AVFileType
    ) async -> String {
        if isHEVC {
            let ok = await AVAssetExportSession.compatibility(
                ofExportPreset: AVAssetExportPresetHEVCHighestQuality,
                with: asset,
                outputFileType: outputFileType
            )
            if ok {
                return AVAssetExportPresetHEVCHighestQuality
            }
        }
        return AVAssetExportPresetHighestQuality
    }

    private static func outputFileType(for url: URL) -> AVFileType {
        switch url.pathExtension.lowercased() {
        case "mov": return .mov
        default: return .mp4
        }
    }

    private func registerActiveTempURL(_ url: URL) {
        stateLock.withLock { st in
            st.activeTempURL = url
        }
    }

    /// 在原子提交（moveItem / replaceItemAt）前锁内取出并清空 activeTempURL，标记 isCommitting 防止 cancel() 竞态误删
    private func takeTempURLForCommit() -> URL? {
        stateLock.withLock { st in
            guard !st.isCancelled, let url = st.activeTempURL else { return nil }
            st.isCommitting = true
            st.activeTempURL = nil
            return url
        }
    }

    private func isCancelledNow() -> Bool {
        stateLock.withLock { $0.isCancelled }
    }
}
