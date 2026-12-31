// Copyright 2026 Toolbox. All rights reserved.
//
// ScreenRecordingService.swift
// 会话期录屏引擎（纯 Apple 公开 API：ScreenCaptureKit + AVFoundation + CoreMedia）：
// - 平时不实例化，启动录制时创建，结束/取消后立即销毁并主动释放空闲内存页
// - 支持：全屏 / 区域 / 单窗口（含后台/隐藏窗口枚举）
// - 音频：免驱动系统内录 + 麦克风采集，双开时使用 48kHz Float32 实时软限幅混音写入单一 AAC 主音轨（100% 兼容 QuickTime/微信/浏览器）

import AppKit
import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Darwin
import Foundation
import os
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

/// 麦克风采集代理
private final class MicCaptureReceiver: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    var onMicSampleBuffer: ((CMSampleBuffer) -> Void)?

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        onMicSampleBuffer?(sampleBuffer)
    }
}

/// 轻量级麦克风净化处理器（仅会话期存在，CPU ≈ 0.01%）：
/// 1. 100Hz 一阶高通滤波：消除直流偏移与 50/60Hz 低频嗡嗡声并减轻吹气喷麦轰隆（透明无抽吸、不吃字）
/// 2. 连续光滑 softLimit 软限幅：阈值 ±0.85 内完全线性，超出后平滑渐近 ±1.0，杜绝阶跃爆音
/// 注：已移除土法滞回噪声门（它会把人声和环境底噪切得忽大忽小产生杂乱抽吸感），降噪交由 Apple 芯片级 VoiceProcessing 承担。
private struct MicAudioCleaner {
    private var hpPrevX: Float = 0
    private var hpPrevY: Float = 0
    private let hpAlpha: Float = 0.9871 // ~100Hz @ 48kHz

    mutating func processInPlace(_ samples: UnsafeMutablePointer<Float>, count: Int) {
        for i in 0..<count {
            var x = samples[i]
            if !x.isFinite { x = 0 }
            let y = hpAlpha * (hpPrevY + x - hpPrevX)
            hpPrevX = x
            hpPrevY = y
            samples[i] = ScreenRecordingPolicy.softLimit(y)
        }
    }

    mutating func reset() {
        hpPrevX = 0
        hpPrevY = 0
    }
}

/// 极简 48kHz 立体声 Float32 固定容量环形 FIFO（O(1) 读写零搬移，仅双源混音期间存在，按需分配）
/// - 带 40ms（1920 帧）预缓冲门限：开录/恢复后先攒够再混音，防止首包即被系统音频 960 帧抽干产生咔哒声
/// - 带温和防积压上限（超过 300ms 修剪回 150ms，适配 VoiceProcessing 100ms 大包且防止长录漂移）
/// - 欠载时 64 采样平滑淡出，绝不硬切 0 产生爆音
private struct StereoFloatFIFO {
    private let capacity = 48_000
    private let prebufferFrames = 1_920     // 40ms
    private let maxLatencyFrames = 14_400   // 300ms
    private let targetLatencyFrames = 7_200 // 150ms
    private var left: [Float] = []
    private var right: [Float] = []
    private var readIndex = 0
    private var writeIndex = 0
    private var count = 0
    private var isPrimed = false
    private var lastL: Float = 0
    private var lastR: Float = 0

    var availableFrames: Int { count }

    private mutating func ensureAllocated() {
        if left.count != capacity {
            left = [Float](repeating: 0, count: capacity)
            right = [Float](repeating: 0, count: capacity)
            readIndex = 0
            writeIndex = 0
            count = 0
            isPrimed = false
        }
    }

    mutating func append(left srcL: UnsafePointer<Float>, right srcR: UnsafePointer<Float>, count n: Int) {
        guard n > 0 else { return }
        ensureAllocated()
        var srcOffset = 0
        var remaining = n
        if remaining >= capacity {
            srcOffset = remaining - capacity
            remaining = capacity
            readIndex = 0
            writeIndex = 0
            count = 0
        } else if count + remaining > capacity {
            let drop = (count + remaining) - capacity
            readIndex = (readIndex + drop) % capacity
            count -= drop
        }
        for i in 0..<remaining {
            let idx = srcOffset + i
            left[writeIndex] = srcL[idx]
            right[writeIndex] = srcR[idx]
            writeIndex += 1
            if writeIndex == capacity { writeIndex = 0 }
        }
        count += remaining
        if !isPrimed && count >= prebufferFrames {
            isPrimed = true
        }
        // 双硬件时钟漂移温和修剪，防止麦克风延迟越来越大
        if count > maxLatencyFrames {
            let drop = count - targetLatencyFrames
            readIndex = (readIndex + drop) % capacity
            count -= drop
        }
    }

    mutating func pop(into dstL: UnsafeMutablePointer<Float>, right dstR: UnsafeMutablePointer<Float>, count n: Int) {
        guard isPrimed else { return }
        let take = min(n, count)
        if take > 0 {
            var r = readIndex
            var lastTakenL: Float = 0
            var lastTakenR: Float = 0
            for i in 0..<take {
                let lVal = left[r]
                let rVal = right[r]
                dstL[i] = ScreenRecordingPolicy.softLimit(dstL[i] + lVal)
                dstR[i] = ScreenRecordingPolicy.softLimit(dstR[i] + rVal)
                lastTakenL = lVal
                lastTakenR = rVal
                r += 1
                if r == capacity { r = 0 }
            }
            readIndex = r
            count -= take
            lastL = lastTakenL
            lastR = lastTakenR
        }
        let remain = n - take
        if remain > 0 {
            // 发生欠载：平滑淡出并重新等待预缓冲，避免频繁抽干咔哒声
            if abs(lastL) > 0.0001 || abs(lastR) > 0.0001 {
                let fadeLen = min(remain, 64)
                for j in 0..<fadeLen {
                    let scale = Float(fadeLen - j) / Float(fadeLen)
                    dstL[take + j] = ScreenRecordingPolicy.softLimit(dstL[take + j] + lastL * scale)
                    dstR[take + j] = ScreenRecordingPolicy.softLimit(dstR[take + j] + lastR * scale)
                }
            }
            lastL = 0
            lastR = 0
            isPrimed = false
        }
    }

    mutating func clear() {
        left.removeAll(keepingCapacity: false)
        right.removeAll(keepingCapacity: false)
        readIndex = 0
        writeIndex = 0
        count = 0
        isPrimed = false
        lastL = 0
        lastR = 0
    }
}

/// 实时音频回调到 writerQueue 的固定容量无堆分配单声道环形缓冲
private final class MicMonoRingBuffer: @unchecked Sendable {
    private let capacity: Int
    private var storage: [Float]
    private var readIndex: Int = 0
    private var writeIndex: Int = 0
    private var count: Int = 0
    private var sampleRate: Double = 48_000
    private let lockPtr: UnsafeMutablePointer<os_unfair_lock>

    init(capacity: Int = 48_000 * 2) {
        let cap = max(4096, capacity)
        self.capacity = cap
        self.storage = [Float](repeating: 0, count: cap)
        self.lockPtr = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
        self.lockPtr.initialize(to: os_unfair_lock())
    }

    deinit {
        lockPtr.deinitialize(count: 1)
        lockPtr.deallocate()
    }

    func push(_ src: UnsafePointer<Float>, count n: Int, sampleRate: Double) {
        guard n > 0 else { return }
        let startOffset = n > capacity ? n - capacity : 0
        let toCopy = n - startOffset

        os_unfair_lock_lock(lockPtr)
        self.sampleRate = sampleRate
        for i in 0..<toCopy {
            storage[writeIndex] = src[startOffset + i]
            writeIndex += 1
            if writeIndex == capacity { writeIndex = 0 }
        }
        let newCount = count + toCopy
        if newCount > capacity {
            let overflow = newCount - capacity
            readIndex = (readIndex + overflow) % capacity
            count = capacity
        } else {
            count = newCount
        }
        os_unfair_lock_unlock(lockPtr)
    }

    func popAll(into dst: inout [Float]) -> (count: Int, sampleRate: Double) {
        // 锁外预先保证容量 >= capacity，彻底消除持锁期间的堆分配
        if dst.count < capacity {
            dst = [Float](repeating: 0, count: capacity)
        }

        os_unfair_lock_lock(lockPtr)
        let n = count
        let sr = sampleRate
        if n > 0 {
            var r = readIndex
            for i in 0..<n {
                dst[i] = storage[r]
                r += 1
                if r == capacity { r = 0 }
            }
            readIndex = r
            count = 0
        }
        os_unfair_lock_unlock(lockPtr)
        return (n, sr)
    }

    func clear() {
        os_unfair_lock_lock(lockPtr)
        readIndex = 0
        writeIndex = 0
        count = 0
        os_unfair_lock_unlock(lockPtr)
    }
}

/// 会话期录屏服务
final class ScreenRecordingService: @unchecked Sendable {

    private struct ElapsedSnapshot: Sendable {
        var startWallTime: CFAbsoluteTime?
        var pausedAccumulated: TimeInterval = 0
        var pauseWallStart: CFAbsoluteTime?
    }

    /// 录制过程中流被系统或窗口关闭意外终止时回调（主线程）
    var onUnexpectedStop: ((Error) -> Void)?
    var onLog: ((String) -> Void)?
    /// 主线程轻量提醒（如单窗口降级提示 / 批注过滤更新失败）
    var onNotice: ((String) -> Void)?

    private let writerQueue = DispatchQueue(label: "com.toolbox.screenrecording.writer", qos: .userInitiated)
    private let elapsedLock = OSAllocatedUnfairLock(initialState: ElapsedSnapshot())

    // 以下状态仅在 writerQueue 上读写
    private var stream: SCStream?
    private var receiver: RecordingStreamReceiver?
    private var activeTarget: RecordingTarget?
    private var activeConfig: RecordingConfig?
    private var activeStreamConfig: SCStreamConfiguration?
    private var alwaysExcludedOverlayWindowNumbers: [Int] = []
    private var annotationFilterGeneration: UInt64 = 0
    private var micSession: AVCaptureSession?
    private var micReceiver: MicCaptureReceiver?
    private var micEngine: AVAudioEngine?
    private var micEngineRingBuffer: MicMonoRingBuffer?
    private var micEngineConverter: AVAudioConverter?
    private var micEngineInputFormat: AVAudioFormat?
    private var micOnlyAnchorPTS: CMTime?
    private var micOnlySampleCursor: Int64 = 0
    private var micConverter: AVAudioConverter?
    private var micInputFormat: AVAudioFormat?
    private var micOutputFormat: AVAudioFormat?
    private var interleavedFormat: AVAudioFormat?
    private var sysConverter: AVAudioConverter?
    private var sysInputFormat: AVAudioFormat?
    private var micFIFO = StereoFloatFIFO()
    private var micCleaner = MicAudioCleaner()
    // 音频热路径复用临时缓冲（仅 writerQueue 读写，避免每秒数十次堆分配造成 Malloc Small 碎片）
    private var scratchMicTapSamples: [Float] = []
    private var scratchMono: [Float] = []
    private var scratchLeft: [Float] = []
    private var scratchRight: [Float] = []
    private var scratchInterleaved: [Float] = []
    private var scratchABLStorage: UnsafeMutableRawPointer?
    private var scratchABLCapacity: Int = 0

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

    // 音频状态与诊断
    private var sysAudioEnabled = false
    private var micAudioEnabled = false
    private var isSingleWindowTarget = false
    private var sysCallbacks = 0
    private var micCallbacks = 0
    private var audioAppended = 0
    private var audioDropped = 0
    private var sysPeak: Float = 0
    private var micPeak: Float = 0
    private var sysFormatSummary = "none"
    private var micFormatSummary = "none"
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

        // 2. 按需拉取当前可共享内容（不缓存，含后台/其他 Space 窗口）
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        let (filter, streamConfig, outW, outH) = try buildFilterAndConfig(
            content: content,
            target: target,
            config: config,
            excludedOverlayWindowNumbers: excludedOverlayWindowNumbers
        )

        // 3. 初始化 AVAssetWriter
        let fileType: AVFileType = config.container == .mp4 ? .mp4 : .mov
        let writer: AVAssetWriter
        do {
            writer = try AVAssetWriter(outputURL: destURL, fileType: fileType)
        } catch {
            throw ScreenRecordingError.writerSetupFailed(error.localizedDescription)
        }
        writer.shouldOptimizeForNetworkUse = true

        let keyFrameInterval = ScreenRecordingPolicy.recommendedKeyFrameInterval(fps: config.frameRate.rawValue)
        var compressionProps: [String: Any] = [
            AVVideoExpectedSourceFrameRateKey: config.frameRate.rawValue,
            AVVideoMaxKeyFrameIntervalKey: keyFrameInterval,
            AVVideoMaxKeyFrameIntervalDurationKey: 6.0,
        ]
        if config.codec.isHEVC {
            // H.265 启用硬件画质优先 VBR：静止画面自动压至极低码率，不再被硬性目标码率拉高体积
            compressionProps[AVVideoQualityKey] = ScreenRecordingPolicy.hevcTargetQuality(
                qualityMultiplier: config.quality.multiplier
            )
        } else {
            let bitrate = ScreenRecordingPolicy.estimatedBitrate(
                width: outW,
                height: outH,
                fps: config.frameRate.rawValue,
                qualityMultiplier: config.quality.multiplier,
                isHEVC: false
            )
            compressionProps[AVVideoAverageBitRateKey] = bitrate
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

        let anyAudioEnabled = config.recordSystemAudio || config.recordMicrophone
        var aInput: AVAssetWriterInput?
        if anyAudioEnabled {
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
                AVEncoderBitRateKey: 96_000,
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

        // 4. 创建并启动 SCStream（音视频共用 writerQueue 同步消费）
        let recv = RecordingStreamReceiver()
        recv.onSampleBuffer = { [weak self] sampleBuffer, type in
            guard let self else { return }
            autoreleasepool {
                self.handleStreamSampleBufferLocked(sampleBuffer, type: type)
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

        // 5. 若开启麦克风：优先启用 AVAudioEngine + Apple 芯片级 VoiceProcessing（回声消除/智能降噪/AGC），
        //    并设置最小 ducking 防止压低系统音量；失败则平滑回退到直通 AVCaptureSession。
        var newMicEngine: AVAudioEngine?
        var newMicSession: AVCaptureSession?
        var newMicReceiver: MicCaptureReceiver?
        var micActuallyRunning = false
        var micCaptureMode = "off"
        if config.recordMicrophone {
            if let engine = startVoiceProcessedMicrophoneEngine() {
                newMicEngine = engine
                micActuallyRunning = true
                micCaptureMode = "VP"
            } else if let (ms, mr) = startMicrophoneCapture() {
                newMicSession = ms
                newMicReceiver = mr
                micActuallyRunning = true
                micCaptureMode = "raw"
            } else {
                onLog?("麦克风采集未能启动（请检查默认输入设备或权限）")
            }
        }

        let singleWindow: Bool
        if case .window = target { singleWindow = true } else { singleWindow = false }

        let startWallTime = CFAbsoluteTimeGetCurrent()
        elapsedLock.withLock {
            $0 = ElapsedSnapshot(startWallTime: startWallTime, pausedAccumulated: 0, pauseWallStart: nil)
        }

        writerQueue.sync {
            self.stream = scStream
            self.receiver = recv
            self.activeTarget = target
            self.activeConfig = config
            self.activeStreamConfig = streamConfig
            self.alwaysExcludedOverlayWindowNumbers = excludedOverlayWindowNumbers
            self.annotationFilterGeneration = 0
            self.micEngine = newMicEngine
            self.micSession = newMicSession
            self.micReceiver = newMicReceiver
            self.micFIFO.clear()
            self.micOnlyAnchorPTS = nil
            self.micOnlySampleCursor = 0
            self.micCleaner.reset()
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
            self.recordingStartWallTime = startWallTime
            self.pausedWallAccumulated = 0
            self.pauseWallStart = nil
            self.sysAudioEnabled = config.recordSystemAudio
            self.micAudioEnabled = micActuallyRunning
            self.isSingleWindowTarget = singleWindow
            self.sysCallbacks = 0
            self.micCallbacks = 0
            self.audioAppended = 0
            self.audioDropped = 0
            self.sysPeak = 0
            self.micPeak = 0
            self.sysFormatSummary = "none"
            self.micFormatSummary = "none"
            self.loggedFirstAppendFailure = false
        }

        do {
            try await scStream.startCapture()
        } catch {
            elapsedLock.withLock { $0 = ElapsedSnapshot() }
            writerQueue.sync {
                self.streamStoppedByUser = true
                self.isStopping = true
            }
            if let eng = newMicEngine {
                eng.inputNode.removeTap(onBus: 0)
                eng.stop()
            }
            newMicSession?.stopRunning()
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: destURL)
            releaseResources()
            throw ScreenRecordingError.streamFailed(error.localizedDescription)
        }

        onLog?("录屏已开始：\(outW)x\(outH) \(config.codec.shortName) \(config.frameRate.rawValue)fps \(config.container.displayName) sysAudio=\(config.recordSystemAudio) mic=\(micActuallyRunning)(\(micCaptureMode)) -> \(destURL.lastPathComponent)")
        return destURL
    }

    private func startVoiceProcessedMicrophoneEngine() -> AVAudioEngine? {
        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        do {
            try inputNode.setVoiceProcessingEnabled(true)
            if #available(macOS 14.0, *) {
                // 尽量不压低用户耳机/外放里的系统音频
                inputNode.voiceProcessingOtherAudioDuckingConfiguration = AVAudioVoiceProcessingOtherAudioDuckingConfiguration(
                    enableAdvancedDucking: false,
                    duckingLevel: .min
                )
            }
        } catch {
            onLog?("VoiceProcessing 不可用，回退直通麦克风采集：\(error.localizedDescription)")
            return nil
        }

        let hwFormat = inputNode.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
            return nil
        }

        let hwSummary = String(format: "VP:%.0fHz/%dch/bits=%d", hwFormat.sampleRate, hwFormat.channelCount, hwFormat.streamDescription.pointee.mBitsPerChannel)
        let ring = MicMonoRingBuffer(capacity: max(16_384, Int(hwFormat.sampleRate.rounded()) * 2))
        writerQueue.sync {
            self.micEngineRingBuffer = ring
        }
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: hwFormat) { [weak self] pcmBuffer, _ in
            guard let self else { return }
            let n = Int(pcmBuffer.frameLength)
            guard n > 0, let chPtrs = pcmBuffer.floatChannelData else { return }
            ring.push(chPtrs[0], count: n, sampleRate: pcmBuffer.format.sampleRate)
            self.writerQueue.async {
                autoreleasepool {
                    self.drainMicEngineRingLocked(ring: ring, summary: hwSummary)
                }
            }
        }

        engine.prepare()
        do {
            try engine.start()
            return engine
        } catch {
            inputNode.removeTap(onBus: 0)
            engine.stop()
            writerQueue.sync {
                self.micEngineRingBuffer = nil
            }
            onLog?("AVAudioEngine 麦克风启动失败，回退直通采集：\(error.localizedDescription)")
            return nil
        }
    }

    private func drainMicEngineRingLocked(ring: MicMonoRingBuffer, summary: String) {
        let (n, sr) = ring.popAll(into: &scratchMicTapSamples)
        guard n > 0 else { return }
        handleMicEngineSamplesLocked(sampleCount: n, sampleRate: sr, summary: summary)
    }

    private func handleMicEngineSamplesLocked(sampleCount: Int, sampleRate: Double, summary: String) {
        guard !isStopping, let writer = assetWriter, writer.status == .writing else { return }

        micCallbacks += 1
        if micFormatSummary == "none" {
            micFormatSummary = summary
        }
        if pauseClock.isPaused || !sessionStarted {
            return
        }

        let frameCount: Int
        if abs(sampleRate - 48_000) < 1.0 {
            frameCount = sampleCount
            if scratchMono.count < frameCount {
                scratchMono = [Float](repeating: 0, count: frameCount)
            }
            for i in 0..<frameCount {
                scratchMono[i] = scratchMicTapSamples[i]
            }
        } else {
            // 非 48kHz 麦克风（如部分蓝牙耳机 16kHz/24kHz）重采样至 48kHz 单声道 Float32
            guard let inFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false),
                  let outFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false) else {
                return
            }
            if micEngineInputFormat?.sampleRate != sampleRate || micEngineConverter == nil {
                micEngineInputFormat = inFmt
                micEngineConverter = AVAudioConverter(from: inFmt, to: outFmt)
            }
            guard let converter = micEngineConverter else { return }
            let srcCount = AVAudioFrameCount(sampleCount)
            guard let inPCM = AVAudioPCMBuffer(pcmFormat: inFmt, frameCapacity: srcCount),
                  let inCh = inPCM.floatChannelData?[0] else { return }
            inPCM.frameLength = srcCount
            scratchMicTapSamples.withUnsafeBytes { raw in
                if let base = raw.baseAddress {
                    memcpy(inCh, base, Int(srcCount) * MemoryLayout<Float>.size)
                }
            }
            let ratio = 48_000.0 / max(1.0, sampleRate)
            let cap = max(64, AVAudioFrameCount(Double(srcCount) * ratio) + 64)
            guard let outPCM = AVAudioPCMBuffer(pcmFormat: outFmt, frameCapacity: cap) else { return }
            var supplied = false
            var convErr: NSError?
            converter.convert(to: outPCM, error: &convErr) { _, st in
                if supplied {
                    st.pointee = .noDataNow
                    return nil
                }
                supplied = true
                st.pointee = .haveData
                return inPCM
            }
            guard convErr == nil, outPCM.frameLength > 0, let outCh = outPCM.floatChannelData?[0] else { return }
            frameCount = Int(outPCM.frameLength)
            if scratchMono.count < frameCount {
                scratchMono = [Float](repeating: 0, count: frameCount)
            }
            scratchMono.withUnsafeMutableBytes { dst in
                if let base = dst.baseAddress {
                    memcpy(base, outCh, frameCount * MemoryLayout<Float>.size)
                }
            }
        }

        guard frameCount > 0 else { return }
        scratchMono.withUnsafeMutableBufferPointer { buf in
            if let base = buf.baseAddress {
                micCleaner.processInPlace(base, count: frameCount)
            }
        }

        var localMax = micPeak
        let step = max(1, frameCount / 128)
        var i = 0
        while i < frameCount {
            let v = abs(scratchMono[i])
            if v.isFinite, v > localMax { localMax = v }
            i += step
        }
        micPeak = localMax

        if sysAudioEnabled {
            scratchMono.withUnsafeBufferPointer { buf in
                if let base = buf.baseAddress {
                    micFIFO.append(left: base, right: base, count: frameCount)
                }
            }
            return
        }

        // 纯麦克风录制（无系统音）：基于首帧视频时间戳单调推进采样游标，零抖动不漂移
        if micOnlyAnchorPTS == nil {
            micOnlyAnchorPTS = lastRawVideoPTS
            micOnlySampleCursor = 0
        }
        guard let anchor = micOnlyAnchorPTS else { return }
        let rawPTS = CMTimeAdd(anchor, CMTime(value: micOnlySampleCursor, timescale: 48_000))
        micOnlySampleCursor += Int64(frameCount)
        guard let adjustedPTS = pauseClock.adjustTimestamp(rawPTS, isVideo: false),
              let input = audioInput, input.isReadyForMoreMediaData else {
            audioDropped += 1
            return
        }
        let outSB = scratchMono.withUnsafeBufferPointer { buf -> CMSampleBuffer? in
            guard let base = buf.baseAddress else { return nil }
            return makeInterleavedStereoSampleBuffer(left: base, right: base, frameCount: frameCount, pts: adjustedPTS)
        }
        guard let sb = outSB else {
            audioDropped += 1
            return
        }
        if input.append(sb) {
            audioAppended += 1
        } else {
            audioDropped += 1
            if !loggedFirstAppendFailure {
                loggedFirstAppendFailure = true
                onLog?("写入麦克风样本失败：status=\(writer.status.rawValue) err=\(writer.error?.localizedDescription ?? "none")")
            }
        }
    }

    private func startMicrophoneCapture() -> (AVCaptureSession, MicCaptureReceiver)? {
        guard let device = AVCaptureDevice.default(for: .audio) else {
            return nil
        }
        guard let input = try? AVCaptureDeviceInput(device: device) else {
            return nil
        }
        let session = AVCaptureSession()
        guard session.canAddInput(input) else { return nil }
        session.addInput(input)

        let output = AVCaptureAudioDataOutput()
        let recv = MicCaptureReceiver()
        recv.onMicSampleBuffer = { [weak self] sampleBuffer in
            guard let self else { return }
            autoreleasepool {
                self.handleMicSampleBufferLocked(sampleBuffer)
            }
        }
        output.setSampleBufferDelegate(recv, queue: writerQueue)
        guard session.canAddOutput(output) else { return nil }
        session.addOutput(output)
        session.startRunning()
        return (session, recv)
    }

    func pause() {
        writerQueue.async {
            guard !self.isStopping, !self.pauseClock.isPaused else { return }
            self.pauseClock.pause()
            self.micFIFO.clear()
            self.micEngineRingBuffer?.clear()
            self.micOnlyAnchorPTS = nil
            self.micOnlySampleCursor = 0
            if let last = self.lastRawVideoPTS {
                self.pauseClock.recordPauseAnchorIfNeeded(last)
            }
            let now = CFAbsoluteTimeGetCurrent()
            self.pauseWallStart = now
            self.elapsedLock.withLock { snap in
                if snap.pauseWallStart == nil {
                    snap.pauseWallStart = now
                }
            }
        }
    }

    func resume() {
        writerQueue.async {
            guard !self.isStopping, self.pauseClock.isPaused else { return }
            self.micFIFO.clear()
            self.micEngineRingBuffer?.clear()
            self.micOnlyAnchorPTS = nil
            self.micOnlySampleCursor = 0
            self.micCleaner.reset()
            self.pauseClock.resume()
            let now = CFAbsoluteTimeGetCurrent()
            if let start = self.pauseWallStart {
                self.pausedWallAccumulated += max(0, now - start)
                self.pauseWallStart = nil
            }
            self.elapsedLock.withLock { snap in
                if let start = snap.pauseWallStart {
                    snap.pausedAccumulated += max(0, now - start)
                    snap.pauseWallStart = nil
                }
            }
        }
    }

    var currentElapsedSeconds: TimeInterval {
        elapsedLock.withLock { snap in
            guard let start = snap.startWallTime else { return 0 }
            let extraPause = snap.pauseWallStart.map { max(0, CFAbsoluteTimeGetCurrent() - $0) } ?? 0
            return max(0, CFAbsoluteTimeGetCurrent() - start - snap.pausedAccumulated - extraPause)
        }
    }

    /// 停止并完整收尾写入文件；若没有有效视频帧则会清理空文件并抛出错误。
    func stopAndFinalize(unexpected: Bool = false, notice: String? = nil) async throws -> RecordingCompletedResult {
        let (scStream, recvRef, eng, ms, url, w, h, hasFrames, elapsed): (SCStream?, RecordingStreamReceiver?, AVAudioEngine?, AVCaptureSession?, URL?, Int, Int, Bool, TimeInterval) = writerQueue.sync {
            self.streamStoppedByUser = true
            self.isStopping = true
            let now = CFAbsoluteTimeGetCurrent()
            if let ps = self.pauseWallStart {
                self.pausedWallAccumulated += max(0, now - ps)
                self.pauseWallStart = nil
            }
            self.elapsedLock.withLock { snap in
                if let ps = snap.pauseWallStart {
                    snap.pausedAccumulated += max(0, now - ps)
                    snap.pauseWallStart = nil
                }
            }
            let elapsed = self.recordingStartWallTime.map { max(0, now - $0 - self.pausedWallAccumulated) } ?? 0
            return (self.stream, self.receiver, self.micEngine, self.micSession, self.outputURL, self.pixelWidth, self.pixelHeight, self.hasWrittenVideoFrame, elapsed)
        }

        if let eng {
            eng.inputNode.removeTap(onBus: 0)
            eng.stop()
        }
        ms?.stopRunning()
        if let scStream {
            try? await scStream.stopCapture()
            if let recvRef {
                try? scStream.removeStreamOutput(recvRef, type: .screen)
                try? scStream.removeStreamOutput(recvRef, type: .audio)
            }
        }

        guard let url else {
            releaseResources()
            throw ScreenRecordingError.noFramesCaptured
        }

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
        let diag = writerQueue.sync {
            (
                sysOn: self.sysAudioEnabled,
                micOn: self.micAudioEnabled,
                singleWin: self.isSingleWindowTarget,
                sysCb: self.sysCallbacks,
                micCb: self.micCallbacks,
                ok: self.audioAppended,
                drop: self.audioDropped,
                sysPeak: self.sysPeak,
                micPeak: self.micPeak,
                sysFmt: self.sysFormatSummary,
                micFmt: self.micFormatSummary
            )
        }
        releaseResources()

        onLog?("录屏已保存：\(url.lastPathComponent) 时长=\(ScreenRecordingPolicy.formatDuration(elapsed)) 大小=\(ScreenRecordingPolicy.formatFileSize(fileSize)) | sys(on=\(diag.sysOn),cb=\(diag.sysCb),peak=\(String(format: "%.4f", diag.sysPeak)),fmt=\(diag.sysFmt)) mic(on=\(diag.micOn),cb=\(diag.micCb),peak=\(String(format: "%.4f", diag.micPeak)),fmt=\(diag.micFmt)) ok=\(diag.ok) drop=\(diag.drop)")

        var finalNotice = notice
        if finalNotice == nil, (diag.sysOn || diag.micOn) {
            if diag.sysPeak < 0.0005 && diag.micPeak < 0.0005 {
                if diag.sysOn && !diag.micOn {
                    finalNotice = diag.singleWin
                        ? "未录到声音：单窗口仅录该窗口声音，且未开启麦克风"
                        : "未检测到系统声音输出（可在录制面板开启「麦克风」）"
                } else if diag.micOn && diag.micCb == 0 {
                    finalNotice = "未收到麦克风音频，请检查系统设置中的麦克风权限与输入设备"
                } else {
                    finalNotice = "提示：录制期间系统音与麦克风均为静音"
                }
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
        let snapshot: (SCStream?, RecordingStreamReceiver?, AVAudioEngine?, AVCaptureSession?, AVAssetWriter?, URL?) = writerQueue.sync {
            self.streamStoppedByUser = true
            self.isStopping = true
            self.didFinishWriting = true
            return (self.stream, self.receiver, self.micEngine, self.micSession, self.assetWriter, self.outputURL)
        }
        if let eng = snapshot.2 {
            eng.inputNode.removeTap(onBus: 0)
            eng.stop()
        }
        snapshot.3?.stopRunning()
        if let scStream = snapshot.0 {
            try? await scStream.stopCapture()
            if let r = snapshot.1 {
                try? scStream.removeStreamOutput(r, type: .screen)
                try? scStream.removeStreamOutput(r, type: .audio)
            }
        }
        snapshot.4?.cancelWriting()
        if let url = snapshot.5 {
            try? FileManager.default.removeItem(at: url)
        }
        releaseResources()
        onLog?("录屏已取消并清理临时文件")
    }

    /// 进程退出或 SIGTERM 前的有界同步收尾。
    func finishSynchronouslyForTermination(timeout: TimeInterval = 1.8) {
        let snapshot: (SCStream?, AVAudioEngine?, AVCaptureSession?, AVAssetWriter?, AVAssetWriterInput?, AVAssetWriterInput?, URL?, Bool) = writerQueue.sync {
            self.streamStoppedByUser = true
            self.isStopping = true
            if self.didFinishWriting {
                return (nil, nil, nil, nil, nil, nil, nil, false)
            }
            self.didFinishWriting = true
            return (self.stream, self.micEngine, self.micSession, self.assetWriter, self.videoInput, self.audioInput, self.outputURL, self.hasWrittenVideoFrame)
        }
        if let eng = snapshot.1 {
            eng.inputNode.removeTap(onBus: 0)
            eng.stop()
        }
        snapshot.2?.stopRunning()
        guard let writer = snapshot.3 else {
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
        if !snapshot.7 {
            writer.cancelWriting()
            if let url = snapshot.6 { try? FileManager.default.removeItem(at: url) }
            releaseResources()
            return
        }
        let sem = DispatchSemaphore(value: 0)
        snapshot.4?.markAsFinished()
        snapshot.5?.markAsFinished()
        writer.finishWriting {
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + timeout)
        releaseResources()
    }

    // MARK: - 音频/视频采样（严格运行于 writerQueue）

    private func handleStreamSampleBufferLocked(_ sampleBuffer: CMSampleBuffer, type: SCStreamOutputType) {
        guard !isStopping, CMSampleBufferDataIsReady(sampleBuffer),
              let writer = assetWriter, writer.status == .writing else { return }

        let isVideo = (type == .screen)
        if isVideo {
            guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
                  let statusRaw = attachments.first?[.status] as? Int,
                  ScreenRecordingPolicy.shouldProcessSampleFrame(statusRawValue: statusRaw) else {
                return
            }
        } else {
            sysCallbacks += 1
            if sysFormatSummary == "none", let fmtDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
               let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fmtDesc)?.pointee {
                sysFormatSummary = String(format: "%.0fHz/%dch/bits=%d/flags=0x%x", asbd.mSampleRate, asbd.mChannelsPerFrame, asbd.mBitsPerChannel, asbd.mFormatFlags)
            }
            sysPeak = max(sysPeak, measureFloatPeakLocked(sampleBuffer))
            if !sessionStarted {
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

        var bufferToAppend = sampleBuffer
        if !isVideo {
            guard let interleaved = convertSystemBufferTo48kStereoInterleaved(sampleBuffer, mixMicFIFO: micAudioEnabled) else {
                audioDropped += 1
                return
            }
            bufferToAppend = interleaved
        }

        if CMTimeCompare(adjustedPTS, rawPTS) != 0 {
            if let retimed = Self.retimeSampleBuffer(bufferToAppend, newPTS: adjustedPTS) {
                bufferToAppend = retimed
            } else {
                if !isVideo { audioDropped += 1 }
                return
            }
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

    private func handleMicSampleBufferLocked(_ sampleBuffer: CMSampleBuffer) {
        guard !isStopping, CMSampleBufferDataIsReady(sampleBuffer),
              let writer = assetWriter, writer.status == .writing else { return }

        micCallbacks += 1
        if micFormatSummary == "none", let fmtDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
           let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fmtDesc)?.pointee {
            micFormatSummary = String(format: "%.0fHz/%dch/bits=%d/flags=0x%x", asbd.mSampleRate, asbd.mChannelsPerFrame, asbd.mBitsPerChannel, asbd.mFormatFlags)
        }

        if pauseClock.isPaused || !sessionStarted {
            return
        }

        // 统计并净化麦克风：对 48kHz 单声道 Float32 绕过有状态重采样器，经过 85Hz 高通 + 平滑软噪声门 + 软限幅
        var usedScratchMono = false
        var frameCount = 0

        if let fmtDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
           let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fmtDesc)?.pointee,
           abs(asbd.mSampleRate - 48_000) < 1.0,
           (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0,
           asbd.mBitsPerChannel == 32,
           asbd.mChannelsPerFrame == 1 {
            let n = CMSampleBufferGetNumSamples(sampleBuffer)
            if n > 0, let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) {
                if scratchMono.count < n {
                    scratchMono = [Float](repeating: 0, count: n)
                }
                let neededBytes = n * MemoryLayout<Float>.size
                var available = 0
                var dataPtr: UnsafeMutablePointer<Int8>?
                if CMBlockBufferGetDataPointer(blockBuffer, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &available, dataPointerOut: &dataPtr) == kCMBlockBufferNoErr,
                   let ptr = dataPtr, available >= neededBytes {
                    scratchMono.withUnsafeMutableBytes { dst in
                        if let base = dst.baseAddress {
                            memcpy(base, ptr, neededBytes)
                        }
                    }
                    scratchMono.withUnsafeMutableBufferPointer { buf in
                        if let base = buf.baseAddress {
                            micCleaner.processInPlace(base, count: n)
                        }
                    }
                    usedScratchMono = true
                    frameCount = n
                }
            }
        }

        if usedScratchMono {
            var localMax = micPeak
            let step = max(1, frameCount / 128)
            var i = 0
            while i < frameCount {
                let v = abs(scratchMono[i])
                if v.isFinite, v > localMax { localMax = v }
                i += step
            }
            micPeak = localMax

            let rawPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            let isSysEnabled = sysAudioEnabled
            let outSB: CMSampleBuffer? = scratchMono.withUnsafeBufferPointer { buf in
                guard let base = buf.baseAddress else { return nil }
                if isSysEnabled {
                    micFIFO.append(left: base, right: base, count: frameCount)
                    return nil
                }
                guard let adjustedPTS = pauseClock.adjustTimestamp(rawPTS, isVideo: false),
                      let input = audioInput, input.isReadyForMoreMediaData else {
                    return nil
                }
                return makeInterleavedStereoSampleBuffer(left: base, right: base, frameCount: frameCount, pts: adjustedPTS)
            }
            if !isSysEnabled {
                guard let sb = outSB, let input = audioInput else {
                    audioDropped += 1
                    return
                }
                if input.append(sb) {
                    audioAppended += 1
                } else {
                    audioDropped += 1
                    if !loggedFirstAppendFailure {
                        loggedFirstAppendFailure = true
                        onLog?("写入麦克风样本失败：status=\(writer.status.rawValue) err=\(writer.error?.localizedDescription ?? "none")")
                    }
                }
            }
            return
        }

        // 回退路径（非 48k 单声道，如蓝牙 AirPods）：走 AVAudioConverter 转换并同样净化
        guard let convertedPCM = convertMicBufferTo48kStereo(sampleBuffer) else {
            return
        }
        frameCount = Int(convertedPCM.frameLength)
        guard frameCount > 0, let channels = convertedPCM.floatChannelData else { return }
        micCleaner.processInPlace(channels[0], count: frameCount)
        let srcL = channels[0]
        let srcR = channels[0]

        var localMax = micPeak
        let step = max(1, frameCount / 128)
        var i = 0
        while i < frameCount {
            let v = abs(srcL[i])
            if v.isFinite, v <= 2.0, v > localMax { localMax = v }
            i += step
        }
        micPeak = localMax

        if sysAudioEnabled {
            micFIFO.append(left: srcL, right: srcR, count: frameCount)
        } else {
            let rawPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            guard let adjustedPTS = pauseClock.adjustTimestamp(rawPTS, isVideo: false),
                  let input = audioInput, input.isReadyForMoreMediaData,
                  let outSB = makeInterleavedStereoSampleBuffer(left: srcL, right: srcR, frameCount: frameCount, pts: adjustedPTS) else {
                audioDropped += 1
                return
            }
            if input.append(outSB) {
                audioAppended += 1
            } else {
                audioDropped += 1
                if !loggedFirstAppendFailure {
                    loggedFirstAppendFailure = true
                    onLog?("写入麦克风样本失败：status=\(writer.status.rawValue) err=\(writer.error?.localizedDescription ?? "none")")
                }
            }
        }
    }

    private func convertMicBufferTo48kStereo(_ sampleBuffer: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard let fmtDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(fmtDesc),
              let inFormat = AVAudioFormat(streamDescription: asbdPtr) else {
            return nil
        }

        if micOutputFormat == nil {
            micOutputFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false)
        }
        guard let outFormat = micOutputFormat else { return nil }

        if micInputFormat?.streamDescription.pointee.mSampleRate != inFormat.streamDescription.pointee.mSampleRate
            || micInputFormat?.channelCount != inFormat.channelCount
            || micInputFormat?.commonFormat != inFormat.commonFormat
            || micInputFormat?.isInterleaved != inFormat.isInterleaved {
            micInputFormat = inFormat
            micConverter = AVAudioConverter(from: inFormat, to: outFormat)
        }
        guard let converter = micConverter else { return nil }

        // 使用独立临时缓冲区，防止非交错/交错格式差异引起越界或脏字节
        let srcFrames = AVAudioFrameCount(CMSampleBufferGetNumSamples(sampleBuffer))
        guard srcFrames > 0, let inPCM = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: srcFrames) else {
            return nil
        }
        inPCM.frameLength = srcFrames
        let copyStatus = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sampleBuffer,
            at: 0,
            frameCount: Int32(srcFrames),
            into: inPCM.mutableAudioBufferList
        )
        guard copyStatus == noErr else { return nil }

        // 对异常值做轻量安全限幅（防个别设备首帧脏字节出现 29.x 爆音峰值）
        if inFormat.commonFormat == .pcmFormatFloat32, let chPtrs = inPCM.floatChannelData {
            let chCount = Int(inFormat.channelCount)
            let isInt = inFormat.isInterleaved
            if isInt {
                let total = Int(srcFrames) * chCount
                let p = chPtrs[0]
                for idx in 0..<total {
                    if !p[idx].isFinite { p[idx] = 0 }
                    else if p[idx] > 1.0 { p[idx] = 1.0 }
                    else if p[idx] < -1.0 { p[idx] = -1.0 }
                }
            } else {
                for ch in 0..<chCount {
                    let p = chPtrs[ch]
                    for idx in 0..<Int(srcFrames) {
                        if !p[idx].isFinite { p[idx] = 0 }
                        else if p[idx] > 1.0 { p[idx] = 1.0 }
                        else if p[idx] < -1.0 { p[idx] = -1.0 }
                    }
                }
            }
        }

        let ratio = outFormat.sampleRate / max(1.0, inFormat.sampleRate)
        let outCap = max(64, AVAudioFrameCount(Double(srcFrames) * ratio) + 64)
        guard let outPCM = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: outCap) else {
            return nil
        }

        var supplied = false
        var convError: NSError?
        converter.convert(to: outPCM, error: &convError) { _, outStatus in
            if supplied {
                outStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            outStatus.pointee = .haveData
            return inPCM
        }
        return convError == nil && outPCM.frameLength > 0 ? outPCM : nil
    }

    /// 将系统音频样本转换为实测满血兼容 AAC 的 48kHz Interleaved Float32 立体声 CMSampleBuffer（按需叠加麦克风 FIFO）。
    private func convertSystemBufferTo48kStereoInterleaved(_ sampleBuffer: CMSampleBuffer, mixMicFIFO: Bool) -> CMSampleBuffer? {
        guard let fmtDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fmtDesc)?.pointee,
              abs(asbd.mSampleRate - 48_000) < 1.0,
              asbd.mChannelsPerFrame == 2,
              (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0,
              (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0 else {
            return convertSystemBufferFallback(sampleBuffer, mixMicFIFO: mixMicFIFO)
        }
        let frameCount = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frameCount > 0 else { return nil }

        var sizeNeeded = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &sizeNeeded,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: nil
        )
        guard sizeNeeded > 0 else { return nil }
        if scratchABLCapacity < sizeNeeded || scratchABLStorage == nil {
            scratchABLStorage?.deallocate()
            scratchABLStorage = UnsafeMutableRawPointer.allocate(byteCount: sizeNeeded, alignment: MemoryLayout<AudioBufferList>.alignment)
            scratchABLCapacity = sizeNeeded
        }
        guard let raw = scratchABLStorage else { return nil }
        let ablPtr = raw.bindMemory(to: AudioBufferList.self, capacity: 1)
        var retainedBlock: CMBlockBuffer?
        guard CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: ablPtr,
            bufferListSize: sizeNeeded,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: &retainedBlock
        ) == noErr else { return nil }
        let buffers = UnsafeMutableAudioBufferListPointer(ablPtr)
        guard buffers.count >= 2,
              let lData = buffers[0].mData,
              let rData = buffers[1].mData,
              buffers[0].mDataByteSize >= UInt32(frameCount * 4),
              buffers[1].mDataByteSize >= UInt32(frameCount * 4) else { return nil }

        if scratchLeft.count < frameCount { scratchLeft = [Float](repeating: 0, count: frameCount) }
        if scratchRight.count < frameCount { scratchRight = [Float](repeating: 0, count: frameCount) }
        let bytes = frameCount * MemoryLayout<Float>.size
        scratchLeft.withUnsafeMutableBytes { if let base = $0.baseAddress { memcpy(base, lData, bytes) } }
        scratchRight.withUnsafeMutableBytes { if let base = $0.baseAddress { memcpy(base, rData, bytes) } }

        if mixMicFIFO && micFIFO.availableFrames > 0 {
            scratchLeft.withUnsafeMutableBufferPointer { lBuf in
                scratchRight.withUnsafeMutableBufferPointer { rBuf in
                    if let lb = lBuf.baseAddress, let rb = rBuf.baseAddress {
                        micFIFO.pop(into: lb, right: rb, count: frameCount)
                    }
                }
            }
        }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        return scratchLeft.withUnsafeBufferPointer { lBuf in
            scratchRight.withUnsafeBufferPointer { rBuf in
                guard let lb = lBuf.baseAddress, let rb = rBuf.baseAddress else { return nil }
                return makeInterleavedStereoSampleBuffer(left: lb, right: rb, frameCount: frameCount, pts: pts)
            }
        }
    }

    private func convertSystemBufferFallback(_ sampleBuffer: CMSampleBuffer, mixMicFIFO: Bool) -> CMSampleBuffer? {
        guard let fmtDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(fmtDesc),
              let inFormat = AVAudioFormat(streamDescription: asbdPtr) else {
            return nil
        }
        if micOutputFormat == nil {
            micOutputFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false)
        }
        guard let workFormat = micOutputFormat else { return nil }

        if sysInputFormat?.streamDescription.pointee.mSampleRate != inFormat.streamDescription.pointee.mSampleRate
            || sysInputFormat?.channelCount != inFormat.channelCount
            || sysInputFormat?.commonFormat != inFormat.commonFormat
            || sysInputFormat?.isInterleaved != inFormat.isInterleaved {
            sysInputFormat = inFormat
            sysConverter = AVAudioConverter(from: inFormat, to: workFormat)
        }
        guard let converter = sysConverter else { return nil }

        let srcFrames = AVAudioFrameCount(CMSampleBufferGetNumSamples(sampleBuffer))
        guard srcFrames > 0, let inPCM = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: srcFrames) else {
            return nil
        }
        inPCM.frameLength = srcFrames
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sampleBuffer,
            at: 0,
            frameCount: Int32(srcFrames),
            into: inPCM.mutableAudioBufferList
        ) == noErr else {
            return nil
        }

        let ratio = workFormat.sampleRate / max(1.0, inFormat.sampleRate)
        let outCap = max(64, AVAudioFrameCount(Double(srcFrames) * ratio) + 64)
        guard let outPCM = AVAudioPCMBuffer(pcmFormat: workFormat, frameCapacity: outCap) else {
            return nil
        }
        var supplied = false
        var convError: NSError?
        converter.convert(to: outPCM, error: &convError) { _, outStatus in
            if supplied {
                outStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            outStatus.pointee = .haveData
            return inPCM
        }
        guard convError == nil, outPCM.frameLength > 0, let channels = outPCM.floatChannelData else {
            return nil
        }
        let frameCount = Int(outPCM.frameLength)
        let left = channels[0]
        let right = outPCM.format.channelCount >= 2 ? channels[1] : channels[0]
        if mixMicFIFO && micFIFO.availableFrames > 0 {
            micFIFO.pop(into: left, right: right, count: frameCount)
        }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        return makeInterleavedStereoSampleBuffer(left: left, right: right, frameCount: frameCount, pts: pts)
    }

    /// 实测验证通过的 AAC 编码输入格式：48kHz / 2ch / Float32 / Interleaved + CMBlockBuffer 直接拷贝。
    private func makeInterleavedStereoSampleBuffer(
        left: UnsafePointer<Float>,
        right: UnsafePointer<Float>,
        frameCount: Int,
        pts: CMTime
    ) -> CMSampleBuffer? {
        guard frameCount > 0 else { return nil }
        if interleavedFormat == nil {
            interleavedFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: true)
        }
        guard let fmt = interleavedFormat else { return nil }

        let sampleCount = frameCount * 2
        if scratchInterleaved.count < sampleCount {
            scratchInterleaved = [Float](repeating: 0, count: sampleCount)
        }
        for i in 0..<frameCount {
            let l = left[i].isFinite ? max(-1.0, min(1.0, left[i])) : 0
            let r = right[i].isFinite ? max(-1.0, min(1.0, right[i])) : 0
            scratchInterleaved[i * 2] = l
            scratchInterleaved[i * 2 + 1] = r
        }

        let byteCount = sampleCount * MemoryLayout<Float>.size
        var blockBuffer: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteCount,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteCount,
            flags: 0,
            blockBufferOut: &blockBuffer
        ) == kCMBlockBufferNoErr, let bb = blockBuffer else {
            return nil
        }

        let replaceSt = scratchInterleaved.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: bb, offsetIntoDestination: 0, dataLength: byteCount)
        }
        guard replaceSt == kCMBlockBufferNoErr else { return nil }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: Int64(frameCount), timescale: 48_000),
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid
        )
        var sb: CMSampleBuffer?
        let createSt = CMSampleBufferCreate(
            allocator: kCFAllocatorDefault,
            dataBuffer: bb,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: fmt.formatDescription,
            sampleCount: frameCount,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 0,
            sampleSizeArray: nil,
            sampleBufferOut: &sb
        )
        return createSt == noErr ? sb : nil
    }

    /// 正确读取 Non-Interleaved 双声道 Float32 峰值（复用 scratchABLStorage 避免热路径堆分配）
    private func measureFloatPeakLocked(_ sampleBuffer: CMSampleBuffer) -> Float {
        guard let fmtDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fmtDesc)?.pointee,
              (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0,
              asbd.mBitsPerChannel == 32 else {
            return 0
        }
        var sizeNeeded = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &sizeNeeded,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: nil
        )
        guard sizeNeeded > 0 else { return 0 }
        if scratchABLCapacity < sizeNeeded || scratchABLStorage == nil {
            scratchABLStorage?.deallocate()
            scratchABLStorage = UnsafeMutableRawPointer.allocate(byteCount: sizeNeeded, alignment: MemoryLayout<AudioBufferList>.alignment)
            scratchABLCapacity = sizeNeeded
        }
        guard let raw = scratchABLStorage else { return 0 }
        let ablPtr = raw.bindMemory(to: AudioBufferList.self, capacity: 1)
        var blockBuffer: CMBlockBuffer?
        let st = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: ablPtr,
            bufferListSize: sizeNeeded,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard st == noErr else { return 0 }
        let buffers = UnsafeMutableAudioBufferListPointer(ablPtr)
        var peak: Float = 0
        for buf in buffers {
            guard let data = buf.mData, buf.mDataByteSize >= 4 else { continue }
            let count = Int(buf.mDataByteSize) / 4
            let floats = data.assumingMemoryBound(to: Float.self)
            let step = max(1, count / 128)
            var i = 0
            while i < count {
                let v = abs(floats[i])
                if v.isFinite, v > peak { peak = v }
                i += step
            }
        }
        return peak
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

    /// 动态更新录屏内容过滤（用于录制期开启/关闭批注叠加窗，或切换穿透态）
    func updateAnnotationWindows(
        _ includedWindowNumbers: [Int],
        excludingToolbarWindowNumbers: [Int] = []
    ) async {
        let stateSnapshot: (SCStream?, RecordingTarget?, RecordingConfig?, SCStreamConfiguration?, [Int], UInt64, Bool) = writerQueue.sync {
            self.annotationFilterGeneration &+= 1
            return (
                self.stream,
                self.activeTarget,
                self.activeConfig,
                self.activeStreamConfig,
                self.alwaysExcludedOverlayWindowNumbers,
                self.annotationFilterGeneration,
                self.isStopping
            )
        }
        guard let scStream = stateSnapshot.0,
              let target = stateSnapshot.1,
              let config = stateSnapshot.2,
              !stateSnapshot.6 else {
            return
        }
        let baseStreamConfig = stateSnapshot.3
        let myGen = stateSnapshot.5

        func isStillCurrent() -> Bool {
            writerQueue.sync {
                !self.isStopping && self.annotationFilterGeneration == myGen
            }
        }

        let excludedExtra = stateSnapshot.4 + excludingToolbarWindowNumbers
        var built: (filter: SCContentFilter, display: SCDisplay?, window: SCWindow?, missingIncludedIDs: [Int], windowUnionRect: CGRect?)?
        do {
            var content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            guard isStillCurrent() else { return }
            var candidate = try buildContentFilter(
                content: content,
                target: target,
                config: config,
                includedOverlayWindowNumbers: includedWindowNumbers,
                excludedExtraWindowNumbers: excludedExtra
            )
            if !includedWindowNumbers.isEmpty && !candidate.missingIncludedIDs.isEmpty {
                try? await Task.sleep(nanoseconds: 50_000_000)
                guard isStillCurrent() else { return }
                content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                guard isStillCurrent() else { return }
                candidate = try buildContentFilter(
                    content: content,
                    target: target,
                    config: config,
                    includedOverlayWindowNumbers: includedWindowNumbers,
                    excludedExtraWindowNumbers: excludedExtra
                )
            }
            if !includedWindowNumbers.isEmpty && !candidate.missingIncludedIDs.isEmpty {
                onLog?("批注覆盖窗尚未出现在 SCShareableContent：\(candidate.missingIncludedIDs)")
                DispatchQueue.main.async {
                    self.onNotice?("未能将批注画面加入录制，请重试")
                }
                return
            }
            built = candidate
        } catch {
            guard isStillCurrent() else { return }
            onLog?("枚举批注过滤窗口失败：\(error.localizedDescription)")
            DispatchQueue.main.async {
                self.onNotice?("未能将批注画面加入录制，请重试")
            }
            return
        }

        guard let result = built, isStillCurrent() else { return }
        do {
            try await scStream.updateContentFilter(result.filter)
            if case .window = target, let baseCfg = baseStreamConfig {
                if let unionRect = result.windowUnionRect, let scDisplay = result.display {
                    let localX = max(0, unionRect.minX - scDisplay.frame.minX)
                    let localY = max(0, unionRect.minY - scDisplay.frame.minY)
                    let localW = max(2, min(scDisplay.frame.width - localX, unionRect.width))
                    let localH = max(2, min(scDisplay.frame.height - localY, unionRect.height))
                    let updatedCfg = makeStreamConfigCopy(
                        from: baseCfg,
                        sourceRect: CGRect(x: localX, y: localY, width: localW, height: localH),
                        ignoreShadowsSingleWindow: false
                    )
                    try? await scStream.updateConfiguration(updatedCfg)
                } else {
                    let restoredCfg = makeStreamConfigCopy(
                        from: baseCfg,
                        sourceRect: .zero,
                        ignoreShadowsSingleWindow: true
                    )
                    try? await scStream.updateConfiguration(restoredCfg)
                }
            }
        } catch {
            guard isStillCurrent() else { return }
            if case .window = target, !includedWindowNumbers.isEmpty, let scWindow = result.window {
                let fallback = SCContentFilter(desktopIndependentWindow: scWindow)
                try? await scStream.updateContentFilter(fallback)
                if let baseCfg = baseStreamConfig {
                    let restoredCfg = makeStreamConfigCopy(from: baseCfg, sourceRect: .zero, ignoreShadowsSingleWindow: true)
                    try? await scStream.updateConfiguration(restoredCfg)
                }
                onLog?("单窗口录制叠加批注失败，已回退单窗口过滤：\(error.localizedDescription)")
                DispatchQueue.main.async {
                    self.onNotice?("单窗口录制暂不支持叠加批注，请改用「录制区域」或「录制全屏」")
                }
            } else {
                onLog?("更新批注内容过滤失败：\(error.localizedDescription)")
                DispatchQueue.main.async {
                    self.onNotice?("未能将批注画面加入录制，请重试")
                }
            }
        }
    }

    private func makeStreamConfigCopy(
        from base: SCStreamConfiguration,
        sourceRect: CGRect,
        ignoreShadowsSingleWindow: Bool
    ) -> SCStreamConfiguration {
        let cfg = SCStreamConfiguration()
        cfg.pixelFormat = base.pixelFormat
        cfg.showsCursor = base.showsCursor
        cfg.capturesAudio = base.capturesAudio
        cfg.excludesCurrentProcessAudio = base.excludesCurrentProcessAudio
        cfg.sampleRate = base.sampleRate
        cfg.channelCount = base.channelCount
        cfg.queueDepth = base.queueDepth
        cfg.scalesToFit = base.scalesToFit
        cfg.minimumFrameInterval = base.minimumFrameInterval
        cfg.width = base.width
        cfg.height = base.height
        cfg.sourceRect = sourceRect
        cfg.ignoreShadowsSingleWindow = ignoreShadowsSingleWindow
        return cfg
    }

    private func buildContentFilter(
        content: SCShareableContent,
        target: RecordingTarget,
        config: RecordingConfig,
        includedOverlayWindowNumbers: [Int],
        excludedExtraWindowNumbers: [Int]
    ) throws -> (filter: SCContentFilter, display: SCDisplay?, window: SCWindow?, missingIncludedIDs: [Int], windowUnionRect: CGRect?) {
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
        let isExcludingSelf = config.excludeSelf && selfBundleID.map { id in
            excludedApps.contains(where: { $0.bundleIdentifier == id })
        } ?? false

        let excludedExtraSet = Set(excludedExtraWindowNumbers.map { CGWindowID($0) })
        let excludedExtraSCWindows = content.windows.filter { excludedExtraSet.contains($0.windowID) }

        let includedSet = Set(includedOverlayWindowNumbers.map { CGWindowID($0) })
        let includedOverlaySCWindows = content.windows.filter { includedSet.contains($0.windowID) }
        let foundIncludedIDs = Set(includedOverlaySCWindows.map { Int($0.windowID) })
        let missingIncludedIDs = includedOverlayWindowNumbers.filter { !foundIncludedIDs.contains($0) }

        switch target {
        case .display(let displayID, _, _), .region(let displayID, _, _, _):
            guard let scDisplay = content.displays.first(where: { $0.displayID == displayID }) else {
                throw ScreenRecordingError.displayNotFound(displayID)
            }
            let filter: SCContentFilter
            if isExcludingSelf {
                filter = SCContentFilter(
                    display: scDisplay,
                    excludingApplications: excludedApps,
                    exceptingWindows: includedOverlaySCWindows
                )
            } else if !excludedApps.isEmpty {
                // Apple SCStream.h:180-186 语义：当排除特定应用列表时，exceptingWindows 实为"额外排除"语义
                filter = SCContentFilter(
                    display: scDisplay,
                    excludingApplications: excludedApps,
                    exceptingWindows: excludedExtraSCWindows
                )
            } else {
                filter = SCContentFilter(display: scDisplay, excludingWindows: excludedExtraSCWindows)
            }
            return (filter, scDisplay, nil, missingIncludedIDs, nil)

        case .window(let windowID, _, _, _, _):
            guard let scWindow = content.windows.first(where: { $0.windowID == windowID }) else {
                throw ScreenRecordingError.windowNotFound(windowID)
            }
            if includedOverlaySCWindows.isEmpty {
                let filter = SCContentFilter(desktopIndependentWindow: scWindow)
                return (filter, nil, scWindow, missingIncludedIDs, nil)
            } else {
                guard let scDisplay = content.displays.first(where: { $0.frame.intersects(scWindow.frame) }) ?? content.displays.first else {
                    throw ScreenRecordingError.windowNotFound(windowID)
                }
                let filter = SCContentFilter(
                    display: scDisplay,
                    including: [scWindow] + includedOverlaySCWindows
                )
                let unionRect = includedOverlaySCWindows.reduce(scWindow.frame) { $0.union($1.frame) }
                return (filter, scDisplay, scWindow, missingIncludedIDs, unionRect)
            }
        }
    }

    private func buildFilterAndConfig(
        content: SCShareableContent,
        target: RecordingTarget,
        config: RecordingConfig,
        excludedOverlayWindowNumbers: [Int]
    ) throws -> (SCContentFilter, SCStreamConfiguration, Int, Int) {
        let built = try buildContentFilter(
            content: content,
            target: target,
            config: config,
            includedOverlayWindowNumbers: [],
            excludedExtraWindowNumbers: excludedOverlayWindowNumbers
        )
        let filter = built.filter

        let streamConfig = SCStreamConfiguration()
        streamConfig.pixelFormat = kCVPixelFormatType_32BGRA
        streamConfig.showsCursor = config.showsCursor
        streamConfig.capturesAudio = config.recordSystemAudio
        streamConfig.excludesCurrentProcessAudio = true
        streamConfig.sampleRate = 48_000
        streamConfig.channelCount = 2
        streamConfig.queueDepth = 3 // 降低 50% IOSurface 帧缓冲占用，硬编实时录制足够
        streamConfig.scalesToFit = true
        streamConfig.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(config.frameRate.rawValue))

        let capRaw = UserDefaults.standard.string(forKey: AppSettings.screenRecordResolutionCap)
        let maxLongEdge = ScreenRecordingPolicy.effectiveMaxLongEdge(
            isHEVC: config.codec.isHEVC,
            capRawValue: capRaw
        )
        let dims: (width: Int, height: Int)

        switch target {
        case .display(_, let frame, let scaleFactor):
            dims = ScreenRecordingPolicy.pixelDimensions(pointSize: frame.size, scaleFactor: scaleFactor, maxLongEdge: maxLongEdge)
            streamConfig.width = dims.width
            streamConfig.height = dims.height

        case .region(_, let globalRect, let screenFrame, let scaleFactor):
            let localX = max(0, globalRect.minX - screenFrame.minX)
            let localY = max(0, screenFrame.maxY - globalRect.maxY)
            let localW = max(2, min(screenFrame.width - localX, globalRect.width))
            let localH = max(2, min(screenFrame.height - localY, globalRect.height))
            streamConfig.sourceRect = CGRect(x: localX, y: localY, width: localW, height: localH)
            dims = ScreenRecordingPolicy.pixelDimensions(pointSize: CGSize(width: localW, height: localH), scaleFactor: scaleFactor, maxLongEdge: maxLongEdge)
            streamConfig.width = dims.width
            streamConfig.height = dims.height

        case .window(_, _, let frame, let scaleFactor, _):
            dims = ScreenRecordingPolicy.pixelDimensions(pointSize: frame.size, scaleFactor: scaleFactor, maxLongEdge: maxLongEdge)
            streamConfig.width = dims.width
            streamConfig.height = dims.height
            streamConfig.ignoreShadowsSingleWindow = true
        }

        return (filter, streamConfig, dims.width, dims.height)
    }

    private func releaseResources() {
        writerQueue.async {
            if let eng = self.micEngine {
                eng.inputNode.removeTap(onBus: 0)
                eng.stop()
            }
            self.micEngine = nil
            self.micEngineConverter = nil
            self.micEngineInputFormat = nil
            if let ms = self.micSession {
                for input in ms.inputs { ms.removeInput(input) }
                for output in ms.outputs {
                    if let ao = output as? AVCaptureAudioDataOutput {
                        ao.setSampleBufferDelegate(nil, queue: nil)
                    }
                    ms.removeOutput(output)
                }
            }
            self.stream = nil
            self.receiver = nil
            self.activeTarget = nil
            self.activeConfig = nil
            self.activeStreamConfig = nil
            self.alwaysExcludedOverlayWindowNumbers = []
            self.annotationFilterGeneration &+= 1
            self.micSession = nil
            self.micReceiver = nil
            self.micEngineRingBuffer?.clear()
            self.micEngineRingBuffer = nil
            self.micConverter = nil
            self.micInputFormat = nil
            self.micOutputFormat = nil
            self.interleavedFormat = nil
            self.sysConverter = nil
            self.sysInputFormat = nil
            self.micFIFO.clear()
            self.micOnlyAnchorPTS = nil
            self.micOnlySampleCursor = 0
            self.micCleaner.reset()
            self.scratchMicTapSamples.removeAll(keepingCapacity: false)
            self.scratchMono.removeAll(keepingCapacity: false)
            self.scratchLeft.removeAll(keepingCapacity: false)
            self.scratchRight.removeAll(keepingCapacity: false)
            self.scratchInterleaved.removeAll(keepingCapacity: false)
            self.scratchABLStorage?.deallocate()
            self.scratchABLStorage = nil
            self.scratchABLCapacity = 0
            self.assetWriter = nil
            self.videoInput = nil
            self.audioInput = nil
            self.outputURL = nil
            self.lastRawVideoPTS = nil
            self.pauseClock.reset()
            malloc_zone_pressure_relief(nil, 0)
        }
        // 延迟补释放：等待 VideoToolbox / SCStream 异步池退回后再还一次空闲页
        writerQueue.asyncAfter(deadline: .now() + 0.35) {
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

    /// 一次性拉取全部可录制窗口（含后台、其他桌面 Space 与隐藏应用，如企业微信/Safari）及其真实缩略图。
    static func fetchAllWindowsAndThumbnails(maxWidth: Int = 320) async -> (candidates: [RecordingWindowCandidate], thumbnails: [CGWindowID: CGImage]) {
        guard CGPreflightScreenCaptureAccess(),
              let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false) else {
            return ([], [:])
        }
        let selfPID = ProcessInfo.processInfo.processIdentifier
        let primaryMaxY = NSScreen.screens.first(where: { $0.displayID == CGMainDisplayID() })?.frame.maxY
            ?? NSScreen.main?.frame.maxY ?? 0

        var matchedWindows: [(candidate: RecordingWindowCandidate, scWindow: SCWindow)] = []
        for win in content.windows {
            guard let app = win.owningApplication else { continue }
            let bid = app.bundleIdentifier
            if ScreenRecordingPolicy.isExcludedSystemWindowBundleID(bid) { continue }
            let title = win.title ?? ""
            if bid.lowercased() == "com.apple.finder" && title.isEmpty { continue }
            // 后台/隐藏应用若为无标题辅助内部窗则跳过；有标题主窗（企业微信、Safari 等）全部保留
            if !win.isOnScreen && title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }

            let cgRect = win.frame
            guard ScreenRecordingPolicy.isValidWindowCandidate(
                layer: win.windowLayer,
                width: cgRect.width,
                height: cgRect.height,
                alpha: 1.0,
                isSelfProcess: app.processID == selfPID
            ) else {
                continue
            }
            let appKitRect = CGRect(
                x: cgRect.minX,
                y: primaryMaxY - cgRect.maxY,
                width: cgRect.width,
                height: cgRect.height
            )
            let screen = NSScreen.screens.first { $0.frame.intersects(appKitRect) } ?? NSScreen.main
            let scale = screen?.backingScaleFactor ?? 2.0
            let appName = app.applicationName.isEmpty ? bid : app.applicationName
            let cand = RecordingWindowCandidate(
                windowID: win.windowID,
                ownerPID: app.processID,
                appName: appName,
                bundleID: bid,
                title: title,
                globalRect: appKitRect,
                scaleFactor: scale,
                isOnScreen: win.isOnScreen
            )
            matchedWindows.append((cand, win))
        }

        // 在屏幕上的窗口排前面，后台/隐藏的排后面，同类按应用名排序
        matchedWindows.sort { lhs, rhs in
            if lhs.candidate.isOnScreen != rhs.candidate.isOnScreen {
                return lhs.candidate.isOnScreen && !rhs.candidate.isOnScreen
            }
            return lhs.candidate.appName.localizedCaseInsensitiveCompare(rhs.candidate.appName) == .orderedAscending
        }

        var thumbMap: [CGWindowID: CGImage] = [:]
        for item in matchedWindows {
            if Task.isCancelled { break }
            let scWin = item.scWindow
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
                thumbMap[scWin.windowID] = img
            }
        }
        return (matchedWindows.map(\.candidate), thumbMap)
    }

    static func captureDisplayThumbnail(displayID: CGDirectDisplayID, maxWidth: Int = 360) -> CGImage? {
        autoreleasepool {
            guard let img = CGDisplayCreateImage(displayID) else { return nil }
            let w = img.width
            let h = img.height
            guard w > maxWidth, w > 0, h > 0 else { return img }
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
                return img
            }
            ctx.interpolationQuality = .medium
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: tw, height: th))
            return ctx.makeImage() ?? img
        }
    }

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
