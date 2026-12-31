// Copyright 2026 Toolbox. All rights reserved.
//
// ScreenRecordingEditPolicyTests.swift
// 录屏预览剪辑与变速纯逻辑门禁测试：
// 覆盖倍率白名单、>2x 默认静音、裁剪区间钳制与极短保护、无改动判定、
// 导出策略路由、60fps 输出帧率钳制、缩略图采样时间点、磁盘余量与临时/防重名路径。

import CoreGraphics
import CoreMedia
import Foundation

private var passedCount = 0

private func check(_ condition: Bool, _ message: String, line: Int = #line) {
    if !condition {
        fputs("❌ ScreenRecordingEditPolicyTests FAIL (line \(line)): \(message)\n", stderr)
        exit(1)
    }
    passedCount += 1
}

@main
struct ScreenRecordingEditPolicyTests {
    static func main() {
        // 1. 倍速白名单与 >2x 默认静音
        let speeds = RecordingPlaybackSpeed.allCases.map(\.rawValue)
        check(speeds == [1.0, 1.25, 1.5, 2.0, 3.0, 4.0], "倍速白名单必须为 [1, 1.25, 1.5, 2, 3, 4]")
        check(RecordingPlaybackSpeed.allCases.map(\.label) == ["1x", "1.25x", "1.5x", "2x", "3x", "4x"], "倍速文案匹配")
        check(!RecordingPlaybackSpeed.x1.defaultsToMuted, "1x 默认不静音")
        check(!RecordingPlaybackSpeed.x1_25.defaultsToMuted, "1.25x 默认不静音")
        check(!RecordingPlaybackSpeed.x1_5.defaultsToMuted, "1.5x 默认不静音")
        check(!RecordingPlaybackSpeed.x2.defaultsToMuted, "2x 默认不静音")
        check(RecordingPlaybackSpeed.x3.defaultsToMuted, "3x 默认静音")
        check(RecordingPlaybackSpeed.x4.defaultsToMuted, "4x 默认静音")

        // 2. 裁剪区间钳制与极短保护
        let tiny = ScreenRecordingEditPolicy.clampRange(start: 0.1, end: 0.3, duration: 0.4, speed: 1.0)
        check(!tiny.canTrim && tiny.start == 0 && abs(tiny.end - 0.4) < 0.0001, "总时长 <0.5s 应禁止剪辑并保持全段")
        check(!ScreenRecordingEditPolicy.canTrim(duration: 0.49), "0.49s 不可剪辑")
        check(ScreenRecordingEditPolicy.canTrim(duration: 0.5), "0.5s 可剪辑")
        let invalid = ScreenRecordingEditPolicy.clampRange(start: .nan, end: .infinity, duration: 0, speed: 1.0)
        check(!invalid.canTrim && invalid.start == 0 && invalid.end == 0, "零时长/非有限值安全兜底")

        let clampedNormal = ScreenRecordingEditPolicy.clampRange(start: -2.0, end: 25.0, duration: 10.0, speed: 1.0)
        check(clampedNormal.canTrim && clampedNormal.start == 0 && clampedNormal.end == 10.0, "越界端点钳制至 [0, duration]")

        let minSpan1x = ScreenRecordingEditPolicy.clampRange(start: 4.0, end: 4.1, duration: 10.0, speed: 1.0)
        check(abs((minSpan1x.end - minSpan1x.start) - 0.5) < 0.0001, "1x 最小输入跨度为 0.5s")

        let minSpan4x = ScreenRecordingEditPolicy.clampRange(start: 9.6, end: 9.8, duration: 10.0, speed: 4.0)
        check(abs((minSpan4x.end - minSpan4x.start) - 1.0) < 0.0001 && abs(minSpan4x.end - 10.0) < 0.0001, "4x 最小输入跨度 max(0.5, 0.25*4)=1.0s 且靠右边界回拉")

        let inverted = ScreenRecordingEditPolicy.clampRange(start: 7.0, end: 3.0, duration: 10.0, speed: 2.0)
        check(inverted.start < inverted.end && (inverted.end - inverted.start) >= 0.5, "左大于右倒置输入必须修正")

        let dragLeft = ScreenRecordingEditPolicy.clampDragStart(proposedStart: 9.0, currentEnd: 5.0, duration: 10.0, speed: 4.0)
        check(abs(dragLeft - 4.0) < 0.0001, "拖左柄不得越过 end - minSpan(4x=1.0s)")
        let dragRight = ScreenRecordingEditPolicy.clampDragEnd(proposedEnd: 2.0, currentStart: 5.0, duration: 10.0, speed: 3.0)
        check(abs(dragRight - 5.75) < 0.0001, "拖右柄不得越过 start + minSpan(3x=0.75s)")

        // 3. 无改动判定
        check(!ScreenRecordingEditPolicy.hasChanges(start: 0.0, end: 10.0, duration: 10.0, speed: 1.0, muteAudio: false), "全段 1x 未静音为无改动")
        check(!ScreenRecordingEditPolicy.hasChanges(start: 0.03, end: 9.97, duration: 10.0, speed: 1.0, muteAudio: false), "容差 0.05s 内视为无改动")
        check(ScreenRecordingEditPolicy.hasChanges(start: 0.1, end: 10.0, duration: 10.0, speed: 1.0, muteAudio: false), "裁开头视为有改动")
        check(ScreenRecordingEditPolicy.hasChanges(start: 0.0, end: 9.5, duration: 10.0, speed: 1.0, muteAudio: false), "裁结尾视为有改动")
        check(ScreenRecordingEditPolicy.hasChanges(start: 0.0, end: 10.0, duration: 10.0, speed: 1.5, muteAudio: false), "变速视为有改动")
        check(ScreenRecordingEditPolicy.hasChanges(start: 0.0, end: 10.0, duration: 10.0, speed: 1.0, muteAudio: true), "静音视为有改动")

        // 4. 导出策略路由
        check(ScreenRecordingEditPolicy.exportStrategy(trimStart: 0.0, speed: 1.0, muteAudio: false) == .passthroughTailOnly, "仅切尾部 1x 有声走 Passthrough")
        check(ScreenRecordingEditPolicy.exportStrategy(trimStart: 0.05, speed: 1.0, muteAudio: false) == .passthroughTailOnly, "trimStart == 0.05 仍走 Passthrough")
        check(ScreenRecordingEditPolicy.exportStrategy(trimStart: 0.06, speed: 1.0, muteAudio: false) == .reencode, "切开头必须走重编码避黑屏")
        check(ScreenRecordingEditPolicy.exportStrategy(trimStart: 0.0, speed: 2.0, muteAudio: false) == .reencode, "变速必须走重编码")
        check(ScreenRecordingEditPolicy.exportStrategy(trimStart: 0.0, speed: 1.0, muteAudio: true) == .reencode, "静音必须走重编码移除音轨")

        // 5. 输出帧率钳制与预计时长
        check(ScreenRecordingEditPolicy.clampedOutputFPS(sourceFPS: 60.0 * 4.0) == 60, "60fps×4x 必须钳制为 60fps")
        check(ScreenRecordingEditPolicy.clampedOutputFPS(sourceFPS: 120.0) == 60, "120fps 钳制为 60fps")
        check(ScreenRecordingEditPolicy.clampedOutputFPS(sourceFPS: 30.0) == 30, "30fps 保持 30fps")
        check(ScreenRecordingEditPolicy.clampedOutputFPS(sourceFPS: 0) == 30, "0fps 兜底为 30fps")
        check(ScreenRecordingEditPolicy.clampedOutputFPS(sourceFPS: .nan) == 30, "NaN 帧率兜底为 30fps")
        check(abs(ScreenRecordingEditPolicy.estimatedOutputDuration(trimStart: 2.0, trimEnd: 10.0, speed: 2.0) - 4.0) < 0.0001, "预计输出时长计算正确")

        // 6. 缩略图采样时间点
        let thumbsLow = ScreenRecordingEditPolicy.thumbnailSampleTimes(duration: 10.0, desiredCount: 2)
        check(thumbsLow.count == 6, "缩略图数量下限钳制为 6")
        let thumbsHigh = ScreenRecordingEditPolicy.thumbnailSampleTimes(duration: 10.0, desiredCount: 30)
        check(thumbsHigh.count == 12, "缩略图数量上限钳制为 12")
        let thumbs = ScreenRecordingEditPolicy.thumbnailSampleTimes(duration: 12.0, desiredCount: 8)
        check(thumbs.count == 8, "正常请求 8 张")
        check(thumbs.first! > 0 && thumbs.last! < 12.0, "首尾采样点安全内缩")
        for idx in 1..<thumbs.count {
            check(thumbs[idx] > thumbs[idx - 1], "采样时间点必须严格递增")
        }
        check(ScreenRecordingEditPolicy.thumbnailSampleTimes(duration: 0).isEmpty, "零时长返回空数组")

        // 7. 磁盘空间余量与隐藏临时文件
        check(ScreenRecordingEditPolicy.requiredDiskBytes(sourceFileSizeBytes: 5 * 1024 * 1024) == 25 * 1024 * 1024, "磁盘余量 = 原大小 + 20MB")
        check(ScreenRecordingEditPolicy.requiredDiskBytes(sourceFileSizeBytes: -100) == 20 * 1024 * 1024, "负文件大小安全按 0 + 20MB")

        let sourceURL = URL(fileURLWithPath: "/Users/test/Movies/Toolbox/录屏 2026-12-30 10.00.00.mp4")
        let tmp1 = ScreenRecordingEditPolicy.temporaryExportURL(for: sourceURL)
        let tmp2 = ScreenRecordingEditPolicy.temporaryExportURL(for: sourceURL)
        check(tmp1.deletingLastPathComponent().path == sourceURL.deletingLastPathComponent().path, "临时文件必须在同目录以支持原子替换")
        check(tmp1.lastPathComponent.hasPrefix(".toolbox-trim-"), "临时文件必须以隐藏前缀 .toolbox-trim- 开头")
        check(tmp1.pathExtension == "mp4", "临时文件保留原扩展名")
        check(tmp1.lastPathComponent != tmp2.lastPathComponent, "每次生成唯一临时文件名")

        // 8. 另存为新文件防重名后缀
        let existing: Set<String> = [
            "录屏 2026-12-30 10.00.00_剪辑.mp4",
            "录屏 2026-12-30 10.00.00_剪辑_2x.mp4",
        ]
        check(
            ScreenRecordingEditPolicy.uniqueSaveAsURL(for: sourceURL, didTrim: true, speed: 1.0, existingNames: existing).lastPathComponent
                == "录屏 2026-12-30 10.00.00_剪辑 (2).mp4",
            "仅剪辑后缀 _剪辑 且重名顺延 (2)"
        )
        check(
            ScreenRecordingEditPolicy.uniqueSaveAsURL(for: sourceURL, didTrim: false, speed: 2.0, existingNames: existing).lastPathComponent
                == "录屏 2026-12-30 10.00.00_2x.mp4",
            "仅变速后缀 _2x"
        )
        check(
            ScreenRecordingEditPolicy.uniqueSaveAsURL(for: sourceURL, didTrim: true, speed: 2.0, existingNames: existing).lastPathComponent
                == "录屏 2026-12-30 10.00.00_剪辑_2x (2).mp4",
            "剪辑+变速后缀 _剪辑_2x 且重名顺延 (2)"
        )
        check(
            ScreenRecordingEditPolicy.uniqueSaveAsURL(for: sourceURL, didTrim: false, speed: 1.0, existingNames: existing).lastPathComponent
                == "录屏 2026-12-30 10.00.00_静音.mp4",
            "仅静音后缀 _静音"
        )

        // 9. 错误文案全中文非空
        let allErrors: [ScreenRecordingEditError] = [
            .sourceUnreadable,
            .emptySelection,
            .insufficientDiskSpace(requiredMB: 32),
            .exportFailed("未知"),
            .validationFailed("无视频轨"),
            .overwriteFailed("占用"),
            .exportBusy,
        ]
        for err in allErrors {
            check(!(err.errorDescription ?? "").isEmpty, "错误文案必须非空")
        }

        // 10. 多段中间剪辑：initialSegments / splitSegments
        check(ScreenRecordingEditPolicy.initialSegments(duration: 0).isEmpty, "零时长 initialSegments 返回空")
        check(ScreenRecordingEditPolicy.initialSegments(duration: .nan).isEmpty, "非有限时长 initialSegments 返回空")
        let initSegs = ScreenRecordingEditPolicy.initialSegments(duration: 10.0)
        check(
            initSegs.count == 1
                && initSegs[0].start == 0
                && initSegs[0].end == 10.0
                && !initSegs[0].isDeleted,
            "initialSegments 生成单段 [0, duration, false]"
        )

        // 边界过近拒绝分割
        check(
            ScreenRecordingEditPolicy.splitSegments(initSegs, at: 0.24, minSegmentDuration: 0.25, nextID: 2) == nil,
            "距段首 < 0.25s 拒绝分割"
        )
        check(
            ScreenRecordingEditPolicy.splitSegments(initSegs, at: 9.76, minSegmentDuration: 0.25, nextID: 2) == nil,
            "距段尾 < 0.25s 拒绝分割"
        )
        check(
            ScreenRecordingEditPolicy.splitSegments(initSegs, at: .nan, minSegmentDuration: 0.25, nextID: 2) == nil,
            "非有限时间拒绝分割"
        )
        // 合法分割
        guard let split1 = ScreenRecordingEditPolicy.splitSegments(initSegs, at: 3.0, minSegmentDuration: 0.25, nextID: 2) else {
            check(false, "3.0s 处应允许分割")
            return
        }
        check(
            split1.count == 2
                && split1[0].id == initSegs[0].id && split1[0].start == 0 && split1[0].end == 3.0 && !split1[0].isDeleted
                && split1[1].id == 2 && split1[1].start == 3.0 && split1[1].end == 10.0 && !split1[1].isDeleted,
            "第 1 次分割在 3.0s 处一分为二"
        )
        guard let split2 = ScreenRecordingEditPolicy.splitSegments(split1, at: 6.5, minSegmentDuration: 0.25, nextID: 3) else {
            check(false, "6.5s 处应允许再次分割")
            return
        }
        check(split2.count == 3 && split2[1].start == 3.0 && split2[1].end == 6.5 && split2[2].start == 6.5, "第 2 次分割产生三段")

        // 11. 删除与恢复（含禁止删空最后一段、分割已删段保留 isDeleted）
        check(
            ScreenRecordingEditPolicy.toggleSegmentDeleted(initSegs, segmentID: initSegs[0].id) == nil,
            "禁止把最后一个未删除段也删掉"
        )
        check(
            ScreenRecordingEditPolicy.toggleSegmentDeleted(split2, segmentID: 999) == nil,
            "不存在的 segmentID 返回 nil"
        )
        guard let delMid = ScreenRecordingEditPolicy.toggleSegmentDeleted(split2, segmentID: 2) else {
            check(false, "应允许删除中间段 id=2")
            return
        }
        check(!delMid[0].isDeleted && delMid[1].isDeleted && !delMid[2].isDeleted, "中间段已标记为 isDeleted")

        // 在已删段内部继续分割应继承 isDeleted = true
        guard let splitDeleted = ScreenRecordingEditPolicy.splitSegments(delMid, at: 4.5, minSegmentDuration: 0.25, nextID: 4) else {
            check(false, "应允许在已删段内部再分割")
            return
        }
        check(splitDeleted.count == 4 && splitDeleted[1].isDeleted && splitDeleted[2].isDeleted, "分割已删段需继承 isDeleted=true")

        // 再删第一段后只剩最后一段（第4段），不可再删最后一段
        guard let delFirst = ScreenRecordingEditPolicy.toggleSegmentDeleted(splitDeleted, segmentID: initSegs[0].id) else {
            check(false, "还有另一未删段时允许删除第一段")
            return
        }
        check(
            ScreenRecordingEditPolicy.toggleSegmentDeleted(delFirst, segmentID: 3) == nil,
            "只剩最后一个未删段 id=3 时禁止继续删除"
        )
        // 恢复已删段
        guard let restoredMid = ScreenRecordingEditPolicy.toggleSegmentDeleted(delMid, segmentID: 2) else {
            check(false, "应允许恢复已删除的中间段")
            return
        }
        check(!restoredMid[1].isDeleted, "恢复后 isDeleted 变回 false")

        // 12. keptRanges 交集、碎片过滤、相邻无缝合并、头尾叠加中间删除
        let seamlessMerged = ScreenRecordingEditPolicy.keptRanges(
            segments: split2,
            trimStart: 0.0,
            trimEnd: 10.0,
            duration: 10.0
        )
        check(seamlessMerged == [0.0...10.0], "相邻未删段应无缝合并为单一区间 [0, 10]")

        let midDeletedRanges = ScreenRecordingEditPolicy.keptRanges(
            segments: delMid, // [0,3]保留, [3,6.5]已删, [6.5,10]保留
            trimStart: 1.0,
            trimEnd: 9.0,
            duration: 10.0
        )
        check(midDeletedRanges == [1.0...3.0, 6.5...9.0], "头尾裁剪叠加中间删除生成两段保留区间")
        check(abs(ScreenRecordingEditPolicy.totalKeptDuration(midDeletedRanges) - 4.5) < 0.0001, "totalKeptDuration 为 4.5s")
        check(abs(ScreenRecordingEditPolicy.estimatedOutputDuration(keptRanges: midDeletedRanges, speed: 1.5) - 3.0) < 0.0001, "1.5x 多段预计输出 3.0s")

        // 过滤 <0.01s 碎片 & 合并 <=0.02s 微小间隔
        let tinyGapSegs: [RecordingTimelineSegment] = [
            RecordingTimelineSegment(id: 1, start: 0.0, end: 2.0, isDeleted: false),
            RecordingTimelineSegment(id: 2, start: 2.0, end: 2.015, isDeleted: true),
            RecordingTimelineSegment(id: 3, start: 2.015, end: 4.0, isDeleted: false),
            RecordingTimelineSegment(id: 4, start: 5.0, end: 5.005, isDeleted: false), // <0.01s 碎片
        ]
        let mergedGap = ScreenRecordingEditPolicy.keptRanges(
            segments: tinyGapSegs,
            trimStart: 0.0,
            trimEnd: 6.0,
            duration: 6.0
        )
        check(mergedGap == [0.0...4.0], "间距 <=0.02s 应合并且 <0.01s 碎片被过滤")

        // 13. 多段 hasChanges 与 exportStrategy 路由
        check(!ScreenRecordingEditPolicy.hasChanges(keptRanges: [0.0...10.0], duration: 10.0, speed: 1.0, muteAudio: false), "全段未删 1x 有声无改动")
        check(!ScreenRecordingEditPolicy.hasChanges(keptRanges: [0.015...9.985], duration: 10.0, speed: 1.0, muteAudio: false), "0.02s 容差内无改动")
        check(ScreenRecordingEditPolicy.hasChanges(keptRanges: [0.03...10.0], duration: 10.0, speed: 1.0, muteAudio: false), "差异 >0.02s 判为有改动")
        check(ScreenRecordingEditPolicy.hasChanges(keptRanges: midDeletedRanges, duration: 10.0, speed: 1.0, muteAudio: false), "多段(>1) 判为有改动")
        check(ScreenRecordingEditPolicy.hasChanges(keptRanges: [0.0...10.0], duration: 10.0, speed: 1.25, muteAudio: false), "变速判为有改动")
        check(ScreenRecordingEditPolicy.hasChanges(keptRanges: [0.0...10.0], duration: 10.0, speed: 1.0, muteAudio: true), "静音判为有改动")

        check(ScreenRecordingEditPolicy.exportStrategy(keptRanges: [0.0...8.0], speed: 1.0, muteAudio: false) == .passthroughTailOnly, "单段仅切尾 1x 有声走 passthroughTailOnly")
        check(ScreenRecordingEditPolicy.exportStrategy(keptRanges: [0.05...8.0], speed: 1.0, muteAudio: false) == .passthroughTailOnly, "单段 lowerBound == 0.05 走 passthroughTailOnly")
        check(ScreenRecordingEditPolicy.exportStrategy(keptRanges: midDeletedRanges, speed: 1.0, muteAudio: false) == .reencode, "删了中间(count>1) 必须走 reencode")
        check(ScreenRecordingEditPolicy.exportStrategy(keptRanges: [0.1...8.0], speed: 1.0, muteAudio: false) == .reencode, "剪了开头必须走 reencode")
        check(ScreenRecordingEditPolicy.exportStrategy(keptRanges: [0.0...8.0], speed: 2.0, muteAudio: false) == .reencode, "变速必须走 reencode")
        check(ScreenRecordingEditPolicy.exportStrategy(keptRanges: [0.0...8.0], speed: 1.0, muteAudio: true) == .reencode, "静音必须走 reencode")

        // 14. nextPlayableTime 实时播放跳段与回绕
        let playRanges: [ClosedRange<TimeInterval>] = [1.0...3.0, 5.0...6.0, 8.0...9.5]
        check(ScreenRecordingEditPolicy.nextPlayableTime(from: 2.0, keptRanges: playRanges) == nil, "处于保留段内返回 nil 继续播放")
        if let jumpHead = ScreenRecordingEditPolicy.nextPlayableTime(from: 0.2, keptRanges: playRanges) {
            check(abs(jumpHead.time - 1.0) < 0.0001 && !jumpHead.wrapped, "落入开头裁剪区跳到第 1 段起点")
        } else {
            check(false, "开头之外必须返回跳转目标")
        }
        if let jumpMid = ScreenRecordingEditPolicy.nextPlayableTime(from: 4.1, keptRanges: playRanges) {
            check(abs(jumpMid.time - 5.0) < 0.0001 && !jumpMid.wrapped, "落入单段已删区跳到下一保留段起点")
        } else {
            check(false, "中间已删区必须跳到下一保留段")
        }
        if let jumpMultiDeleted = ScreenRecordingEditPolicy.nextPlayableTime(from: 6.5, keptRanges: playRanges) {
            check(abs(jumpMultiDeleted.time - 8.0) < 0.0001 && !jumpMultiDeleted.wrapped, "连续多段已删区间之后跳到后续保留段起点")
        } else {
            check(false, "连续已删区之后必须跳到后续保留段")
        }
        if let wrapEnd = ScreenRecordingEditPolicy.nextPlayableTime(from: 9.8, keptRanges: playRanges) {
            check(abs(wrapEnd.time - 1.0) < 0.0001 && wrapEnd.wrapped, "无后续保留段回绕到第 1 段并 wrapped=true")
        } else {
            check(false, "尾部之外必须回绕")
        }
        check(ScreenRecordingEditPolicy.nextPlayableTime(from: 1.0, keptRanges: []) == nil, "空区间安全返回 nil")

        // 15. validateKeptRanges
        check(!ScreenRecordingEditPolicy.validateKeptRanges([], speed: 1.0), "空区间不可导出")
        check(!ScreenRecordingEditPolicy.validateKeptRanges([0.0...0.2, 1.0...1.25], speed: 1.0), "总保留 0.45s < 0.5s 拒绝")
        check(ScreenRecordingEditPolicy.validateKeptRanges([0.0...0.25, 1.0...1.25], speed: 1.0), "总保留 0.50s 1x 允许")
        check(!ScreenRecordingEditPolicy.validateKeptRanges([0.0...0.8], speed: 4.0), "4x 下 0.8s 输出 0.20s < 0.25s 拒绝")
        check(ScreenRecordingEditPolicy.validateKeptRanges([0.0...0.5, 2.0...2.5], speed: 4.0), "4x 下两段共 1.0s 输出 0.25s 允许")

        // 16. 选区内唯一保留段禁删保护
        let outerAndInnerSegs: [RecordingTimelineSegment] = [
            RecordingTimelineSegment(id: 1, start: 0.0, end: 2.0, isDeleted: false),
            RecordingTimelineSegment(id: 2, start: 2.0, end: 10.0, isDeleted: false),
        ]
        check(
            !ScreenRecordingEditPolicy.canToggleSegmentDeleted(
                outerAndInnerSegs,
                segmentID: 2,
                trimStart: 3.0,
                trimEnd: 10.0,
                duration: 10.0
            ),
            "选区外虽有未删段，但选区内只剩最后一段时禁止删空"
        )
        check(
            ScreenRecordingEditPolicy.toggleSegmentDeleted(
                outerAndInnerSegs,
                segmentID: 2,
                trimStart: 3.0,
                trimEnd: 10.0,
                duration: 10.0
            ) == nil,
            "toggleSegmentDeleted 带选区检查在会删空选区时返回 nil"
        )
        check(
            ScreenRecordingEditPolicy.canToggleSegmentDeleted(
                outerAndInnerSegs,
                segmentID: 2,
                trimStart: 0.0,
                trimEnd: 10.0,
                duration: 10.0
            ),
            "选区内还有其他有效段时允许删除"
        )

        // 17. 高精度 CMTime 跳段边界（向上取整不回落已删区，且不超过总时长）
        let maxCM = CMTime(seconds: 10.0, preferredTimescale: 600)
        let seekTarget1: TimeInterval = 6.5123
        let seekCM1 = ScreenRecordingEditPolicy.ceilSeekCMTime(seconds: seekTarget1, maxDurationTime: maxCM)
        check(seekCM1.seconds >= seekTarget1 && seekCM1.seconds - seekTarget1 < 0.0001, "60000 timescale 向上取整后秒数 >= 原目标起点")
        let seekTarget2: TimeInterval = 1.2345
        let seekCM2 = ScreenRecordingEditPolicy.ceilSeekCMTime(seconds: seekTarget2, maxDurationTime: maxCM)
        check(seekCM2.seconds >= seekTarget2 && seekCM2.seconds - seekTarget2 < 0.0001, "左柄起点向上取整不回落左侧")
        let seekOver = ScreenRecordingEditPolicy.ceilSeekCMTime(seconds: 12.0, maxDurationTime: maxCM)
        check(CMTimeCompare(seekOver, maxCM) <= 0, "超出视频总时长时必须钳制在 maxDurationTime 内")

        // 18. 快拖手柄越过最小保留总量时二分贴合极限（不死卡原地）
        let gapSegs: [RecordingTimelineSegment] = [
            RecordingTimelineSegment(id: 1, start: 0.0, end: 2.0, isDeleted: false),
            RecordingTimelineSegment(id: 2, start: 2.0, end: 8.0, isDeleted: true),
            RecordingTimelineSegment(id: 3, start: 8.0, end: 10.0, isDeleted: false),
        ]
        // 当 trimEnd = 8.2（只占后段 0.2s），拖左柄向右猛拖到 5.0：合法极限为 1.7s（保留 0.3 + 0.2 = 0.5s）
        let snappedLeft = ScreenRecordingEditPolicy.clampDragStart(
            proposedStart: 5.0,
            currentStart: 0.0,
            currentEnd: 8.2,
            segments: gapSegs,
            duration: 10.0,
            speed: 1.0
        )
        check(abs(snappedLeft - 1.7) < 0.001, "快拖左柄越过底线时应贴合至 1.7s 合法极限")
        let snappedRight = ScreenRecordingEditPolicy.clampDragEnd(
            proposedEnd: 5.0,
            currentStart: 1.8,
            currentEnd: 10.0,
            segments: gapSegs,
            duration: 10.0,
            speed: 1.0
        )
        check(abs(snappedRight - 8.3) < 0.001, "快拖右柄越过底线时应贴合至 8.3s 合法极限")

        print("ScreenRecordingEditPolicyTests: PASS (\(passedCount) checks)")
    }
}
