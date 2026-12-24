// Copyright 2026 Toolbox. All rights reserved.
//
// LongScreenshotService.swift
// 纯手动长截图抓帧与增量拼接引擎（v4：ScrollSnap 同源 1:1 垂直配准 + Vision 双验 + position 追踪）：
// - 抓帧层：会话期临时 SCStream（30fps 脏帧驱动，平时 0 驻留，静止时 CPU ≈ 0%）+ SCScreenshotManager 兜底
// - 配准层：1:1 垂直原高 × ≤96 宽灰度采样（无垂直压缩误差）+ VNTranslationalImageRegistrationRequest 提议
//           + ScrollSnapOffsetMatcher 3 列独立权重 + 扔掉误差最大的前 1/3 行（天然免疫粘性栏与水印）
// - 合成层：position 绝对 Y 追踪（回滚不重复拼接）+ refreshHeight 末尾刷新（消除渲染未完残影）
//           + 增量片段数组（仅替换末尾段、不 O(N²) 重建整张巨图，完成时一次性合成）。

import CoreGraphics
import CoreMedia
import CoreVideo
import Darwin
import Foundation
import ScreenCaptureKit
import Vision

/// 单帧处理后的轻量快照（用于实时更新缩略预览浮窗）
struct LongScreenshotUpdate: @unchecked Sendable {
    enum Kind: Sendable {
        case initial
        case appended(deltaPx: Int, confidence: Double)
        case noMovement
        case scrolledUp
        case lowConfidence(reason: String)
        case limitReached
    }

    let kind: Kind
    let totalWidthPx: Int
    let totalHeightPx: Int
    let frameCount: Int
    let previewStrip: CGImage?
    let trimBottomRatioOfLastHeight: CGFloat
    let footerPreview: CGImage?
}

/// 合成完成后的全分辨率长图结果
struct LongScreenshotResult: @unchecked Sendable {
    let image: CGImage
    let pointWidth: CGFloat
    let pointHeight: CGFloat
    let scaleFactor: CGFloat
    let frameCount: Int
}

/// 从 BGRA 内存直接提取 1:1 垂直原高 × ≤96 宽灰度帧 & 独立物化裁剪条带
private struct FastBGRAView {
    let width: Int
    let height: Int
    let bytesPerRow: Int
    let bytesPerPixel: Int
    let basePtr: UnsafePointer<UInt8>
    let isBGRA: Bool
    let hasAlphaFirst: Bool

    /// 生成 width = min(96, w), height = h（完全不压缩垂直高度！）的灰度采样帧
    func makeColumnFrame(maxWidth: Int = ScrollSnapOffsetMatcher.maximumSampleWidth) -> LongScreenshotColumnFrame? {
        let sw = max(3, min(maxWidth, width))
        let sh = height
        guard sh >= 8 else { return nil }
        var out = [UInt8](repeating: 0, count: sw * sh)
        for y in 0..<sh {
            let srcRow = basePtr + y * bytesPerRow
            let dstRow = y * sw
            for sx in 0..<sw {
                let x0 = (sx * width) / sw
                let x1 = max(x0 + 1, ((sx + 1) * width) / sw)
                let span = x1 - x0
                let step = span > 8 ? max(2, span / 5) : 1
                var sum = 0
                var count = 0
                var x = x0
                while x < x1 {
                    let off = x * bytesPerPixel
                    let b0 = Int(srcRow[off])
                    let b1 = Int(srcRow[off + 1])
                    let b2 = Int(srcRow[off + 2])
                    let r: Int; let g: Int; let b: Int
                    if isBGRA {
                        if hasAlphaFirst { b = b0; g = b1; r = b2 }
                        else { r = b2; g = b1; b = b0 }
                    } else if hasAlphaFirst && bytesPerPixel >= 4 {
                        r = b1; g = b2; b = Int(srcRow[off + 3])
                    } else {
                        r = b0; g = b1; b = b2
                    }
                    sum += (r * 77 + g * 150 + b * 29) >> 8
                    count += 1
                    x += step
                }
                out[dstRow + sx] = count > 0 ? UInt8(sum / count) : 0
            }
        }
        return LongScreenshotColumnFrame(width: sw, height: sh, pixels: out)
    }

    /// 独立物化裁剪区域为 CGImage（断开对 CVPixelBuffer / IOSurface 的引用）
    func materializeCropBGRA(yStart: Int, height cropH: Int) -> CGImage? {
        let y0 = max(0, min(yStart, height - 1))
        let h = max(1, min(cropH, height - y0))
        let w = width
        let dstBytesPerRow = w * 4
        var dst = Data(count: dstBytesPerRow * h)
        let ok = dst.withUnsafeMutableBytes { raw -> Bool in
            guard let dstPtr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return false }
            for row in 0..<h {
                let srcRow = basePtr + (y0 + row) * bytesPerRow
                let dstRow = dstPtr + row * dstBytesPerRow
                if isBGRA && hasAlphaFirst && bytesPerPixel == 4 {
                    memcpy(dstRow, srcRow, dstBytesPerRow)
                } else {
                    for x in 0..<w {
                        let s = x * bytesPerPixel
                        let d = x * 4
                        let b0 = srcRow[s]
                        let b1 = srcRow[s + 1]
                        let b2 = srcRow[s + 2]
                        let a: UInt8 = bytesPerPixel >= 4 ? srcRow[s + 3] : 255
                        if isBGRA && hasAlphaFirst {
                            dstRow[d] = b0; dstRow[d + 1] = b1; dstRow[d + 2] = b2; dstRow[d + 3] = a
                        } else {
                            dstRow[d] = b2; dstRow[d + 1] = b1; dstRow[d + 2] = b0; dstRow[d + 3] = a
                        }
                    }
                }
            }
            return true
        }
        guard ok, let provider = CGDataProvider(data: dst as CFData) else { return nil }
        let bitmapInfo: CGBitmapInfo = [
            .byteOrder32Little,
            CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue),
        ]
        return CGImage(
            width: w,
            height: h,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: dstBytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }
}

/// SCStream 输出代理
private final class StreamFrameReceiver: NSObject, SCStreamOutput, SCStreamDelegate {
    var onFrame: ((CMSampleBuffer) -> Void)?
    var onStreamError: ((Error) -> Void)?

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen else { return }
        onFrame?(sampleBuffer)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onStreamError?(error)
    }
}

/// 串行执行的长截图拼接引擎（ScrollSnap 同源 1:1 垂直配准 + Vision 双验）
final class LongScreenshotEngine: @unchecked Sendable {

    private let contentCache = ContentCache()
    private let config: LongScreenshotConfig
    private let displayID: CGDirectDisplayID
    private let displayFrame: CGRect
    private let globalSelectionRect: CGRect
    private let scaleFactor: CGFloat
    private let excludedWindowNumbers: Set<CGWindowID>

    var onUpdate: ((LongScreenshotUpdate) -> Void)?
    var onLog: ((String) -> Void)?

    private var stream: SCStream?
    private var receiver: StreamFrameReceiver?
    private var isStopped = false

    /// 增量画布状态（等价于 ScrollSnap 的 stitched + position + lastAppendHeight，但避免每帧整图重绘！）
    /// 关键修复：
    /// 1. 维护 activeTailStartPx（当前可被后续稳定帧覆盖刷新的末尾段起始绝对 Y），
    ///    而不是拿 growth 去和整个 tail.height 比较（旧写法第 2 帧起永远 false！）。
    /// 2. 切条带默认留 bottomSafeMargin = 16px 避开选区底边的分隔线/边框/抗锯齿边缘，
    ///    避免每条 strip 都把底边 2px 白线印进长图；仅在 stopAndFinalize 时补齐最后 16px。
    private var baseImage: CGImage?
    private var tailStrips: [CGImage] = []
    private var tailStartYs: [Int] = []        // 与 tailStrips 一一对应的画布绝对 topY
    private var canvasHeightPx: Int = 0
    private var pixelWidth: Int = 0
    private let bottomSafeMarginPx: Int = 16   // 避开底边 1~2px 窗口分割线

    /// 上一张可靠配准的参考帧
    private var previousImage: CGImage?
    private var previousColumnFrame: LongScreenshotColumnFrame?
    private var positionPx: Int = 0
    private var frameCount: Int = 0
    private var committedBottomMargin: Int = 0 // 仅结束收尾时置 0 补齐最底端
    private var finalBottomPatch: CGImage?     // 最新一帧完整的最底端 16px（收尾贴底用）

    // 诊断计数
    private var rawFramesSeen: Int = 0
    private var visionHits: Int = 0
    private var pixelHits: Int = 0
    private var lowConfCount: Int = 0
    private var backtrackCount: Int = 0
    private var noMoveCount: Int = 0
    private var maxMatchError: Double = 0

    private let workQueue = DispatchQueue(label: "com.toolbox.screenshot.long.engine", qos: .userInitiated)
    private var isCapturingFallback = false

    init(
        displayID: CGDirectDisplayID,
        displayFrame: CGRect,
        globalSelectionRect: CGRect,
        scaleFactor: CGFloat,
        excludedWindowNumbers: Set<CGWindowID>,
        config: LongScreenshotConfig = .init()
    ) {
        self.displayID = displayID
        self.displayFrame = displayFrame
        self.globalSelectionRect = globalSelectionRect
        self.scaleFactor = max(1, scaleFactor)
        self.excludedWindowNumbers = excludedWindowNumbers
        self.config = config
    }

    // MARK: - 生命周期

    func startStream() async -> Bool {
        do {
            let (filter, scConfig) = try await buildFilterAndConfig(forStream: true)
            let recv = StreamFrameReceiver()
            recv.onFrame = { [weak self] sb in
                self?.handleStreamSampleBuffer(sb)
            }
            recv.onStreamError = { [weak self] err in
                self?.onLog?("长截图 SCStream 异常停止: \(err.localizedDescription)")
            }
            let scStream = SCStream(filter: filter, configuration: scConfig, delegate: recv)
            try scStream.addStreamOutput(recv, type: .screen, sampleHandlerQueue: workQueue)
            try await scStream.startCapture()

            guard !isStopped else {
                try? await scStream.stopCapture()
                return false
            }
            workQueue.sync {
                self.receiver = recv
                self.stream = scStream
            }
            onLog?("长截图已启动临时 SCStream（ScrollSnap 1:1 垂直配准，rect=\(Int(scConfig.sourceRect.width))x\(Int(scConfig.sourceRect.height))pt, out=\(scConfig.width)x\(scConfig.height)px）")
            return true
        } catch {
            onLog?("长截图 SCStream 启动失败，回退单帧模式: \(error.localizedDescription)")
            return false
        }
    }

    func captureStep() async -> LongScreenshotUpdate? {
        let canProceed = workQueue.sync { () -> Bool in
            guard !isStopped, !isCapturingFallback else { return false }
            isCapturingFallback = true
            return true
        }
        guard canProceed else { return nil }
        defer { workQueue.sync { isCapturingFallback = false } }

        guard let cgImage = await captureRegionImageFallback() else { return nil }
        return await withCheckedContinuation { continuation in
            workQueue.async {
                guard !self.isStopped else {
                    continuation.resume(returning: nil)
                    return
                }
                let update = self.ingestCGImage(cgImage)
                continuation.resume(returning: update)
            }
        }
    }

    func stopAndFinalize() async -> LongScreenshotResult? {
        let activeStream: SCStream? = workQueue.sync {
            self.isStopped = true
            let s = self.stream
            self.stream = nil
            self.receiver = nil
            return s
        }
        if let activeStream {
            try? await activeStream.stopCapture()
        }

        let summary: String = workQueue.sync {
            // 收尾时补齐最底端预留的 16px 安全边，确保聊天底部最后一行完整不缺
            if let patch = self.finalBottomPatch, patch.height > 0, self.committedBottomMargin > 0 {
                self.tailStrips.append(patch)
                self.tailStartYs.append(self.canvasHeightPx)
                self.canvasHeightPx += patch.height
                self.committedBottomMargin = 0
                self.finalBottomPatch = nil
            }
            return "长截图采集结束(v5)：rawFrames=\(rawFramesSeen), strips=\(tailStrips.count), stitched=\(frameCount), total=\(pixelWidth)x\(canvasHeightPx), visionHits=\(visionHits), pixelHits=\(pixelHits), noMove=\(noMoveCount), backtrack=\(backtrackCount), lowConf=\(lowConfCount), maxErr=\(String(format: "%.2f", maxMatchError))"
        }
        onLog?(summary)

        let result: LongScreenshotResult? = await withCheckedContinuation { continuation in
            workQueue.async {
                let built = autoreleasepool { self.buildCompositeLocked() }
                // 合成完成后立即清空全部中间条带与参考帧，防止大块 CGImage 驻留进程内存
                self.clearBuffersLocked()
                malloc_zone_pressure_relief(nil, 0)
                continuation.resume(returning: built)
            }
        }
        await contentCache.invalidate()
        return result
    }

    func resetAndRelease() {
        let activeStream: SCStream? = workQueue.sync {
            self.isStopped = true
            let s = self.stream
            self.stream = nil
            self.receiver = nil
            self.clearBuffersLocked()
            return s
        }
        if let activeStream {
            Task { try? await activeStream.stopCapture() }
        }
        workQueue.async {
            malloc_zone_pressure_relief(nil, 0)
        }
        Task { await contentCache.invalidate() }
    }

    private func clearBuffersLocked() {
        baseImage = nil
        tailStrips.removeAll()
        tailStartYs.removeAll()
        canvasHeightPx = 0
        pixelWidth = 0
        previousImage = nil
        previousColumnFrame = nil
        positionPx = 0
        frameCount = 0
        committedBottomMargin = 0
        finalBottomPatch = nil
    }

    // MARK: - SCK 配置

    private func buildFilterAndConfig(forStream: Bool) async throws -> (SCContentFilter, SCStreamConfiguration) {
        let content = try await contentCache.content()
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
            throw CaptureError.displayNotFound(displayID)
        }
        let excludedWindows = content.windows.filter { excludedWindowNumbers.contains($0.windowID) }
        let filter = SCContentFilter(display: display, excludingWindows: excludedWindows)

        let localRect = LongScreenshotPolicy.displayLocalSourceRect(
            globalRect: globalSelectionRect,
            displayFrame: displayFrame
        )
        let scConfig = SCStreamConfiguration()
        scConfig.sourceRect = localRect
        let rawW = max(20, Int((localRect.width * scaleFactor).rounded()))
        let rawH = max(20, Int((localRect.height * scaleFactor).rounded()))
        scConfig.width = rawW & ~1
        scConfig.height = rawH & ~1
        scConfig.showsCursor = false
        scConfig.scalesToFit = false
        scConfig.pixelFormat = kCVPixelFormatType_32BGRA
        if forStream {
            scConfig.minimumFrameInterval = CMTime(value: 1, timescale: 30)
            scConfig.queueDepth = 3
        }
        if #available(macOS 14.0, *) {
            scConfig.ignoreShadowsDisplay = true
        }
        return (filter, scConfig)
    }

    private func captureRegionImageFallback() async -> CGImage? {
        do {
            let (filter, scConfig) = try await buildFilterAndConfig(forStream: false)
            return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: scConfig)
        } catch {
            onLog?("长截图单帧捕获失败: \(error.localizedDescription)")
            return nil
        }
    }

    // MARK: - SCStream 回调（运行于 workQueue）

    private func handleStreamSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        autoreleasepool {
            guard !isStopped else { return }
            guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
                  let firstAtt = attachments.first,
                  let statusRaw = firstAtt[.status] as? Int,
                  let status = SCFrameStatus(rawValue: statusRaw),
                  status == .complete else {
                return
            }
            guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

            guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }
            let width = CVPixelBufferGetWidth(pixelBuffer)
            let height = CVPixelBufferGetHeight(pixelBuffer)
            let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
            guard width >= 20, height >= 20 else { return }

            rawFramesSeen += 1
            let view = FastBGRAView(
                width: width,
                height: height,
                bytesPerRow: bytesPerRow,
                bytesPerPixel: 4,
                basePtr: base.assumingMemoryBound(to: UInt8.self),
                isBGRA: true,
                hasAlphaFirst: true
            )
            if let update = ingestFrameView(view) {
                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.isStopped else { return }
                    self.onUpdate?(update)
                }
            }
        }
    }

    private func ingestCGImage(_ image: CGImage) -> LongScreenshotUpdate? {
        guard let cfData = image.dataProvider?.data,
              let ptr = CFDataGetBytePtr(cfData) else { return nil }
        rawFramesSeen += 1
        let byteOrder = image.bitmapInfo.intersection(.byteOrderMask)
        let alpha = image.alphaInfo
        let view = FastBGRAView(
            width: image.width,
            height: image.height,
            bytesPerRow: image.bytesPerRow,
            bytesPerPixel: max(3, image.bitsPerPixel / 8),
            basePtr: ptr,
            isBGRA: byteOrder == .byteOrder32Little,
            hasAlphaFirst: (alpha == .premultipliedFirst || alpha == .first || alpha == .noneSkipFirst)
        )
        return ingestFrameView(view)
    }

    // MARK: - 核心拼接（ScrollSnap 同源逻辑 + 增量条带防爆内存）

    private func ingestFrameView(_ currView: FastBGRAView) -> LongScreenshotUpdate? {
        guard let currColFrame = currView.makeColumnFrame() else { return nil }

        let safeMargin = min(bottomSafeMarginPx, max(0, currView.height / 20))
        let effectiveH = currView.height - safeMargin

        // 首帧
        guard let prevImg = previousImage,
              let prevColFrame = previousColumnFrame,
              baseImage != nil else {
            guard let full = currView.materializeCropBGRA(yStart: 0, height: effectiveH) else { return nil }
            baseImage = full
            tailStrips.removeAll()
            tailStartYs.removeAll()
            canvasHeightPx = full.height
            pixelWidth = full.width
            previousImage = currView.materializeCropBGRA(yStart: 0, height: currView.height)
            previousColumnFrame = currColFrame
            positionPx = 0
            frameCount = 1
            committedBottomMargin = safeMargin
            if safeMargin > 0 {
                finalBottomPatch = currView.materializeCropBGRA(yStart: effectiveH, height: safeMargin)
            } else {
                finalBottomPatch = nil
            }
            onLog?("长截图首帧已就绪：\(full.width)x\(currView.height)px (effectiveH=\(effectiveH), margin=\(safeMargin))")
            return LongScreenshotUpdate(
                kind: .initial,
                totalWidthPx: full.width,
                totalHeightPx: currView.height,
                frameCount: 1,
                previewStrip: full,
                trimBottomRatioOfLastHeight: 0,
                footerPreview: nil
            )
        }

        guard currView.width == pixelWidth, currView.height == prevImg.height else {
            return noChangeUpdate(kind: .lowConfidence(reason: "画面尺寸已变化"))
        }

        if currColFrame.pixels == prevColFrame.pixels {
            noMoveCount += 1
            return nil
        }

        // 先物化当前帧供 Vision 与后续参考复用
        guard let currImg = currView.materializeCropBGRA(yStart: 0, height: currView.height) else { return nil }

        // 1. Apple 原生 Vision 位移提议（硬件加速；±ty 同时交给像素检验裁决，彻底免疫符号差异）
        let visionHints = proposeVisionOffsets(current: currImg, previous: prevImg, maxOffset: Int(Double(currImg.height) * 0.85))

        // 2. ScrollSnap 1:1 垂直高度 3 列独立投票 + 扔掉误差最大的前 1/3 行（抗粘性栏/水印）
        guard let match = ScrollSnapOffsetMatcher.estimateOffset(
            current: currColFrame,
            previous: prevColFrame,
            visionHints: visionHints
        ) else {
            lowConfCount += 1
            // 绝不抛弃可靠锚点 previous，等用户稍缓或回退即可接回
            return noChangeUpdate(kind: .lowConfidence(reason: "滚太快了，请放慢速度"))
        }

        if match.fromVisionHint { visionHits += 1 } else { pixelHits += 1 }
        if match.error > maxMatchError { maxMatchError = match.error }

        let dy = match.offsetPx
        if dy == 0 {
            noMoveCount += 1
            return nil
        }

        // 3. 绝对 Y 位置追踪（回滚不重复拼接！）
        let nextPosition = positionPx + dy
        let nextEnd = nextPosition + effectiveH
        let rawGrowth = nextEnd - canvasHeightPx

        if rawGrowth <= 0 {
            if dy < 0 { backtrackCount += 1 }
            positionPx = nextPosition
            previousImage = currImg
            previousColumnFrame = currColFrame
            return nil
        }

        // 检查高度上限
        let remainingAllowed = config.maxTotalHeight - canvasHeightPx - safeMargin
        guard remainingAllowed > 0, frameCount < config.maxFrames else {
            return noChangeUpdate(kind: .limitReached)
        }
        let growth = min(rawGrowth, remainingAllowed)

        // 更新最新最底端补丁（仅在 stopAndFinalize 收尾时贴底，避免每一刀都把底边分割线印进长图！）
        if safeMargin > 0 {
            finalBottomPatch = currView.materializeCropBGRA(yStart: effectiveH, height: safeMargin)
        }

        // 真正的合并覆盖刷新：只要末尾一段的起始 Y 仍位于当前新帧干净内侧（避开顶部可能存在的固定标题栏），
        // 就整段替换为新帧更完整、未受底边裁切影响的高清像素！
        // 结果：哪怕用户滚了 300 帧，最终也只切出极少数 3~6 大段，从根本上消灭横条接缝与白线！
        let topHeaderGuard = Int(Double(currImg.height) * 0.22)
        let trimRatio: CGFloat
        let newStrip: CGImage

        if let lastStartY = tailStartYs.last,
           !tailStrips.isEmpty,
           growth == rawGrowth,
           (lastStartY - nextPosition) >= topHeaderGuard,
           (lastStartY - nextPosition) < effectiveH {
            let localStart = lastStartY - nextPosition
            let replaceH = effectiveH - localStart
            guard replaceH > 0,
                  let merged = currView.materializeCropBGRA(yStart: localStart, height: replaceH) else {
                return nil
            }
            tailStrips[tailStrips.count - 1] = merged
            newStrip = merged
            trimRatio = 1.0
        } else {
            let localStart = max(0, effectiveH - growth)
            let appendH = effectiveH - localStart
            guard appendH > 0,
                  let appended = currView.materializeCropBGRA(yStart: localStart, height: appendH) else {
                return nil
            }
            tailStrips.append(appended)
            tailStartYs.append(canvasHeightPx)
            newStrip = appended
            trimRatio = 0
        }

        canvasHeightPx += growth
        positionPx = nextPosition
        previousImage = currImg
        previousColumnFrame = currColFrame
        frameCount += 1

        return LongScreenshotUpdate(
            kind: .appended(deltaPx: growth, confidence: max(0.0, 1.0 - match.error / 10.0)),
            totalWidthPx: pixelWidth,
            totalHeightPx: canvasHeightPx + safeMargin,
            frameCount: frameCount,
            previewStrip: newStrip,
            trimBottomRatioOfLastHeight: trimRatio,
            footerPreview: nil
        )
    }

    /// 调用 Vision VNTranslationalImageRegistrationRequest 提议竖直位移（|tx| <= 3）
    /// 全程包入 autoreleasepool，确保单帧结束后 Vision / Metal 临时缓冲立即释放。
    private func proposeVisionOffsets(current: CGImage, previous: CGImage, maxOffset: Int) -> [Int] {
        autoreleasepool {
            let request = VNTranslationalImageRegistrationRequest(targetedCGImage: previous)
            let handler = VNImageRequestHandler(cgImage: current, options: [:])
            do {
                try handler.perform([request])
            } catch {
                return []
            }
            guard let obs = request.results?.first as? VNImageTranslationAlignmentObservation else {
                return []
            }
            let t = obs.alignmentTransform
            guard abs(t.tx) <= 3.0 else { return [] }
            let ty = Int(t.ty.rounded())
            guard abs(ty) > 0, abs(ty) <= maxOffset else { return [] }
            // 同时提议 +ty 与 -ty，交由 3 列 1:1 真实像素误差裁决唯一正确方向
            return [ty, -ty]
        }
    }

    private func noChangeUpdate(kind: LongScreenshotUpdate.Kind) -> LongScreenshotUpdate {
        LongScreenshotUpdate(
            kind: kind,
            totalWidthPx: pixelWidth,
            totalHeightPx: canvasHeightPx,
            frameCount: frameCount,
            previewStrip: nil,
            trimBottomRatioOfLastHeight: 0,
            footerPreview: nil
        )
    }

    // MARK: - 延迟一次性合成最终长图

    private func buildCompositeLocked() -> LongScreenshotResult? {
        guard let first = baseImage else { return nil }
        let width = first.width
        let totalHeight = min(config.maxTotalHeight, canvasHeightPx)
        guard width > 0, totalHeight > 0 else { return nil }

        let colorSpace = first.colorSpace ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: totalHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        ctx.interpolationQuality = .none

        // CoreGraphics y 向上：从顶向下依次画首帧 + 所有增量条带
        var cursorTop = totalHeight
        let firstH = min(first.height, cursorTop)
        cursorTop -= firstH
        ctx.draw(first, in: CGRect(x: 0, y: cursorTop, width: width, height: firstH))

        for strip in tailStrips {
            if cursorTop <= 0 { break }
            let drawH = min(strip.height, cursorTop)
            cursorTop -= drawH
            ctx.draw(strip, in: CGRect(x: 0, y: cursorTop, width: width, height: drawH))
        }

        guard let finalImage = ctx.makeImage() else { return nil }
        return LongScreenshotResult(
            image: finalImage,
            pointWidth: CGFloat(finalImage.width) / scaleFactor,
            pointHeight: CGFloat(finalImage.height) / scaleFactor,
            scaleFactor: scaleFactor,
            frameCount: frameCount
        )
    }
}
