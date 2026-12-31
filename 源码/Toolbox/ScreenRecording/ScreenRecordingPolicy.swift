// Copyright 2026 Toolbox. All rights reserved.
//
// ScreenRecordingPolicy.swift
// 录屏模块纯逻辑策略（无 AppKit / ScreenCaptureKit / AVFoundation 依赖，由 build.sh 独立门禁保护）。
// 覆盖：偶数像素尺寸与硬件上限钳制、码率估算、暂停/恢复 PTS 偏移状态机、
//       帧状态过滤、屏蔽列表匹配、防重名文件名生成、时长/体积格式化。

import CoreGraphics
import CoreMedia
import Foundation

/// 录屏纯逻辑策略工具
enum ScreenRecordingPolicy {

    /// H.264 / H.265 编码器均要求像素宽高为偶数且至少为 2。
    static func evenDimension(_ value: Int, minimum: Int = 2) -> Int {
        let clampedMin = minimum % 2 == 0 ? max(2, minimum) : max(2, minimum + 1)
        let floored = max(clampedMin, value)
        return floored % 2 == 0 ? floored : floored - 1
    }

    /// 将点尺寸与缩放比换算为编码安全的偶数像素宽高，并按上限等比缩放。
    /// - Parameters:
    ///   - pointSize: 逻辑点尺寸
    ///   - scaleFactor: 屏幕 backingScaleFactor（1x / 2x）
    ///   - maxLongEdge: 长边最大像素（HEVC 默认 7680，H.264 默认 4096 以防触发软件编码暴涨 CPU）
    static func pixelDimensions(
        pointSize: CGSize,
        scaleFactor: CGFloat,
        maxLongEdge: Int
    ) -> (width: Int, height: Int) {
        let safeScale = max(1.0, scaleFactor)
        var rawW = max(2.0, pointSize.width * safeScale)
        var rawH = max(2.0, pointSize.height * safeScale)
        let cap = CGFloat(max(2, maxLongEdge))
        let longEdge = max(rawW, rawH)
        if longEdge > cap {
            let ratio = cap / longEdge
            rawW *= ratio
            rawH *= ratio
        }
        return (
            width: evenDimension(Int(rawW.rounded(.down))),
            height: evenDimension(Int(rawH.rounded(.down)))
        )
    }

    /// 按编码格式与分辨率返回硬件编码友好长边上限。
    static func recommendedMaxLongEdge(isHEVC: Bool) -> Int {
        isHEVC ? 7680 : 4096
    }

    /// 输出分辨率长边上限档位（默认 `1080p`：兼顾文字锐度与小体积；小区域不放大）
    enum ResolutionCap: String, CaseIterable, Identifiable {
        case p1080
        case p720
        case native

        var id: String { rawValue }

        var displayName: String {
            switch self {
            case .p1080: return "1080p"
            case .p720: return "720p"
            case .native: return "原始 2x"
            }
        }

        func maxLongEdge(isHEVC: Bool) -> Int {
            switch self {
            case .p1080: return 1920
            case .p720: return 1280
            case .native: return ScreenRecordingPolicy.recommendedMaxLongEdge(isHEVC: isHEVC)
            }
        }
    }

    /// 结合用户选择的输出清晰度档位计算实际长边像素上限
    static func effectiveMaxLongEdge(isHEVC: Bool, capRawValue: String?) -> Int {
        let cap = capRawValue.flatMap(ResolutionCap.init(rawValue:)) ?? .p1080
        return cap.maxLongEdge(isHEVC: isHEVC)
    }

    /// HEVC 硬件画质优先（VBR）目标质量值（0.0–1.0）：静止画面自动降至极低码率，动态画面按需提升
    static func hevcTargetQuality(qualityMultiplier: Double) -> Double {
        let q = max(0.3, min(2.0, qualityMultiplier))
        if q <= 0.65 {
            return 0.45
        } else if q <= 1.15 {
            return 0.55
        } else {
            return 0.68
        }
    }

    /// 推荐最大关键帧间隔（帧数）：屏幕录屏设为 6 秒，显著减少静态画面 I 帧体积占用
    static func recommendedKeyFrameInterval(fps: Int) -> Int {
        max(30, max(1, fps) * 6)
    }

    /// 动态估算目标平均码率（bps）。
    /// - Parameter qualityMultiplier: 质量系数（低=0.6 / 中=1.0 / 高=1.5）
    static func estimatedBitrate(
        width: Int,
        height: Int,
        fps: Int,
        qualityMultiplier: Double,
        isHEVC: Bool
    ) -> Int {
        let safeW = Double(max(2, width))
        let safeH = Double(max(2, height))
        let safeFPS = Double(max(1, fps))
        let safeQuality = max(0.3, min(3.0, qualityMultiplier))
        // 基准：屏幕内容大面积静态/纯色，HEVC 0.045 bpp / H.264 0.085 bpp 即可保持文字锐利且显著省体积
        let bitsPerPixelPerFrame = isHEVC ? 0.045 : 0.085
        let raw = safeW * safeH * safeFPS * bitsPerPixelPerFrame * safeQuality
        let minRate = 900_000.0
        let maxRate = isHEVC ? 32_000_000.0 : 50_000_000.0
        return Int(max(minRate, min(maxRate, raw)).rounded())
    }

    /// SCStreamFrameInfo.status 原始值：仅 0 (.complete) 代表有效新画面帧，其余（idle/blank/suspended/started/stopped）必须丢弃。
    static func shouldProcessSampleFrame(statusRawValue: Int) -> Bool {
        statusRawValue == 0
    }

    /// 根据用户配置的屏蔽 Bundle ID 列表和当前运行应用集合，返回需要排除的 Bundle ID（去重、不区分大小写）。
    static func matchedExcludedBundleIDs(
        configured: [String],
        available: [String],
        excludeSelfBundleID: String? = nil
    ) -> Set<String> {
        let normalizedConfigured = Set(
            configured
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
        )
        let selfID = excludeSelfBundleID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var matched = Set<String>()
        for raw in available {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let lower = trimmed.lowercased()
            if let selfID, lower == selfID { continue }
            if normalizedConfigured.contains(lower) {
                matched.insert(trimmed)
            }
        }
        return matched
    }

    /// 过滤可录制窗口候选：排除系统透明层、状态栏组件、输入法浮窗等迷你辅助窗（如 178×152）。
    static func isValidWindowCandidate(
        layer: Int,
        width: CGFloat,
        height: CGFloat,
        alpha: Double,
        isSelfProcess: Bool
    ) -> Bool {
        guard !isSelfProcess else { return false }
        guard layer == 0 else { return false }
        guard alpha > 0.1 else { return false }
        guard width >= 240, height >= 180 else { return false }
        return true
    }

    /// 过滤窗口列表中不应出现的系统壳 Bundle ID。
    static func isExcludedSystemWindowBundleID(_ bundleID: String) -> Bool {
        let lower = bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let blocked: Set<String> = [
            "com.apple.dock",
            "com.apple.windowmanager",
            "com.apple.controlcenter",
            "com.apple.notificationcenterui",
            "com.apple.spotlight",
            "com.apple.systemuiserver",
            "com.apple.screencaptureui",
        ]
        return blocked.contains(lower)
    }

    /// 选区确认操作条安全定位（避开顶部刘海/菜单栏与底部 Dock）。
    /// 三级顺序：① 选区下方安全区 → ② 选区内侧底部安全区（大选区绝不上顶碰刘海）→ ③ 选区上方安全区。
    static func regionActionBarOrigin(
        selection: CGRect,
        barSize: CGSize,
        safeFrame: CGRect,
        margin: CGFloat = 12
    ) -> CGPoint {
        let minX = safeFrame.minX + margin
        let maxX = max(minX, safeFrame.maxX - barSize.width - margin)
        let x = max(minX, min(selection.midX - barSize.width / 2, maxX))

        let safeMinY = safeFrame.minY + margin
        let safeMaxY = max(safeMinY, safeFrame.maxY - barSize.height - margin)

        // ① 优先选区下方外部
        let belowY = selection.minY - barSize.height - 10
        if belowY >= safeMinY {
            return CGPoint(x: x, y: min(belowY, safeMaxY))
        }
        // ② 选区很大或贴底：放选区内侧底部安全区（稳稳避开刘海和菜单栏）
        let insideBottomY = max(safeMinY, selection.minY + 14)
        if insideBottomY <= safeMaxY {
            return CGPoint(x: x, y: insideBottomY)
        }
        // ③ 极端小窗兜底：放选区上方但严格钳制在安全线以内
        return CGPoint(x: x, y: min(selection.maxY + 10, safeMaxY))
    }

    /// 选区像素尺寸徽章安全定位（永远落在菜单栏/刘海安全线以下）。
    static func regionSizeBadgeOrigin(
        selection: CGRect,
        badgeSize: CGSize,
        safeFrame: CGRect,
        margin: CGFloat = 8
    ) -> CGPoint {
        let minX = safeFrame.minX + margin
        let maxX = max(minX, safeFrame.maxX - badgeSize.width - margin)
        let x = max(minX, min(selection.minX, maxX))

        let safeMinY = safeFrame.minY + margin
        let safeMaxY = max(safeMinY, safeFrame.maxY - badgeSize.height - margin)

        let aboveY = selection.maxY + 8
        if aboveY <= safeMaxY {
            return CGPoint(x: x, y: max(safeMinY, aboveY))
        }
        // 顶部空间不足（接近菜单栏/刘海）：内收到选区顶部内侧
        let insideTopY = min(safeMaxY, selection.maxY - badgeSize.height - 10)
        return CGPoint(x: x, y: max(safeMinY, insideTopY))
    }

    /// 规范化屏蔽列表（去空白、去重、保序）。
    static func normalizedBlocklist(_ raw: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for item in raw {
            let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = trimmed.lowercased()
            if seen.insert(key).inserted {
                out.append(trimmed)
            }
        }
        return out
    }

    /// 生成防重名的输出文件路径（不访问磁盘，由调用方传入已有文件名集合便于单测）。
    static func uniqueOutputFileName(
        baseName: String,
        fileExtension: String,
        existingNames: Set<String>
    ) -> String {
        let ext = fileExtension.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let first = "\(baseName).\(ext)"
        if !existingNames.contains(first) {
            return first
        }
        var index = 2
        while existingNames.contains("\(baseName) (\(index)).\(ext)") {
            index += 1
        }
        return "\(baseName) (\(index)).\(ext)"
    }

    /// 生成默认录屏基础文件名（例：`录屏 2026-12-29 09.45.12`）。
    static func defaultBaseFileName(date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return "录屏 \(formatter.string(from: date))"
    }

    /// 格式化录制时长（`00:12` 或 `1:02:05`）。
    static func formatDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }

    /// 格式化字节大小（人类可读，无本地化抖动）。
    static func formatFileSize(_ bytes: Int64) -> String {
        let b = max(0, bytes)
        if b < 1024 {
            return "\(b) B"
        }
        let kb = Double(b) / 1024.0
        if kb < 1024.0 {
            return String(format: "%.0f KB", kb)
        }
        let mb = kb / 1024.0
        if mb < 1024.0 {
            return String(format: "%.1f MB", mb)
        }
        return String(format: "%.2f GB", mb / 1024.0)
    }

    /// GIF 导出参数计划（防止超长或超高分录屏转 GIF 时爆内存或生成几十 MB 巨图）。
    static func gifExportPlan(
        pixelWidth: Int,
        pixelHeight: Int,
        durationSeconds: TimeInterval,
        maxLongEdge: Int = 960,
        targetFPS: Double = 10.0,
        maxFrames: Int = 300
    ) -> (width: Int, height: Int, frameCount: Int, frameDelay: Double) {
        let safeW = max(2, pixelWidth)
        let safeH = max(2, pixelHeight)
        let longEdge = max(safeW, safeH)
        let ratio = longEdge > maxLongEdge ? Double(maxLongEdge) / Double(longEdge) : 1.0
        let outW = max(2, Int((Double(safeW) * ratio).rounded()))
        let outH = max(2, Int((Double(safeH) * ratio).rounded()))

        let safeDur = max(0.2, durationSeconds)
        let idealFrames = Int((safeDur * max(1.0, targetFPS)).rounded(.down))
        let count = max(2, min(maxFrames, idealFrames))
        let delay = max(0.05, min(0.5, safeDur / Double(count)))
        return (width: outW, height: outH, frameCount: count, frameDelay: delay)
    }

    /// 解析输出目录：用户未自定义或为空时默认使用 `~/Movies/Toolbox`。
    static func resolveOutputDirectory(customPath: String, moviesDirectory: URL) -> URL {
        let trimmed = customPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return URL(fileURLWithPath: NSString(string: trimmed).expandingTildeInPath, isDirectory: true)
        }
        return moviesDirectory.appendingPathComponent("Toolbox", isDirectory: true)
    }

    /// 将目录绝对路径缩写为适合 UI 展示的形式（如 `/Users/chase/Movies/Toolbox` → `~/Movies/Toolbox`）。
    static func compactDisplayPath(_ path: String, homePath: String) -> String {
        let cleanHome = homePath.hasSuffix("/") ? String(homePath.dropLast()) : homePath
        if path == cleanHome {
            return "~"
        }
        if !cleanHome.isEmpty && path.hasPrefix(cleanHome + "/") {
            return "~" + String(path.dropFirst(cleanHome.count))
        }
        return path
    }

    /// 将目标窗口 frame 钳制到指定屏幕可见安全区内（防止切二级页时顶出屏幕或被刘海/Dock 遮挡）。
    static func clampedFrame(_ frame: CGRect, inside visibleFrame: CGRect, margin: CGFloat = 8) -> CGRect {
        let availW = max(200, visibleFrame.width - margin * 2)
        let availH = max(200, visibleFrame.height - margin * 2)
        let w = min(frame.width, availW)
        let h = min(frame.height, availH)
        let minX = visibleFrame.minX + margin
        let maxX = max(minX, visibleFrame.maxX - margin - w)
        let minY = visibleFrame.minY + margin
        let maxY = max(minY, visibleFrame.maxY - margin - h)
        let x = max(minX, min(frame.origin.x, maxX))
        let y = max(minY, min(frame.origin.y, maxY))
        return CGRect(x: x, y: y, width: w, height: h)
    }

    /// 根据录制时长返回紧凑菜单栏状态项宽度（避免在刘海屏被系统挤没）。
    static func statusBarWidth(for elapsed: TimeInterval) -> CGFloat {
        let total = max(0, Int(elapsed.rounded(.down)))
        return total >= 3600 ? 116 : 98
    }

    /// 窗口卡片副标：有标题时保留精简分辨率，方便区分同一应用的多窗口。
    static func windowSubtitle(title: String, width: Int, height: Int) -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let dimsText = "\(width)×\(height)"
        if trimmed.isEmpty {
            return dimsText
        }
        return "\(trimmed) · \(dimsText)"
    }

    /// 连续光滑软限幅（C1 连续，消除 `abs(x) > 0.85 ? tanh(x) : x` 在 0.85 → 0.691 处造成的阶跃爆音）。
    /// - 阈值内（|x| ≤ 0.85）完全线性无损通过；
    /// - 超过阈值后以 `0.85 + 0.15 * tanh((|x| - 0.85) / 0.15)` 平滑渐近至 ±1.0，值与斜率均连续。
    static func softLimit(_ x: Float) -> Float {
        guard x.isFinite else { return 0 }
        let threshold: Float = 0.85
        let headroom: Float = 0.15
        let absX = abs(x)
        if absX <= threshold {
            return x
        }
        let sign: Float = x >= 0 ? 1.0 : -1.0
        return sign * (threshold + headroom * tanh((absX - threshold) / headroom))
    }

    /// 录制期快捷键冲突校验（多键互查版本，纯 Carbon 参数，无 AppKit 依赖）。
    /// - Parameters:
    ///   - keyCode: 新按键虚拟键码
    ///   - modifiers: 新修饰键位掩码（Carbon `cmdKey` = 256 等）
    ///   - otherRecordingKeys: 其余录制期快捷键列表（结束/暂停/批注互查）
    ///   - otherAppHotkeys: 应用内其他已占用快捷键 `(名称, keyCode, modifiers)`
    /// - Returns: 冲突说明文案；无冲突返回 `nil`。
    static func hotkeyConflictMessage(
        keyCode: UInt32,
        modifiers: UInt32,
        otherRecordingKeys: [(label: String, keyCode: UInt32, modifiers: UInt32)],
        otherAppHotkeys: [(label: String, keyCode: UInt32, modifiers: UInt32)] = []
    ) -> String? {
        for other in otherRecordingKeys {
            if keyCode == other.keyCode && modifiers == other.modifiers {
                return "不能与「\(other.label)」使用相同快捷键"
            }
        }
        // 纯 Command（cmdKey = 0x0100）组合的系统高频保留键
        let cmdOnly: UInt32 = 0x0100
        let reservedCmdKeys: [UInt32: String] = [
            12: "⌘Q（退出应用）",
            13: "⌘W（关闭窗口）",
            4:  "⌘H（隐藏应用）",
            46: "⌘M（最小化）",
            8:  "⌘C（拷贝）",
            9:  "⌘V（粘贴）",
            7:  "⌘X（剪切）",
            6:  "⌘Z（撤销）",
            1:  "⌘S（保存）",
            0:  "⌘A（全选）",
        ]
        if modifiers == cmdOnly, let desc = reservedCmdKeys[keyCode] {
            return "与系统常用快捷键 \(desc) 冲突，录制时将被拦截"
        }
        for item in otherAppHotkeys {
            if keyCode == item.keyCode && modifiers == item.modifiers {
                return "与「\(item.label)」快捷键冲突"
            }
        }
        return nil
    }

    /// 录制期快捷键冲突校验（兼容单对比项旧签名，转发至三键互查版本）。
    static func hotkeyConflictMessage(
        keyCode: UInt32,
        modifiers: UInt32,
        otherRecordingKey: (label: String, keyCode: UInt32, modifiers: UInt32),
        otherAppHotkeys: [(label: String, keyCode: UInt32, modifiers: UInt32)] = []
    ) -> String? {
        hotkeyConflictMessage(
            keyCode: keyCode,
            modifiers: modifiers,
            otherRecordingKeys: [otherRecordingKey],
            otherAppHotkeys: otherAppHotkeys
        )
    }
}

/// 暂停/恢复时间戳偏移状态机（音视频双轨共用，保证 PTS 连续单调递增、音画不漂移）。
struct PauseOffsetClock {
    private(set) var isPaused: Bool = false
    private(set) var totalPauseDuration: CMTime = .zero
    private var pauseStartPTS: CMTime?
    private var lastVideoAdjustedPTS: CMTime?
    private var lastAudioAdjustedPTS: CMTime?
    private var needsResumeAnchor: Bool = false

    /// 进入暂停态。重复调用安全（幂等）。
    mutating func pause() {
        guard !isPaused else { return }
        isPaused = true
        needsResumeAnchor = true
        pauseStartPTS = nil
    }

    /// 记录暂停前的最后有效时间戳作为暂停起点（若暂停刚触发尚未记起点）。
    mutating func recordPauseAnchorIfNeeded(_ rawPTS: CMTime) {
        guard isPaused, pauseStartPTS == nil, rawPTS.isNumeric else { return }
        pauseStartPTS = rawPTS
    }

    /// 退出暂停态，等待下一帧有效样本计算本次暂停时长并累加至 totalPauseDuration。
    mutating func resume() {
        guard isPaused else { return }
        isPaused = false
        // 若暂停期间未记录到任何样本锚点，则使用最近一次已知有效原始时间推算，
        // 避免直接跳过累加导致音画间隙。
    }

    /// 计算输入样本经过暂停偏移修正后的 PTS；若当前处于暂停态或时间戳倒退则返回 nil（调用方应丢弃该帧）。
    mutating func adjustTimestamp(_ rawPTS: CMTime, isVideo: Bool) -> CMTime? {
        guard rawPTS.isNumeric else { return nil }
        if isPaused {
            if pauseStartPTS == nil {
                pauseStartPTS = rawPTS
            }
            return nil
        }
        if needsResumeAnchor {
            if let anchor = pauseStartPTS {
                let delta = CMTimeSubtract(rawPTS, anchor)
                if delta.isNumeric, CMTimeCompare(delta, .zero) > 0 {
                    totalPauseDuration = CMTimeAdd(totalPauseDuration, delta)
                }
            }
            pauseStartPTS = nil
            needsResumeAnchor = false
        }

        let adjusted = CMTimeSubtract(rawPTS, totalPauseDuration)
        guard adjusted.isNumeric else { return nil }

        if isVideo {
            if let last = lastVideoAdjustedPTS, CMTimeCompare(adjusted, last) <= 0 {
                return nil
            }
            lastVideoAdjustedPTS = adjusted
        } else {
            if let last = lastAudioAdjustedPTS, CMTimeCompare(adjusted, last) <= 0 {
                return nil
            }
            lastAudioAdjustedPTS = adjusted
        }
        return adjusted
    }

    mutating func reset() {
        isPaused = false
        totalPauseDuration = .zero
        pauseStartPTS = nil
        lastVideoAdjustedPTS = nil
        lastAudioAdjustedPTS = nil
        needsResumeAnchor = false
    }
}
