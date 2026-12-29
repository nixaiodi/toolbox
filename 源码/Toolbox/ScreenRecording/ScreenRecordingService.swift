// Copyright 2026 Toolbox. All rights reserved.
//
// ScreenRecordingService.swift
// 会话期录屏引擎（纯 Apple 公开 API：ScreenCaptureKit + AVAssetWriter + CoreMedia）：
// - 平时不实例化，启动录制时创建，结束/取消后立即销毁并主动释放空闲内存页
// - 默认 H.265 (HEVC) 硬编 + MP4 + 60fps，免驱动系统内录音频（严守 R4，不触碰麦克风/摄像头权限）
// - 音视频双轨共享 PauseOffsetClock，暂停/恢复后 PTS 连续单调递增、音画不漂移

import AppKit
import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Darwin
import Foundation
import ScreenCaptureKit
import VideoToolbox

enum ScreenRecordingError: LocalizedError {
    case displayNotFound(CGDirectDisplayID)
    case windowNotFound(CGWindowID)
    case cannotCreateDirectory(String)
    case writerSetupFailed(String)
    case noFramesCaptured
    case streamFailed(String)

    var errorDescription: String? {
        switch self {
        case .displayNotFound(let id):
            return "未找到目标显示器（id=\(id)）"
        case .windowNotFound:
            return "目标窗口已关闭或不可录制"
        case .cannotCreateDirectory(let path):
            return "无法创建录屏保存目录：\(path)"
        case .writerSetupFailed(let reason):
            return "编码器初始化失败：\(reason)"
        case .noFramesCaptured:
            return "未捕获到有效画面帧，已取消保存"
        case .streamFailed(let reason):
            return "录制中断：\(reason)"
        }
    }
}

/// SCStream 输出代理（无强引用环）
private final class RecordingStreamReceiver: NSObject, SCStreamOutput, SCStreamDelegate {
    var onSampleBuffer: ((CMSampleBuffer, SCStreamOutputType) -> Void)?
    var onStopWithError: ((Error) -> Void)?

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        onSampleBuffer?(sampleBuffer, type)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onStopWithError?(error)
    }
}

/// 会话期录屏服务
final class ScreenRecordingService: @unchecked Sendable {

    /// 录制过程中流被系统或窗口关闭意外终止时回调（主线程）
    var onUnexpectedStop: ((Error) -> Void)?
    var onLog: ((String) -> Void)?

    private let writerQueue = DispatchQueue(label: "com.toolbox.screenrecording.writer", qos: .userInitiated)

    // 以下状态仅在 writerQueue 上读写
    private var stream: SCStream?
    private var receiver: RecordingStreamReceiver?
    private var assetWriter: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var audioInput: AVAssetWriterInput?
    private var outputURL: URL?
    private var pixelWidth: Int = 0
    private var pixelHeight: Int = 0
    private var pauseClock = PauseOffsetClock()
    private var lastRawVideoPTS: CMTime?
    private var sessionStarted = false
    private var hasWrittenVideoFrame = false
    private var isStopping = false
    private var didFinishWriting = false
    private var streamStoppedByUser = false
    private var recordingStartWallTime: CFAbsoluteTime?
    private var pausedWallAccumulated: TimeInterval = 0
    private var pauseWallStart: CFAbsoluteTime?
    private var recordedAudioEnabled = false
    private var isSingleWindowTarget = false
    private var audioCallbacks = 0
    private var audioAppended = 0
    private var audioDropped = 0
    private var audioPeak: Float = 0
    private var audioFormatSummary: String = "none"
    private var loggedFirstAppendFailure = false

    // MARK: - 启动与控制

    func start(
        target: RecordingTarget,
        config: RecordingConfig,
        excludedOverlayWindowNumbers: [Int] = []
    ) async throws -> URL {
        // 1. 解析并创建输出目录
        let moviesDir = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Movies", isDirectory: true)
        let dirURL = ScreenRecordingPolicy.resolveOutputDirectory(
            customPath: config.outputDirectoryPath,
            moviesDirectory: moviesDir
        )
        do {
            try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        } catch {
            throw ScreenRecordingError.cannotCreateDirectory(dirURL.path)
        }

        let existingNames = Set((try? FileManager.default.contentsOfDirectory(atPath: dirURL.path)) ?? [])
        let fileName = ScreenRecordingPolicy.uniqueOutputFileName(
            baseName: ScreenRecordingPolicy.defaultBaseFileName(),
            fileExtension: config.container.fileExtension,
            existingNames: existingNames
        )
        let destURL = dirURL.appendingPathComponent(fileName)

        // 2. 按需拉取当前可共享内容（不缓存，随本会话结束释放）
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let (filter, streamConfig, outW, outH) = try buildFilterAndConfig(
            content: content,
            target: target,
            config: config,
            excludedOverlayWindowNumbers: excludedOverlayWindowNumbers
        )

        // 3. 初始化 AVAssetWriter（仅视频 + 可选系统音频，0 麦克风）
        let fileType: AVFileType = config.container == .mp4 ? .mp4 : .mov
        let writer: AVAssetWriter
        do {
            writer = try AVAssetWriter(outputURL: destURL, fileType: fileType)
        } catch {
            throw ScreenRecordingError.writerSetupFailed(error.localizedDescription)
        }
        writer.shouldOptimizeForNetworkUse = true

        let bitrate = ScreenRecordingPolicy.estimatedBitrate(
            width: outW,
            height: outH,
            fps: config.frameRate.rawValue,
            qualityMultiplier: config.quality.multiplier,
            isHEVC: config.codec.isHEVC
        )
        var compressionProps: [String: Any] = [
            AVVideoAverageBitRateKey: bitrate,
            AVVideoExpectedSourceFrameRateKey: config.frameRate.rawValue,
            AVVideoMaxKeyFrameIntervalKey: config.frameRate.rawValue * 2,
        ]
        if config.codec == .h264 {
            compressionProps[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel
        }
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: config.codec.isHEVC ? AVVideoCodecType.hevc : AVVideoCodecType.h264,
            AVVideoWidthKey: outW,
            AVVideoHeightKey: outH,
            AVVideoCompressionPropertiesKey: compressionProps,
        ]
        let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        vInput.expectsMediaDataInRealTime = true
        guard writer.canAdd(vInput) else {
            throw ScreenRecordingError.writerSetupFailed("无法添加视频轨道")
        }
        writer.add(vInput)

        var aInput: AVAssetWriterInput?
        if config.recordSystemAudio {
            var stereoLayout = AudioChannelLayout(
                mChannelLayoutTag: kAudioChannelLayoutTag_Stereo,
                mChannelBitmap: AudioChannelBitmap(rawValue: 0),
                mNumberChannelDescriptions: 0,
                mChannelDescriptions: AudioChannelDescription(
                    mChannelLabel: AudioChannelLabel(kAudioChannelLabel_Unknown),
                    mChannelFlags: AudioChannelFlags(rawValue: 0),
                    mCoordinates: (0, 0, 0)
                )
            )
            let layoutData = Data(bytes: &stereoLayout, count: MemoryLayout<AudioChannelLayout>.size)
            let audioSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2,
                AVChannelLayoutKey: layoutData,
                AVEncoderBitRateKey: 192_000,
            ]
            let candidate = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            candidate.expectsMediaDataInRealTime = true
            if writer.canAdd(candidate) {
                writer.add(candidate)
                aInput = candidate
            }
        }

        guard writer.startWriting() else {
            let msg = writer.error?.localizedDescription ?? "未知写入错误"
            try? FileManager.default.removeItem(at: destURL)
            throw ScreenRecordingError.writerSetupFailed(msg)
        }

        // 4. 创建并启动 SCStream（音视频共用 writerQueue 同步消费，避免跨队列异步传递导致底层缓冲失效）
        let recv = RecordingStreamReceiver()
        recv.onSampleBuffer = { [weak self] sampleBuffer, type in
            guard let self else { return }
            autoreleasepool {
                self.handleSampleBufferLocked(sampleBuffer, type: type)
            }
        }
        recv.onStopWithError = { [weak self] error in
            guard let self else { return }
            let shouldNotify: Bool = self.writerQueue.sync {
                guard !self.streamStoppedByUser, !self.isStopping else { return false }
                self.isStopping = true
                return true
            }
            if shouldNotify {
                self.onLog?("SCStream 意外停止：\(error.localizedDescription)")
                DispatchQueue.main.async {
                    self.onUnexpectedStop?(error)
                }
            }
        }

        let scStream = SCStream(filter: filter, configuration: streamConfig, delegate: recv)
        try scStream.addStreamOutput(recv, type: .screen, sampleHandlerQueue: writerQueue)
        if config.recordSystemAudio {
            try scStream.addStreamOutput(recv, type: .audio, sampleHandlerQueue: writerQueue)
        }

        let singleWindow: Bool
        if case .window = target { singleWindow = true } else { singleWindow = false }

        writerQueue.sync {
            self.stream = scStream
            self.receiver = recv
            self.assetWriter = writer
            self.videoInput = vInput
            self.audioInput = aInput
            self.outputURL = destURL
            self.pixelWidth = outW
            self.pixelHeight = outH
            self.pauseClock.reset()
            self.lastRawVideoPTS = nil
            self.sessionStarted = false
            self.hasWrittenVideoFrame = false
            self.isStopping = false
            self.didFinishWriting = false
            self.streamStoppedByUser = false
            self.recordingStartWallTime = CFAbsoluteTimeGetCurrent()
            self.pausedWallAccumulated = 0
            self.pauseWallStart = nil
            self.recordedAudioEnabled = config.recordSystemAudio
            self.isSingleWindowTarget = singleWindow
            self.audioCallbacks = 0
            self.audioAppended = 0
            self.audioDropped = 0
            self.audioPeak = 0
            self.audioFormatSummary = "none"
            self.loggedFirstAppendFailure = false
        }

        do {
            try await scStream.startCapture()
        } catch {
            writerQueue.sync {
                self.streamStoppedByUser = true
                self.isStopping = true
            }
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: destURL)
            releaseResources()
            throw ScreenRecordingError.streamFailed(error.localizedDescription)
        }

        onLog?("录屏已开始：\(outW)x\(outH) \(config.codec.shortName) \(config.frameRate.rawValue)fps \(config.container.displayName) audio=\(config.recordSystemAudio) -> \(destURL.lastPathComponent)")
        return destURL
    }

    func pause() {
        writerQueue.async {
            guard !self.isStopping, !self.pauseClock.isPaused else { return }
            self.pauseClock.pause()
            if let last = self.lastRawVideoPTS {
                self.pauseClock.recordPauseAnchorIfNeeded(last)
            }
            self.pauseWallStart = CFAbsoluteTimeGetCurrent()
        }
    }

    func resume() {
        writerQueue.async {
            guard !self.isStopping, self.pauseClock.isPaused else { return }
            self.pauseClock.resume()
            if let start = self.pauseWallStart {
                self.pausedWallAccumulated += max(0, CFAbsoluteTimeGetCurrent() - start)
                self.pauseWallStart = nil
            }
        }
    }

    var currentElapsedSeconds: TimeInterval {
        writerQueue.sync {
            guard let start = recordingStartWallTime else { return 0 }
            let extraPause = pauseWallStart.map { max(0, CFAbsoluteTimeGetCurrent() - $0) } ?? 0
            return max(0, CFAbsoluteTimeGetCurrent() - start - pausedWallAccumulated - extraPause)
        }
    }

    /// 停止并完整收尾写入文件；若没有有效视频帧则会清理空文件并抛出错误。
    func stopAndFinalize(unexpected: Bool = false, notice: String? = nil) async throws -> RecordingCompletedResult {
        let snapshot: (SCStream?, URL?, Int, Int, Bool, TimeInterval) = writerQueue.sync {
            self.streamStoppedByUser = true
            self.isStopping = true
            if let ps = self.pauseWallStart {
                self.pausedWallAccumulated += max(0, CFAbsoluteTimeGetCurrent() - ps)
                self.pauseWallStart = nil
            }
            let elapsed = self.recordingStartWallTime.map { max(0, CFAbsoluteTimeGetCurrent() - $0 - self.pausedWallAccumulated) } ?? 0
            return (self.stream, self.outputURL, self.pixelWidth, self.pixelHeight, self.hasWrittenVideoFrame, elapsed)
        }

        let (scStream, url, w, h, hasFrames, elapsed) = snapshot
        if let scStream {
            try? await scStream.stopCapture()
        }

        guard let url else {
            releaseResources()
            throw ScreenRecordingError.noFramesCaptured
        }

        // 确保未写过任何帧时不卡死在 finishWriting
        if !hasFrames {
            writerQueue.sync {
                self.assetWriter?.cancelWriting()
            }
            try? FileManager.default.removeItem(at: url)
            releaseResources()
            throw ScreenRecordingError.noFramesCaptured
        }

        let didWrite = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            writerQueue.async {
                guard !self.didFinishWriting, let writer = self.assetWriter else {
                    continuation.resume(returning: self.assetWriter != nil)
                    return
                }
                self.didFinishWriting = true
                self.videoInput?.markAsFinished()
                self.audioInput?.markAsFinished()
                writer.finishWriting {
                    continuation.resume(returning: true)
                }
            }
        }
        guard didWrite else {
            releaseResources()
            throw ScreenRecordingError.noFramesCaptured
        }

        let attrs = (try? FileManager.default.attributesOfItem(atPath: url.path)) ?? [:]
        let fileSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let audioDiag: (Bool, Bool, Int, Int, Int, Float, String) = writerQueue.sync {
            (self.recordedAudioEnabled, self.isSingleWindowTarget, self.audioCallbacks, self.audioAppended, self.audioDropped, self.audioPeak, self.audioFormatSummary)
        }
        releaseResources()

        onLog?("录屏已保存：\(url.lastPathComponent) 时长=\(ScreenRecordingPolicy.formatDuration(elapsed)) 大小=\(ScreenRecordingPolicy.formatFileSize(fileSize)) | audio(on=\(audioDiag.0), cb=\(audioDiag.2), ok=\(audioDiag.3), drop=\(audioDiag.4), peak=\(String(format: "%.4f", audioDiag.5)), fmt=\(audioDiag.6))")

        var finalNotice = notice
        if finalNotice == nil, audioDiag.0 {
            if audioDiag.2 == 0 {
                finalNotice = "未收到系统音频流，请检查「系统设置 → 隐私与安全性 → 录屏与系统音频录制」"
            } else if audioDiag.5 < 0.0005 {
                finalNotice = audioDiag.1
                    ? "提示：单窗口模式仅录该窗口声音，本次录到静音"
                    : "提示：录制期间未检测到系统音频输出（静音）"
            }
        }
        return RecordingCompletedResult(
            fileURL: url,
            duration: elapsed,
            fileSizeBytes: fileSize,
            pixelWidth: w,
            pixelHeight: h,
            stoppedUnexpectedly: unexpected,
            notice: finalNotice
        )
    }

    /// 取消录制并删除临时文件。
    func cancelAndDiscard() async {
        let snapshot: (SCStream?, AVAssetWriter?, URL?) = writerQueue.sync {
            self.streamStoppedByUser = true
            self.isStopping = true
            self.didFinishWriting = true
            return (self.stream, self.assetWriter, self.outputURL)
        }
        if let scStream = snapshot.0 {
            try? await scStream.stopCapture()
        }
        snapshot.1?.cancelWriting()
        if let url = snapshot.2 {
            try? FileManager.default.removeItem(at: url)
        }
        releaseResources()
        onLog?("录屏已取消并清理临时文件")
    }

    /// 进程退出或 SIGTERM 前的有界同步收尾，避免 MP4 缺失索引损坏。
    func finishSynchronouslyForTermination(timeout: TimeInterval = 1.8) {
        let snapshot: (SCStream?, AVAssetWriter?, AVAssetWriterInput?, AVAssetWriterInput?, URL?, Bool) = writerQueue.sync {
            self.streamStoppedByUser = true
            self.isStopping = true
            if self.didFinishWriting {
                return (nil, nil, nil, nil, nil, false)
            }
            self.didFinishWriting = true
            return (self.stream, self.assetWriter, self.videoInput, self.audioInput, self.outputURL, self.hasWrittenVideoFrame)
        }
        guard let writer = snapshot.1 else {
            releaseResources()
            return
        }
        if let scStream = snapshot.0 {
            let stopSem = DispatchSemaphore(value: 0)
            Task {
                try? await scStream.stopCapture()
                stopSem.signal()
            }
            _ = stopSem.wait(timeout: .now() + 0.5)
        }
        if !snapshot.5 {
            writer.cancelWriting()
            if let url = snapshot.4 { try? FileManager.default.removeItem(at: url) }
            releaseResources()
            return
        }
        let sem = DispatchSemaphore(value: 0)
        snapshot.2?.markAsFinished()
        snapshot.3?.markAsFinished()
        writer.finishWriting {
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + timeout)
        releaseResources()
    }

    // MARK: - 内部采样与资源构建

    private func handleSampleBufferLocked(_ sampleBuffer: CMSampleBuffer, type: SCStreamOutputType) {
        guard !isStopping, CMSampleBufferDataIsReady(sampleBuffer),
              let writer = assetWriter else { return }
        if writer.status != .writing { return }

        let isVideo = (type == .screen)
        if isVideo {
            // 严格过滤非 .complete 帧（防止 idle/blank/suspended 帧破坏画面）
            guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
                  let statusRaw = attachments.first?[.status] as? Int,
                  ScreenRecordingPolicy.shouldProcessSampleFrame(statusRawValue: statusRaw) else {
                return
            }
        } else {
            audioCallbacks += 1
            if audioFormatSummary == "none", let fmtDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
               let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fmtDesc)?.pointee {
                audioFormatSummary = String(format: "%.0fHz/%dch/bits=%d/flags=0x%x", asbd.mSampleRate, asbd.mChannelsPerFrame, asbd.mBitsPerChannel, asbd.mFormatFlags)
            }
            updateAudioPeakLocked(sampleBuffer)
            if !sessionStarted {
                // 音频不能先于视频启动 session，避免无视频或静音死等
                audioDropped += 1
                return
            }
        }

        let rawPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        if isVideo, rawPTS.isNumeric {
            lastRawVideoPTS = rawPTS
        }
        guard let adjustedPTS = pauseClock.adjustTimestamp(rawPTS, isVideo: isVideo) else {
            if !isVideo { audioDropped += 1 }
            return
        }

        if isVideo && !sessionStarted {
            writer.startSession(atSourceTime: adjustedPTS)
            sessionStarted = true
        }

        let targetInput = isVideo ? videoInput : audioInput
        guard let input = targetInput, input.isReadyForMoreMediaData else {
            if !isVideo { audioDropped += 1 }
            return
        }

        let bufferToAppend: CMSampleBuffer
        if CMTimeCompare(adjustedPTS, rawPTS) == 0 {
            bufferToAppend = sampleBuffer
        } else if let retimed = Self.retimeSampleBuffer(sampleBuffer, newPTS: adjustedPTS) {
            bufferToAppend = retimed
        } else {
            if !isVideo { audioDropped += 1 }
            return
        }

        if input.append(bufferToAppend) {
            if isVideo {
                hasWrittenVideoFrame = true
            } else {
                audioAppended += 1
            }
        } else {
            if !isVideo { audioDropped += 1 }
            if !loggedFirstAppendFailure {
                loggedFirstAppendFailure = true
                onLog?("写入样本失败(isVideo=\(isVideo))：status=\(writer.status.rawValue) err=\(writer.error?.localizedDescription ?? "none")")
            }
        }
    }

    /// 轻量扫描音频缓冲峰值（仅用于排查系统音频是否静音，几乎零开销）
    private func updateAudioPeakLocked(_ sampleBuffer: CMSampleBuffer) {
        guard let fmtDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fmtDesc)?.pointee,
              (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0,
              asbd.mBitsPerChannel == 32,
              let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else {
            return
        }
        var length = 0
        var pointer: UnsafeMutablePointer<Int8>?
        let status = CMBlockBufferGetDataPointer(blockBuffer, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &pointer)
        guard status == kCMBlockBufferNoErr, let ptr = pointer, length >= 4 else { return }
        let count = length / 4
        let step = max(1, count / 128) // 抽样 128 点，单次耗时 < 1 微秒
        let floats = ptr.withMemoryRebound(to: Float.self, capacity: count) { $0 }
        var localMax = audioPeak
        var i = 0
        while i < count {
            let v = abs(floats[i])
            if v.isFinite, v > localMax {
                localMax = v
            }
            i += step
        }
        audioPeak = localMax
    }

    private static func retimeSampleBuffer(_ sampleBuffer: CMSampleBuffer, newPTS: CMTime) -> CMSampleBuffer? {
        var count: CMItemCount = 0
        guard CMSampleBufferGetSampleTimingInfoArray(sampleBuffer, entryCount: 0, arrayToFill: nil, entriesNeededOut: &count) == noErr,
              count > 0 else {
            return nil
        }
        var timings = [CMSampleTimingInfo](repeating: CMSampleTimingInfo(), count: count)
        guard CMSampleBufferGetSampleTimingInfoArray(sampleBuffer, entryCount: count, arrayToFill: &timings, entriesNeededOut: &count) == noErr else {
            return nil
        }
        let originalPTS = timings[0].presentationTimeStamp
        let delta = CMTimeSubtract(newPTS, originalPTS)
        for i in 0..<timings.count {
            timings[i].presentationTimeStamp = CMTimeAdd(timings[i].presentationTimeStamp, delta)
            if timings[i].decodeTimeStamp.isNumeric {
                timings[i].decodeTimeStamp = CMTimeAdd(timings[i].decodeTimeStamp, delta)
            }
        }
        var outBuffer: CMSampleBuffer?
        let status = CMSampleBufferCreateCopyWithNewTiming(
            allocator: kCFAllocatorDefault,
            sampleBuffer: sampleBuffer,
            sampleTimingEntryCount: timings.count,
            sampleTimingArray: &timings,
            sampleBufferOut: &outBuffer
        )
        return status == noErr ? outBuffer : nil
    }

    private func buildFilterAndConfig(
        content: SCShareableContent,
        target: RecordingTarget,
        config: RecordingConfig,
        excludedOverlayWindowNumbers: [Int]
    ) throws -> (SCContentFilter, SCStreamConfiguration, Int, Int) {
        let selfBundleID = Bundle.main.bundleIdentifier
        var configuredExcluded = config.excludedBundleIDs
        if config.excludeSelf, let selfBundleID {
            configuredExcluded.append(selfBundleID)
        }
        let matchedIDs = ScreenRecordingPolicy.matchedExcludedBundleIDs(
            configured: configuredExcluded,
            available: content.applications.map { $0.bundleIdentifier },
            excludeSelfBundleID: nil
        )
        let excludedApps = content.applications.filter { matchedIDs.contains($0.bundleIdentifier) }
        let overlayWinSet = Set(excludedOverlayWindowNumbers.map { CGWindowID($0) })
        let excludedOverlayWindows = content.windows.filter { overlayWinSet.contains($0.windowID) }

        let streamConfig = SCStreamConfiguration()
        streamConfig.pixelFormat = kCVPixelFormatType_32BGRA
        streamConfig.showsCursor = config.showsCursor
        streamConfig.capturesAudio = config.recordSystemAudio
        streamConfig.excludesCurrentProcessAudio = true
        streamConfig.sampleRate = 48_000
        streamConfig.channelCount = 2
        streamConfig.queueDepth = 6
        streamConfig.scalesToFit = true
        streamConfig.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(config.frameRate.rawValue))

        let maxLongEdge = ScreenRecordingPolicy.recommendedMaxLongEdge(isHEVC: config.codec.isHEVC)
        let filter: SCContentFilter
        let dims: (width: Int, height: Int)

        switch target {
        case .display(let displayID, let frame, let scaleFactor):
            guard let scDisplay = content.displays.first(where: { $0.displayID == displayID }) else {
                throw ScreenRecordingError.displayNotFound(displayID)
            }
            if !excludedApps.isEmpty {
                filter = SCContentFilter(display: scDisplay, excludingApplications: excludedApps, exceptingWindows: [])
            } else {
                filter = SCContentFilter(display: scDisplay, excludingWindows: excludedOverlayWindows)
            }
            dims = ScreenRecordingPolicy.pixelDimensions(pointSize: frame.size, scaleFactor: scaleFactor, maxLongEdge: maxLongEdge)
            streamConfig.width = dims.width
            streamConfig.height = dims.height

        case .region(let displayID, let globalRect, let screenFrame, let scaleFactor):
            guard let scDisplay = content.displays.first(where: { $0.displayID == displayID }) else {
                throw ScreenRecordingError.displayNotFound(displayID)
            }
            if !excludedApps.isEmpty {
                filter = SCContentFilter(display: scDisplay, excludingApplications: excludedApps, exceptingWindows: [])
            } else {
                filter = SCContentFilter(display: scDisplay, excludingWindows: excludedOverlayWindows)
            }
            // 将 AppKit 左下角全局坐标转为 SCStream 显示器左上角局部坐标
            let localX = max(0, globalRect.minX - screenFrame.minX)
            let localY = max(0, screenFrame.maxY - globalRect.maxY)
            let localW = max(2, min(screenFrame.width - localX, globalRect.width))
            let localH = max(2, min(screenFrame.height - localY, globalRect.height))
            streamConfig.sourceRect = CGRect(x: localX, y: localY, width: localW, height: localH)
            dims = ScreenRecordingPolicy.pixelDimensions(pointSize: CGSize(width: localW, height: localH), scaleFactor: scaleFactor, maxLongEdge: maxLongEdge)
            streamConfig.width = dims.width
            streamConfig.height = dims.height

        case .window(let windowID, _, let frame, let scaleFactor, _):
            guard let scWindow = content.windows.first(where: { $0.windowID == windowID }) else {
                throw ScreenRecordingError.windowNotFound(windowID)
            }
            filter = SCContentFilter(desktopIndependentWindow: scWindow)
            dims = ScreenRecordingPolicy.pixelDimensions(pointSize: frame.size, scaleFactor: scaleFactor, maxLongEdge: maxLongEdge)
            streamConfig.width = dims.width
            streamConfig.height = dims.height
            streamConfig.ignoreShadowsSingleWindow = true
        }

        return (filter, streamConfig, dims.width, dims.height)
    }

    private func releaseResources() {
        writerQueue.async {
            self.stream = nil
            self.receiver = nil
            self.assetWriter = nil
            self.videoInput = nil
            self.audioInput = nil
            self.outputURL = nil
            self.lastRawVideoPTS = nil
            self.pauseClock.reset()
            malloc_zone_pressure_relief(nil, 0)
        }
    }

    // MARK: - 按需静态查询（用完即释放，不缓存）

    static func fetchDisplays() -> [RecordingDisplayInfo] {
        let mainID = CGMainDisplayID()
        let maxEdge = ScreenRecordingPolicy.recommendedMaxLongEdge(isHEVC: true)
        return NSScreen.screens.enumerated().map { idx, screen in
            let id = screen.displayID
            let scale = screen.backingScaleFactor
            let dims = ScreenRecordingPolicy.pixelDimensions(pointSize: screen.frame.size, scaleFactor: scale, maxLongEdge: maxEdge)
            let name = screen.localizedName.isEmpty ? "显示器 \(idx + 1)" : screen.localizedName
            return RecordingDisplayInfo(
                id: id,
                name: name,
                frame: screen.frame,
                scaleFactor: scale,
                pixelWidth: dims.width,
                pixelHeight: dims.height,
                isMain: id == mainID
            )
        }
    }

    /// 获取可录制的窗口候选（排除工具箱自身与系统透明层，坐标转 AppKit 左下角全局坐标）。
    static func fetchWindowCandidates() -> [RecordingWindowCandidate] {
        let selfPID = ProcessInfo.processInfo.processIdentifier
        let primaryMaxY = NSScreen.screens.first(where: { $0.displayID == CGMainDisplayID() })?.frame.maxY
            ?? NSScreen.main?.frame.maxY ?? 0
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        var results: [RecordingWindowCandidate] = []
        for entry in list {
            guard let layer = entry[kCGWindowLayer as String] as? Int,
                  let pid = entry[kCGWindowOwnerPID as String] as? pid_t,
                  let wid = entry[kCGWindowNumber as String] as? CGWindowID,
                  let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
                  let cgRect = CGRect(dictionaryRepresentation: boundsDict) else {
                continue
            }
            let alpha = (entry[kCGWindowAlpha as String] as? Double) ?? 1.0
            guard ScreenRecordingPolicy.isValidWindowCandidate(
                layer: layer,
                width: cgRect.width,
                height: cgRect.height,
                alpha: alpha,
                isSelfProcess: pid == selfPID
            ) else {
                continue
            }
            let appName = (entry[kCGWindowOwnerName as String] as? String) ?? "未知应用"
            let title = (entry[kCGWindowName as String] as? String) ?? ""
            let bundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? ""
            // 排除系统后台非可见桌面容器（如 WindowManager/Dock 的透明全屏壳）
            if bundleID == "com.apple.dock" || bundleID == "com.apple.WindowManager" {
                continue
            }
            // CGWindowBounds（左上角原点）-> AppKit 全局坐标（左下角原点）
            let appKitRect = CGRect(
                x: cgRect.minX,
                y: primaryMaxY - cgRect.maxY,
                width: cgRect.width,
                height: cgRect.height
            )
            let screen = NSScreen.screens.first { $0.frame.intersects(appKitRect) } ?? NSScreen.main
            let scale = screen?.backingScaleFactor ?? 2.0
            results.append(RecordingWindowCandidate(
                windowID: wid,
                ownerPID: pid,
                appName: appName,
                bundleID: bundleID,
                title: title,
                globalRect: appKitRect,
                scaleFactor: scale
            ))
        }
        return results
    }

    /// 按需抓取单块显示器小缩略图（仅二级选择页展示期间持有，关闭即销毁）。
    static func captureDisplayThumbnail(displayID: CGDirectDisplayID, maxWidth: Int = 360) -> CGImage? {
        guard let img = CGDisplayCreateImage(displayID) else { return nil }
        return downscaleImage(img, maxWidth: maxWidth)
    }

    /// 按需抓取单个窗口小缩略图（优先 SCScreenshotManager，可拿到被遮挡窗口；用完即丢）。
    static func captureWindowThumbnails(for windowIDs: [CGWindowID], maxWidth: Int = 320) async -> [CGWindowID: CGImage] {
        guard !windowIDs.isEmpty, CGPreflightScreenCaptureAccess() else { return [:] }
        var map: [CGWindowID: CGImage] = [:]
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false) else {
            return [:]
        }
        let byID = Dictionary(uniqueKeysWithValues: content.windows.map { ($0.windowID, $0) })
        for wid in windowIDs {
            guard let scWin = byID[wid] else { continue }
            let filter = SCContentFilter(desktopIndependentWindow: scWin)
            let cfg = SCStreamConfiguration()
            let srcW = max(16, Int(scWin.frame.width))
            let srcH = max(16, Int(scWin.frame.height))
            let ratio = min(1.0, Double(maxWidth) / Double(srcW))
            cfg.width = max(16, Int((Double(srcW) * ratio).rounded()))
            cfg.height = max(16, Int((Double(srcH) * ratio).rounded()))
            cfg.showsCursor = false
            cfg.ignoreShadowsSingleWindow = true
            if let img = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg) {
                map[wid] = img
            }
        }
        return map
    }

    private static func downscaleImage(_ image: CGImage, maxWidth: Int) -> CGImage? {
        let w = image.width
        let h = image.height
        guard w > maxWidth, w > 0, h > 0 else { return image }
        let ratio = CGFloat(maxWidth) / CGFloat(w)
        let tw = max(1, Int((CGFloat(w) * ratio).rounded()))
        let th = max(1, Int((CGFloat(h) * ratio).rounded()))
        guard let ctx = CGContext(
            data: nil,
            width: tw,
            height: th,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else {
            return image
        }
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: tw, height: th))
        return ctx.makeImage() ?? image
    }

    /// 获取当前运行的普通 GUI 应用（用于屏蔽列表勾选，不缓存图标）。
    static func fetchRunningAppsForBlocklist() -> [RecordingAppItem] {
        let selfID = Bundle.main.bundleIdentifier
        var seen = Set<String>()
        var items: [RecordingAppItem] = []
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            guard let bid = app.bundleIdentifier, bid != selfID else { continue }
            let key = bid.lowercased()
            guard seen.insert(key).inserted else { continue }
            items.append(RecordingAppItem(bundleID: bid, name: app.localizedName ?? bid))
        }
        return items.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}
