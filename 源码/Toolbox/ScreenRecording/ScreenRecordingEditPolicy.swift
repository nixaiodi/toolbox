// Copyright 2026 Toolbox. All rights reserved.
//
// ScreenRecordingEditPolicy.swift
// 录屏预览剪辑与变速纯逻辑策略（纯 Foundation / CoreGraphics / CoreMedia，无 AppKit / AVKit 依赖）。
// 覆盖：倍速白名单与默认静音规则、裁剪区间钳制、无改动检测、导出策略路由、
//       输出帧率钳制（防 60fps×4x=240fps）、缩略图采样点、磁盘余量与临时/防重名路径。

import CoreGraphics
import CoreMedia
import Foundation

/// 预览与导出倍速选项
enum RecordingPlaybackSpeed: Double, CaseIterable, Identifiable, Sendable {
    case x1 = 1.0
    case x1_25 = 1.25
    case x1_5 = 1.5
    case x2 = 2.0
    case x3 = 3.0
    case x4 = 4.0

    var id: Double { rawValue }

    var label: String {
        switch self {
        case .x1: return "1x"
        case .x1_25: return "1.25x"
        case .x1_5: return "1.5x"
        case .x2: return "2x"
        case .x3: return "3x"
        case .x4: return "4x"
        }
    }

    /// 超过 2x 时默认静音，避免高频变速音频刺耳
    var defaultsToMuted: Bool { rawValue > 2.0 }
}

/// 剪辑导出保存方式
enum RecordingTrimSaveMode: String, Sendable {
    case overwriteOriginal // 默认：原子覆盖原文件
    case saveAsNew         // 另存为新文件
}

/// 导出策略路由
enum RecordingTrimExportStrategy: Equatable, Sendable {
    case passthroughTailOnly // 仅 trimStart <= 0.05 && speed == 1.0 && !muteAudio
    case reencode            // AVMutableComposition + AVMutableVideoComposition(<=60fps) + 硬编
}

/// 剪辑导出结果
struct RecordingEditExportResult: Sendable {
    let fileURL: URL
    let duration: TimeInterval
    let fileSizeBytes: Int64
    let pixelWidth: Int
    let pixelHeight: Int
    let didOverwriteOriginal: Bool
}

/// 剪辑与导出错误（全中文提示）
enum ScreenRecordingEditError: LocalizedError {
    case sourceUnreadable
    case emptySelection
    case insufficientDiskSpace(requiredMB: Int)
    case exportFailed(String)
    case validationFailed(String)
    case overwriteFailed(String)
    case exportBusy

    var errorDescription: String? {
        switch self {
        case .sourceUnreadable:
            return "无法读取原视频文件"
        case .emptySelection:
            return "剪辑片段过短，请扩大选区"
        case .insufficientDiskSpace(let requiredMB):
            return "磁盘可用空间不足，至少需要约 \(requiredMB) MB"
        case .exportFailed(let reason):
            return reason.isEmpty ? "视频导出失败" : "视频导出失败：\(reason)"
        case .validationFailed(let reason):
            return reason.isEmpty ? "导出文件校验失败" : "导出文件校验失败：\(reason)"
        case .overwriteFailed(let reason):
            return reason.isEmpty ? "覆盖原文件失败，原视频已保留" : "覆盖原文件失败（原视频已保留）：\(reason)"
        case .exportBusy:
            return "正在导出处理中，请稍候"
        }
    }
}

/// 钳制后的裁剪区间
struct ClampedTrimRange: Equatable, Sendable {
    let start: TimeInterval
    let end: TimeInterval
    let canTrim: Bool
}

/// 时间轴分段模型（支持中间片段分割与删除/恢复）
struct RecordingTimelineSegment: Equatable, Identifiable, Sendable {
    let id: Int
    var start: TimeInterval
    var end: TimeInterval
    var isDeleted: Bool
}

/// 录屏剪辑与变速纯逻辑工具
enum ScreenRecordingEditPolicy {

    /// 支持剪辑的最小总时长（秒）
    static let minimumDurationToTrim: TimeInterval = 0.5

    /// 判定为「未裁掉开头/结尾」的容差（秒）
    static let edgeTolerance: TimeInterval = 0.05

    /// 导出前预留的额外磁盘安全余量（20 MB）
    static let diskSafetyMarginBytes: Int64 = 20 * 1024 * 1024

    /// 最大输出帧率上限（防止 60fps × 4x = 240fps 导致文件暴涨与播放器卡顿）
    static let maxOutputFPS: Int = 60

    /// 缩略图数量钳制区间
    static let minThumbnailCount: Int = 6
    static let maxThumbnailCount: Int = 12

    /// 总时长是否允许裁剪
    static func canTrim(duration: TimeInterval) -> Bool {
        duration.isFinite && duration >= minimumDurationToTrim
    }

    /// 给定倍速下的最小输入裁剪跨度：`max(0.5, 0.25 * speed)`
    static func minimumSelectionSpan(speed: Double) -> TimeInterval {
        let safeSpeed = speed.isFinite ? max(1.0, speed) : 1.0
        return max(minimumDurationToTrim, 0.25 * safeSpeed)
    }

    /// 钳制裁剪区间，确保左/右互不越界且满足最小有效跨度；总时长 `<0.5s` 时返回全段并标记不可剪辑。
    static func clampRange(
        start: TimeInterval,
        end: TimeInterval,
        duration: TimeInterval,
        speed: Double = 1.0
    ) -> ClampedTrimRange {
        guard duration.isFinite, duration > 0 else {
            return ClampedTrimRange(start: 0, end: 0, canTrim: false)
        }
        guard canTrim(duration: duration) else {
            return ClampedTrimRange(start: 0, end: duration, canTrim: false)
        }

        let minSpan = min(duration, minimumSelectionSpan(speed: speed))
        var s = start.isFinite ? max(0, min(start, duration)) : 0
        var e = end.isFinite ? max(0, min(end, duration)) : duration

        if s > e {
            let mid = (s + e) * 0.5
            s = max(0, min(mid - minSpan * 0.5, duration - minSpan))
            e = min(duration, s + minSpan)
            return ClampedTrimRange(start: s, end: e, canTrim: true)
        }

        if e - s < minSpan {
            if s + minSpan <= duration {
                e = s + minSpan
            } else {
                e = duration
                s = max(0, duration - minSpan)
            }
        }
        return ClampedTrimRange(start: s, end: e, canTrim: true)
    }

    /// 拖动左端手柄时的安全钳制（固定右端，不越界不重叠）
    static func clampDragStart(
        proposedStart: TimeInterval,
        currentEnd: TimeInterval,
        duration: TimeInterval,
        speed: Double
    ) -> TimeInterval {
        guard canTrim(duration: duration) else { return 0 }
        let minSpan = min(duration, minimumSelectionSpan(speed: speed))
        let safeEnd = max(minSpan, min(currentEnd.isFinite ? currentEnd : duration, duration))
        let raw = proposedStart.isFinite ? proposedStart : 0
        return max(0, min(raw, safeEnd - minSpan))
    }

    /// 拖动右端手柄时的安全钳制（固定左端，不越界不重叠）
    static func clampDragEnd(
        proposedEnd: TimeInterval,
        currentStart: TimeInterval,
        duration: TimeInterval,
        speed: Double
    ) -> TimeInterval {
        guard canTrim(duration: duration) else { return max(0, duration.isFinite ? duration : 0) }
        let minSpan = min(duration, minimumSelectionSpan(speed: speed))
        let safeStart = max(0, min(currentStart.isFinite ? currentStart : 0, duration - minSpan))
        let raw = proposedEnd.isFinite ? proposedEnd : duration
        return max(safeStart + minSpan, min(raw, duration))
    }

    /// 判断当前参数相对原视频是否存在实际改动（全段 1x 且未静音判为无改动）
    static func hasChanges(
        start: TimeInterval,
        end: TimeInterval,
        duration: TimeInterval,
        speed: Double,
        muteAudio: Bool
    ) -> Bool {
        guard duration.isFinite, duration > 0 else { return false }
        if muteAudio { return true }
        if speed.isFinite, abs(speed - 1.0) > 0.001 { return true }
        if start.isFinite, start > edgeTolerance { return true }
        if end.isFinite, (duration - end) > edgeTolerance { return true }
        return false
    }

    /// 导出策略路由：仅切尾部且 1x 有声时走 `.passthroughTailOnly`（避免开头关键帧黑屏/定格）
    static func exportStrategy(
        trimStart: TimeInterval,
        speed: Double,
        muteAudio: Bool
    ) -> RecordingTrimExportStrategy {
        let safeStart = trimStart.isFinite ? max(0, trimStart) : 0
        let isNormalSpeed = speed.isFinite && abs(speed - 1.0) <= 0.001
        if safeStart <= edgeTolerance && isNormalSpeed && !muteAudio {
            return .passthroughTailOnly
        }
        return .reencode
    }

    /// 输出帧率安全钳制（`1...60`），杜绝 60fps × 4x = 240fps
    static func clampedOutputFPS(sourceFPS: Double) -> Int {
        guard sourceFPS.isFinite, sourceFPS > 0 else { return 30 }
        return max(1, min(maxOutputFPS, Int(sourceFPS.rounded())))
    }

    /// 预计输出视频时长（秒）
    static func estimatedOutputDuration(
        trimStart: TimeInterval,
        trimEnd: TimeInterval,
        speed: Double
    ) -> TimeInterval {
        guard trimStart.isFinite, trimEnd.isFinite, speed.isFinite, speed > 0 else {
            return 0
        }
        return max(0, trimEnd - trimStart) / speed
    }

    /// 计算缩略图均匀采样时间点（数量钳制 `6...12`，首尾边界安全内缩）
    static func thumbnailSampleTimes(duration: TimeInterval, desiredCount: Int = 8) -> [TimeInterval] {
        guard duration.isFinite, duration > 0 else { return [] }
        let count = max(minThumbnailCount, min(maxThumbnailCount, desiredCount))
        if count == 1 { return [duration * 0.5] }
        let inset = min(duration * 0.04, 0.15)
        let lower = inset
        let upper = max(lower, duration - inset)
        if upper <= lower {
            return (0..<count).map { idx in
                duration * (Double(idx) + 0.5) / Double(count)
            }
        }
        let step = (upper - lower) / Double(count - 1)
        return (0..<count).map { idx in
            lower + Double(idx) * step
        }
    }

    /// 计算导出所需最低可用磁盘空间：`原大小 + 20MB` 安全余量
    static func requiredDiskBytes(sourceFileSizeBytes: Int64) -> Int64 {
        max(0, sourceFileSizeBytes) + diskSafetyMarginBytes
    }

    /// 倍速后缀文本（如 `2.0` → `"2x"`，`1.25` → `"1.25x"`）
    static func speedSuffix(for speed: Double) -> String {
        guard speed.isFinite else { return "1x" }
        if let preset = RecordingPlaybackSpeed.allCases.first(where: { abs($0.rawValue - speed) <= 0.001 }) {
            return preset.label
        }
        let rounded = (speed * 100).rounded() / 100
        if abs(rounded - rounded.rounded()) <= 0.001 {
            return "\(Int(rounded.rounded()))x"
        }
        return String(format: "%gx", rounded)
    }

    /// 生成另存为新文件的同目录防重名 URL（`_剪辑` / `_2x` / `_剪辑_2x` / `_静音`）
    static func uniqueSaveAsURL(
        for sourceURL: URL,
        didTrim: Bool,
        speed: Double,
        existingNames: Set<String>
    ) -> URL {
        let baseName = sourceURL.deletingPathExtension().lastPathComponent
        let ext = sourceURL.pathExtension.isEmpty ? "mp4" : sourceURL.pathExtension
        let isChangedSpeed = speed.isFinite && abs(speed - 1.0) > 0.001

        var parts: [String] = []
        if didTrim {
            parts.append("剪辑")
        }
        if isChangedSpeed {
            parts.append(speedSuffix(for: speed))
        }
        let suffix = parts.isEmpty ? "_静音" : "_" + parts.joined(separator: "_")

        let uniqueName = ScreenRecordingPolicy.uniqueOutputFileName(
            baseName: baseName + suffix,
            fileExtension: ext,
            existingNames: existingNames
        )
        return sourceURL.deletingLastPathComponent().appendingPathComponent(uniqueName)
    }

    /// 生成同目录隐藏临时导出文件路径（`.toolbox-trim-<UUID>.<ext>`）
    static func temporaryExportURL(for sourceURL: URL, uuid: UUID = UUID()) -> URL {
        let ext = sourceURL.pathExtension.isEmpty ? "mp4" : sourceURL.pathExtension
        let name = ".toolbox-trim-\(uuid.uuidString).\(ext)"
        return sourceURL.deletingLastPathComponent().appendingPathComponent(name)
    }

    /// 紧凑时间格式化（`00:04.2` 或 `1:02:05.0`），便于裁剪起止点精细预览
    static func formatPreciseDuration(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds > 0 else { return "00:00.0" }
        let tenthsTotal = Int((seconds * 10.0).rounded())
        let tenths = tenthsTotal % 10
        let totalSec = tenthsTotal / 10
        let h = totalSec / 3600
        let m = (totalSec % 3600) / 60
        let s = totalSec % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d.%d", h, m, s, tenths)
        }
        return String(format: "%02d:%02d.%d", m, s, tenths)
    }

    // MARK: - 多段中间剪辑纯逻辑

    /// 生成初始单段全长模型
    static func initialSegments(duration: TimeInterval) -> [RecordingTimelineSegment] {
        guard duration.isFinite, duration > 0 else { return [] }
        return [RecordingTimelineSegment(id: 1, start: 0, end: duration, isDeleted: false)]
    }

    /// 在 `time` 所在段且距段首/段尾均 `>= minSegmentDuration` 时一分为二，保留原 `isDeleted` 属性；否则返回 `nil`
    static func splitSegments(
        _ segments: [RecordingTimelineSegment],
        at time: TimeInterval,
        minSegmentDuration: TimeInterval = 0.25,
        nextID: Int
    ) -> [RecordingTimelineSegment]? {
        guard time.isFinite, minSegmentDuration.isFinite, minSegmentDuration > 0 else {
            return nil
        }
        guard let index = segments.firstIndex(where: { seg in
            seg.start.isFinite && seg.end.isFinite
                && (time - seg.start) >= minSegmentDuration - 1e-9
                && (seg.end - time) >= minSegmentDuration - 1e-9
        }) else {
            return nil
        }

        let target = segments[index]
        let left = RecordingTimelineSegment(
            id: target.id,
            start: target.start,
            end: time,
            isDeleted: target.isDeleted
        )
        let right = RecordingTimelineSegment(
            id: nextID,
            start: time,
            end: target.end,
            isDeleted: target.isDeleted
        )
        var updated = segments
        updated.replaceSubrange(index...index, with: [left, right])
        return updated
    }

    /// 切换目标段 `isDeleted`；保护：禁止把最后一个未删除段也删掉，此时返回 `nil`
    static func toggleSegmentDeleted(
        _ segments: [RecordingTimelineSegment],
        segmentID: Int
    ) -> [RecordingTimelineSegment]? {
        guard let index = segments.firstIndex(where: { $0.id == segmentID }) else {
            return nil
        }
        if !segments[index].isDeleted {
            let activeCount = segments.reduce(0) { $0 + ($1.isDeleted ? 0 : 1) }
            guard activeCount > 1 else { return nil }
        }
        var updated = segments
        updated[index].isDeleted.toggle()
        return updated
    }

    /// 取所有 `!isDeleted` 段与 `[trimStart, trimEnd]` 的交集，过滤 `<0.01s` 碎片，并合并间距 `<= 0.02s` 的相邻无缝区间
    static func keptRanges(
        segments: [RecordingTimelineSegment],
        trimStart: TimeInterval,
        trimEnd: TimeInterval,
        duration: TimeInterval
    ) -> [ClosedRange<TimeInterval>] {
        guard duration.isFinite, duration > 0, trimStart.isFinite, trimEnd.isFinite else {
            return []
        }
        let clampedStart = max(0, min(trimStart, duration))
        let clampedEnd = max(clampedStart, min(trimEnd, duration))
        guard clampedEnd - clampedStart >= 0.01 else { return [] }

        var raw: [ClosedRange<TimeInterval>] = []
        raw.reserveCapacity(segments.count)
        for seg in segments where !seg.isDeleted {
            guard seg.start.isFinite, seg.end.isFinite else { continue }
            let s = max(clampedStart, max(0, seg.start))
            let e = min(clampedEnd, min(duration, seg.end))
            if e - s >= 0.01 {
                raw.append(s...e)
            }
        }
        guard !raw.isEmpty else { return [] }

        raw.sort { lhs, rhs in
            if lhs.lowerBound != rhs.lowerBound {
                return lhs.lowerBound < rhs.lowerBound
            }
            return lhs.upperBound < rhs.upperBound
        }

        var merged: [ClosedRange<TimeInterval>] = [raw[0]]
        for range in raw.dropFirst() {
            if let last = merged.last, range.lowerBound - last.upperBound <= 0.02 {
                merged[merged.count - 1] = last.lowerBound...max(last.upperBound, range.upperBound)
            } else {
                merged.append(range)
            }
        }
        return merged
    }

    /// 统计保留区间总输入时长
    static func totalKeptDuration(_ ranges: [ClosedRange<TimeInterval>]) -> TimeInterval {
        ranges.reduce(0) { partial, range in
            guard range.lowerBound.isFinite, range.upperBound.isFinite else { return partial }
            return partial + max(0, range.upperBound - range.lowerBound)
        }
    }

    /// 多段预计输出视频时长（秒）
    static func estimatedOutputDuration(
        keptRanges: [ClosedRange<TimeInterval>],
        speed: Double
    ) -> TimeInterval {
        guard speed.isFinite, speed > 0 else { return 0 }
        return totalKeptDuration(keptRanges) / speed
    }

    /// 判断多段保留区间相对原全段 `[0, duration]` 是否有实际改动（差异 `> 0.02s`、段数 `> 1`、变速或静音）
    static func hasChanges(
        keptRanges: [ClosedRange<TimeInterval>],
        duration: TimeInterval,
        speed: Double,
        muteAudio: Bool
    ) -> Bool {
        guard duration.isFinite, duration > 0 else { return false }
        if muteAudio { return true }
        if speed.isFinite, abs(speed - 1.0) > 0.001 { return true }
        if keptRanges.count > 1 { return true }
        guard let only = keptRanges.first else {
            return duration > 0.02
        }
        if only.lowerBound > 0.02 { return true }
        if (duration - only.upperBound) > 0.02 { return true }
        return false
    }

    /// 多段导出策略路由：仅单段且 `lowerBound <= 0.05` 且 `1x` 有声走 `.passthroughTailOnly`；其余均走 `.reencode`
    static func exportStrategy(
        keptRanges: [ClosedRange<TimeInterval>],
        speed: Double,
        muteAudio: Bool
    ) -> RecordingTrimExportStrategy {
        guard keptRanges.count == 1, let single = keptRanges.first else {
            return .reencode
        }
        let safeStart = single.lowerBound.isFinite ? max(0, single.lowerBound) : 0
        let isNormalSpeed = speed.isFinite && abs(speed - 1.0) <= 0.001
        if safeStart <= edgeTolerance && isNormalSpeed && !muteAudio {
            return .passthroughTailOnly
        }
        return .reencode
    }

    /// 给实时预览 `timeObserver` 使用：在某保留段内返回 `nil` 继续播放；否则跳到下一个保留段起点；无后续段时回绕到第 1 段并指示暂停
    static func nextPlayableTime(
        from time: TimeInterval,
        keptRanges: [ClosedRange<TimeInterval>]
    ) -> (time: TimeInterval, wrapped: Bool)? {
        guard time.isFinite, !keptRanges.isEmpty else { return nil }
        if keptRanges.contains(where: { $0.contains(time) }) {
            return nil
        }
        if let next = keptRanges.first(where: { $0.lowerBound > time }) {
            return (time: next.lowerBound, wrapped: false)
        }
        return (time: keptRanges[0].lowerBound, wrapped: true)
    }

    /// 校验最终保留区间是否满足导出要求（总输入时长 `>= 0.5s` 且输出时长 `>= 0.25s`）
    static func validateKeptRanges(_ ranges: [ClosedRange<TimeInterval>], speed: Double) -> Bool {
        guard !ranges.isEmpty, speed.isFinite, speed > 0 else { return false }
        let total = totalKeptDuration(ranges)
        return total + 1e-9 >= minimumDurationToTrim && (total / speed) + 1e-9 >= 0.25
    }

    /// 切换目标段 `isDeleted`（带选区交集保护：不仅禁止删光全局最后一段，也禁止删光 `[trimStart, trimEnd]` 内的最后一个有效保留段）
    static func toggleSegmentDeleted(
        _ segments: [RecordingTimelineSegment],
        segmentID: Int,
        trimStart: TimeInterval,
        trimEnd: TimeInterval,
        duration: TimeInterval
    ) -> [RecordingTimelineSegment]? {
        guard let updated = toggleSegmentDeleted(segments, segmentID: segmentID) else {
            return nil
        }
        if let target = segments.first(where: { $0.id == segmentID }), !target.isDeleted {
            let remaining = keptRanges(
                segments: updated,
                trimStart: trimStart,
                trimEnd: trimEnd,
                duration: duration
            )
            guard !remaining.isEmpty else { return nil }
        }
        return updated
    }

    /// 判断目标段当前是否允许执行删除或恢复
    static func canToggleSegmentDeleted(
        _ segments: [RecordingTimelineSegment],
        segmentID: Int,
        trimStart: TimeInterval,
        trimEnd: TimeInterval,
        duration: TimeInterval
    ) -> Bool {
        toggleSegmentDeleted(
            segments,
            segmentID: segmentID,
            trimStart: trimStart,
            trimEnd: trimEnd,
            duration: duration
        ) != nil
    }

    /// 向上取整转换高精度寻址 CMTime（60000 timescale），保证跳段起点 `.seconds >= target` 不因向下舍入回落入已删区
    static func ceilSeekCMTime(
        seconds: TimeInterval,
        maxDurationTime: CMTime,
        timescale: CMTimeScale = 60_000
    ) -> CMTime {
        guard seconds.isFinite, seconds > 0 else { return .zero }
        let safeScale = max(600, timescale)
        let hasValidMax = maxDurationTime.isNumeric && maxDurationTime.seconds.isFinite && maxDurationTime.seconds > 0
        let clampedSeconds = hasValidMax ? min(seconds, maxDurationTime.seconds) : seconds
        let ticks = Int64((clampedSeconds * Double(safeScale)).rounded(.up))
        let candidate = CMTime(value: max(0, ticks), timescale: safeScale)
        if hasValidMax {
            return CMTimeMinimum(candidate, maxDurationTime)
        }
        return candidate
    }

    /// 拖动左端手柄（多段感知）：若快拖越过最小有效保留总量，二分贴合到最接近合法极限而非卡死原地
    static func clampDragStart(
        proposedStart: TimeInterval,
        currentStart: TimeInterval,
        currentEnd: TimeInterval,
        segments: [RecordingTimelineSegment],
        duration: TimeInterval,
        speed: Double
    ) -> TimeInterval {
        let base = clampDragStart(
            proposedStart: proposedStart,
            currentEnd: currentEnd,
            duration: duration,
            speed: speed
        )
        let baseRanges = keptRanges(segments: segments, trimStart: base, trimEnd: currentEnd, duration: duration)
        if validateKeptRanges(baseRanges, speed: speed) {
            return base
        }
        let safeCurrent = max(0, min(currentStart.isFinite ? currentStart : 0, base))
        let curRanges = keptRanges(segments: segments, trimStart: safeCurrent, trimEnd: currentEnd, duration: duration)
        guard validateKeptRanges(curRanges, speed: speed), base > safeCurrent else {
            return safeCurrent
        }
        var lo = safeCurrent
        var hi = base
        for _ in 0..<24 {
            let mid = (lo + hi) * 0.5
            let r = keptRanges(segments: segments, trimStart: mid, trimEnd: currentEnd, duration: duration)
            if validateKeptRanges(r, speed: speed) {
                lo = mid
            } else {
                hi = mid
            }
        }
        return lo
    }

    /// 拖动右端手柄（多段感知）：若快拖越过最小有效保留总量，二分贴合到最接近合法极限而非卡死原地
    static func clampDragEnd(
        proposedEnd: TimeInterval,
        currentStart: TimeInterval,
        currentEnd: TimeInterval,
        segments: [RecordingTimelineSegment],
        duration: TimeInterval,
        speed: Double
    ) -> TimeInterval {
        let base = clampDragEnd(
            proposedEnd: proposedEnd,
            currentStart: currentStart,
            duration: duration,
            speed: speed
        )
        let baseRanges = keptRanges(segments: segments, trimStart: currentStart, trimEnd: base, duration: duration)
        if validateKeptRanges(baseRanges, speed: speed) {
            return base
        }
        let safeCurrent = min(duration, max(currentEnd.isFinite ? currentEnd : duration, base))
        let curRanges = keptRanges(segments: segments, trimStart: currentStart, trimEnd: safeCurrent, duration: duration)
        guard validateKeptRanges(curRanges, speed: speed), base < safeCurrent else {
            return safeCurrent
        }
        var lo = base
        var hi = safeCurrent
        for _ in 0..<24 {
            let mid = (lo + hi) * 0.5
            let r = keptRanges(segments: segments, trimStart: currentStart, trimEnd: mid, duration: duration)
            if validateKeptRanges(r, speed: speed) {
                hi = mid
            } else {
                lo = mid
            }
        }
        return hi
    }
}
