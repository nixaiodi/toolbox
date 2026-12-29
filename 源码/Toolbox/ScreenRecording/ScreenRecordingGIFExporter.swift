// Copyright 2026 Toolbox. All rights reserved.
//
// ScreenRecordingGIFExporter.swift
// 纯原生 GIF 动图导出工具（AVAssetImageGenerator + ImageIO，无声音、零第三方依赖、逐帧 autoreleasepool 低内存）。

import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum ScreenRecordingGIFError: LocalizedError {
    case emptyVideo
    case destinationFailed
    case finalizeFailed

    var errorDescription: String? {
        switch self {
        case .emptyVideo: return "视频时长过短或无可用画面帧"
        case .destinationFailed: return "无法创建 GIF 文件"
        case .finalizeFailed: return "GIF 写入失败"
        }
    }
}

enum ScreenRecordingGIFExporter {

    /// 提取视频首帧缩略图（供右下角悬浮卡片使用，用完即释放）
    static func extractPosterFrame(from videoURL: URL, maxWidth: CGFloat = 520) async -> CGImage? {
        let asset = AVURLAsset(url: videoURL)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: maxWidth, height: maxWidth)
        gen.requestedTimeToleranceBefore = .zero
        gen.requestedTimeToleranceAfter = CMTime(seconds: 0.25, preferredTimescale: 600)
        do {
            let (img, _) = try await gen.image(at: .zero)
            return img
        } catch {
            return nil
        }
    }

    /// 将视频异步导出为无声循环 GIF（自动生成同目录防重名 `.gif` 文件）。
    static func exportGIF(from videoURL: URL) async throws -> URL {
        let asset = AVURLAsset(url: videoURL)
        let duration = (try await asset.load(.duration)).seconds
        guard duration.isFinite, duration >= 0.1 else {
            throw ScreenRecordingGIFError.emptyVideo
        }
        let tracks = try await asset.load(.tracks)
        guard let videoTrack = tracks.first(where: { $0.mediaType == .video }) else {
            throw ScreenRecordingGIFError.emptyVideo
        }
        let naturalSize = try await videoTrack.load(.naturalSize)
        let plan = ScreenRecordingPolicy.gifExportPlan(
            pixelWidth: max(2, Int(abs(naturalSize.width))),
            pixelHeight: max(2, Int(abs(naturalSize.height))),
            durationSeconds: duration
        )

        let dirURL = videoURL.deletingLastPathComponent()
        let baseName = videoURL.deletingPathExtension().lastPathComponent
        let existing = Set((try? FileManager.default.contentsOfDirectory(atPath: dirURL.path)) ?? [])
        let gifName = ScreenRecordingPolicy.uniqueOutputFileName(baseName: baseName, fileExtension: "gif", existingNames: existing)
        let gifURL = dirURL.appendingPathComponent(gifName)

        guard let destination = CGImageDestinationCreateWithURL(
            gifURL as CFURL,
            UTType.gif.identifier as CFString,
            plan.frameCount,
            nil
        ) else {
            throw ScreenRecordingGIFError.destinationFailed
        }

        let fileProps: [CFString: Any] = [
            kCGImagePropertyGIFDictionary: [
                kCGImagePropertyGIFLoopCount: 0, // 无限循环
            ]
        ]
        CGImageDestinationSetProperties(destination, fileProps as CFDictionary)

        let frameProps: [CFString: Any] = [
            kCGImagePropertyGIFDictionary: [
                kCGImagePropertyGIFDelayTime: plan.frameDelay,
                kCGImagePropertyGIFUnclampedDelayTime: plan.frameDelay,
            ]
        ]

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: plan.width, height: plan.height)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.08, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.08, preferredTimescale: 600)

        var addedCount = 0
        for idx in 0..<plan.frameCount {
            try Task.checkCancellation()
            let seconds = (Double(idx) / Double(max(1, plan.frameCount))) * duration
            let time = CMTime(seconds: seconds, preferredTimescale: 600)
            let frameImage: CGImage? = autoreleasepool {
                try? generator.copyCGImage(at: time, actualTime: nil)
            }
            if let img = frameImage {
                autoreleasepool {
                    CGImageDestinationAddImage(destination, img, frameProps as CFDictionary)
                }
                addedCount += 1
            }
        }

        guard addedCount > 0 else {
            try? FileManager.default.removeItem(at: gifURL)
            throw ScreenRecordingGIFError.emptyVideo
        }

        guard CGImageDestinationFinalize(destination) else {
            try? FileManager.default.removeItem(at: gifURL)
            throw ScreenRecordingGIFError.finalizeFailed
        }

        return gifURL
    }
}
