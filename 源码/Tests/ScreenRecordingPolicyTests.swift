// Copyright 2026 Toolbox. All rights reserved.
//
// ScreenRecordingPolicyTests.swift
// 录屏纯逻辑门禁测试：覆盖偶数尺寸、分辨率上限钳制、码率估算、帧状态过滤、
// 暂停/恢复双轨 PTS 偏移单调性、屏蔽列表匹配、防重名文件名与格式化。

import CoreGraphics
import CoreMedia
import Foundation

private var passedCount = 0

private func check(_ condition: Bool, _ message: String, line: Int = #line) {
    if !condition {
        fputs("❌ ScreenRecordingPolicyTests FAIL (line \(line)): \(message)\n", stderr)
        exit(1)
    }
    passedCount += 1
}

private func t(_ seconds: Double) -> CMTime {
    CMTime(seconds: seconds, preferredTimescale: 600)
}

@main
struct ScreenRecordingPolicyTests {
    static func main() {
        // 1. 偶数尺寸修正
        check(ScreenRecordingPolicy.evenDimension(1920) == 1920, "偶数保持不变")
        check(ScreenRecordingPolicy.evenDimension(1919) == 1918, "奇数向下取偶")
        check(ScreenRecordingPolicy.evenDimension(1) == 2, "最小像素至少为 2")
        check(ScreenRecordingPolicy.evenDimension(-10) == 2, "负数钳制到 2")

        // 2. 点尺寸 × 缩放比 + 上限钳制
        let retina = ScreenRecordingPolicy.pixelDimensions(
            pointSize: CGSize(width: 1512.5, height: 982.5),
            scaleFactor: 2.0,
            maxLongEdge: 7680
        )
        check(retina.width == 3024 && retina.height == 1964, "2x 奇数点尺寸转偶数像素")

        let capped = ScreenRecordingPolicy.pixelDimensions(
            pointSize: CGSize(width: 2560, height: 1440),
            scaleFactor: 2.0,
            maxLongEdge: ScreenRecordingPolicy.recommendedMaxLongEdge(isHEVC: false)
        )
        check(capped.width == 4096 && capped.height == 2304, "H.264 5K 自动钳制到 4096 并保持 16:9 偶数")
        check(capped.width % 2 == 0 && capped.height % 2 == 0, "钳制结果必须为偶数")

        // 3. 码率估算
        let hevcRate = ScreenRecordingPolicy.estimatedBitrate(width: 1920, height: 1080, fps: 60, qualityMultiplier: 1.0, isHEVC: true)
        let h264Rate = ScreenRecordingPolicy.estimatedBitrate(width: 1920, height: 1080, fps: 60, qualityMultiplier: 1.0, isHEVC: false)
        check(hevcRate > 2_500_000 && hevcRate < h264Rate, "HEVC 同画质码率应低于 H.264 且处于合理区间")
        let tinyRate = ScreenRecordingPolicy.estimatedBitrate(width: 100, height: 100, fps: 30, qualityMultiplier: 0.6, isHEVC: true)
        check(tinyRate >= 900_000, "小选区码率有下限保护")

        // 4. 帧状态过滤
        check(ScreenRecordingPolicy.shouldProcessSampleFrame(statusRawValue: 0), "仅 .complete(0) 放行")
        check(!ScreenRecordingPolicy.shouldProcessSampleFrame(statusRawValue: 1), ".idle 必须丢弃")
        check(!ScreenRecordingPolicy.shouldProcessSampleFrame(statusRawValue: 2), ".blank 必须丢弃")
        check(!ScreenRecordingPolicy.shouldProcessSampleFrame(statusRawValue: 3), ".suspended 必须丢弃")

        // 5. 暂停/恢复 PTS 偏移状态机（双轨一致、严格单调）
        var clock = PauseOffsetClock()
        check(clock.adjustTimestamp(t(10.0), isVideo: true) == t(10.0), "初始视频帧保持原时间戳")
        check(clock.adjustTimestamp(t(10.01), isVideo: false) == t(10.01), "初始音频帧保持原时间戳")
        check(clock.adjustTimestamp(t(10.0), isVideo: true) == nil, "重复视频时间戳必须丢弃")

        clock.pause()
        check(clock.adjustTimestamp(t(11.0), isVideo: true) == nil, "暂停期视频帧丢弃并记锚点")
        check(clock.adjustTimestamp(t(12.0), isVideo: false) == nil, "暂停期音频帧丢弃")

        clock.resume()
        // 恢复首帧在 16.0s抵达：暂停时长 = 16.0 - 11.0 = 5.0s
        let vAfter = clock.adjustTimestamp(t(16.0), isVideo: true)
        check(vAfter != nil && abs(vAfter!.seconds - 11.0) < 0.001, "恢复后视频 PTS 减去暂停 5s -> 11.0s")
        let aAfter = clock.adjustTimestamp(t(16.02), isVideo: false)
        check(aAfter != nil && abs(aAfter!.seconds - 11.02) < 0.001, "恢复后音频 PTS 同步减去 5s -> 11.02s")

        // 第二次暂停：18.0 -> 21.0 (+3s，总偏移 8s)
        clock.pause()
        clock.recordPauseAnchorIfNeeded(t(18.0))
        clock.resume()
        let vAfter2 = clock.adjustTimestamp(t(21.0), isVideo: true)
        check(vAfter2 != nil && abs(vAfter2!.seconds - 13.0) < 0.001, "第二次暂停累计偏移 8s -> 13.0s")

        // 6. 窗口候选过滤（排除迷你辅助窗、系统壳与自身进程）
        check(
            ScreenRecordingPolicy.isValidWindowCandidate(layer: 0, width: 1200, height: 800, alpha: 1.0, isSelfProcess: false),
            "正常应用窗口应通过过滤"
        )
        check(
            !ScreenRecordingPolicy.isValidWindowCandidate(layer: 0, width: 178, height: 152, alpha: 1.0, isSelfProcess: false),
            "178x152 迷你浮窗应被过滤"
        )
        check(
            !ScreenRecordingPolicy.isValidWindowCandidate(layer: 25, width: 800, height: 600, alpha: 1.0, isSelfProcess: false),
            "非 layer 0 系统覆盖窗应被过滤"
        )
        check(
            !ScreenRecordingPolicy.isValidWindowCandidate(layer: 0, width: 800, height: 600, alpha: 1.0, isSelfProcess: true),
            "工具箱自身窗口应被过滤"
        )
        check(
            ScreenRecordingPolicy.isExcludedSystemWindowBundleID("com.apple.ControlCenter"),
            "系统控制中心应被排除"
        )
        check(
            !ScreenRecordingPolicy.isExcludedSystemWindowBundleID("com.tencent.WeWorkMac"),
            "企业微信不应被排除"
        )

        // 6b. 大选区确认条与尺寸标签必须避开刘海/菜单栏
        let safe = CGRect(x: 0, y: 70, width: 1512, height: 874) // 底部 Dock=70, 顶部刘海菜单栏=38 (maxY=944 < 982)
        let bigSel = CGRect(x: 20, y: 10, width: 1470, height: 950)
        let barSize = CGSize(width: 220, height: 36)
        let barOrigin = ScreenRecordingPolicy.regionActionBarOrigin(selection: bigSel, barSize: barSize, safeFrame: safe)
        check(barOrigin.y >= safe.minY, "大选区确认条不得落入 Dock")
        check(barOrigin.y + barSize.height <= safe.maxY, "大选区确认条不得进入刘海/菜单栏")
        let badgeSize = CGSize(width: 110, height: 24)
        let badgeOrigin = ScreenRecordingPolicy.regionSizeBadgeOrigin(selection: bigSel, badgeSize: badgeSize, safeFrame: safe)
        check(badgeOrigin.y + badgeSize.height <= safe.maxY, "大选区尺寸标签不得进入刘海/菜单栏")

        // 7. 屏蔽列表匹配与规范化
        let normalized = ScreenRecordingPolicy.normalizedBlocklist([" com.apple.Notes ", "", "com.apple.notes", "com.tencent.xinWeChat"])
        check(normalized == ["com.apple.Notes", "com.tencent.xinWeChat"], "屏蔽列表去重去空且保序")

        let excluded = ScreenRecordingPolicy.matchedExcludedBundleIDs(
            configured: ["com.tencent.xinWeChat", "com.toolbox.app", "com.apple.Notes"],
            available: ["com.tencent.xinwechat", "com.toolbox.app", "com.apple.Safari"],
            excludeSelfBundleID: "com.toolbox.app"
        )
        check(excluded == ["com.tencent.xinwechat"], "忽略大小写匹配且不重复返回自身")

        // 7. 防重名文件名
        let existing: Set<String> = ["录屏 2026-12-29 10.00.00.mp4", "录屏 2026-12-29 10.00.00 (2).mp4"]
        check(
            ScreenRecordingPolicy.uniqueOutputFileName(baseName: "录屏 2026-12-29 10.00.00", fileExtension: "mp4", existingNames: existing)
                == "录屏 2026-12-29 10.00.00 (3).mp4",
            "重名文件按 (2), (3) 顺延"
        )
        check(
            ScreenRecordingPolicy.uniqueOutputFileName(baseName: "录屏 2026-12-29 10.00.01", fileExtension: ".mov", existingNames: existing)
                == "录屏 2026-12-29 10.00.01.mov",
            "不重名文件清理前导点号"
        )

        // 8. 格式化、GIF 导出计划与默认目录
        let gifShort = ScreenRecordingPolicy.gifExportPlan(pixelWidth: 1920, pixelHeight: 1080, durationSeconds: 5.0)
        check(gifShort.width == 960 && gifShort.height == 540, "GIF 长边缩放至 960 并保持 16:9")
        check(gifShort.frameCount == 50 && abs(gifShort.frameDelay - 0.1) < 0.001, "5s @ 10fps -> 50 帧 / 0.1s 间隔")
        let gifLong = ScreenRecordingPolicy.gifExportPlan(pixelWidth: 800, pixelHeight: 600, durationSeconds: 120.0)
        check(gifLong.width == 800 && gifLong.height == 600, "小于 960px 不放大")
        check(gifLong.frameCount == 300, "超长视频 GIF 帧数钳制到上限 300 防爆内存")

        check(ScreenRecordingPolicy.formatDuration(0) == "00:00", "0s 格式")
        check(ScreenRecordingPolicy.formatDuration(65.9) == "01:05", "分秒向下取整")
        check(ScreenRecordingPolicy.formatDuration(3665) == "1:01:05", "超过 1 小时显示时分秒")
        check(ScreenRecordingPolicy.formatFileSize(512) == "512 B", "字节显示")
        check(ScreenRecordingPolicy.formatFileSize(2048) == "2 KB", "KB 显示")
        check(ScreenRecordingPolicy.formatFileSize(5 * 1024 * 1024 + 512 * 1024) == "5.5 MB", "MB 显示")

        let movies = URL(fileURLWithPath: "/Users/test/Movies", isDirectory: true)
        check(
            ScreenRecordingPolicy.resolveOutputDirectory(customPath: "", moviesDirectory: movies).path == "/Users/test/Movies/Toolbox",
            "默认目录为 ~/Movies/Toolbox"
        )
        check(
            ScreenRecordingPolicy.resolveOutputDirectory(customPath: "/Volumes/Data/Clips", moviesDirectory: movies).path == "/Volumes/Data/Clips",
            "支持自定义输出目录"
        )

        // 9. 路径缩写、窗口边界钳制、状态栏紧凑宽度、窗口副标与热键冲突校验
        check(
            ScreenRecordingPolicy.compactDisplayPath("/Users/test/Movies/Toolbox", homePath: "/Users/test") == "~/Movies/Toolbox",
            "家目录路径应缩写为 ~/"
        )
        check(
            ScreenRecordingPolicy.compactDisplayPath("/Volumes/SSD/Clips", homePath: "/Users/test") == "/Volumes/SSD/Clips",
            "非家目录路径保持原样"
        )

        let vf = CGRect(x: 0, y: 70, width: 1440, height: 830)
        let overflow = CGRect(x: -50, y: 600, width: 720, height: 580)
        let clamped = ScreenRecordingPolicy.clampedFrame(overflow, inside: vf)
        check(clamped.minX >= vf.minX && clamped.maxX <= vf.maxX, "窗口左右不越界")
        check(clamped.minY >= vf.minY && clamped.maxY <= vf.maxY, "窗口上下不顶进刘海/Dock")

        check(ScreenRecordingPolicy.statusBarWidth(for: 12) == 98, "1小时内菜单栏使用紧凑宽度 98")
        check(ScreenRecordingPolicy.statusBarWidth(for: 3700) == 116, "超过1小时自动扩宽至 116")

        check(
            ScreenRecordingPolicy.windowSubtitle(title: "", width: 1440, height: 900) == "1440×900",
            "无标题窗口显示分辨率"
        )
        check(
            ScreenRecordingPolicy.windowSubtitle(title: "文档", width: 1440, height: 900) == "文档 · 1440×900",
            "有标题窗口保留分辨率"
        )

        check(
            ScreenRecordingPolicy.hotkeyConflictMessage(
                keyCode: 19,
                modifiers: 0x0100,
                otherRecordingKey: (label: "暂停 / 继续", keyCode: 19, modifiers: 0x0100)
            ) != nil,
            "结束与暂停快捷键相同应报错"
        )
        check(
            ScreenRecordingPolicy.hotkeyConflictMessage(
                keyCode: 12,
                modifiers: 0x0100,
                otherRecordingKey: (label: "暂停 / 继续", keyCode: 19, modifiers: 0x0100)
            ) != nil,
            "⌘Q 系统保留键应提示冲突"
        )
        check(
            ScreenRecordingPolicy.hotkeyConflictMessage(
                keyCode: 9,
                modifiers: 0x0800,
                otherRecordingKey: (label: "暂停 / 继续", keyCode: 19, modifiers: 0x0100),
                otherAppHotkeys: [(label: "剪贴板晾衣绳", keyCode: 9, modifiers: 0x0800)]
            ) != nil,
            "与剪贴板快捷键相同应提示冲突"
        )
        check(
            ScreenRecordingPolicy.hotkeyConflictMessage(
                keyCode: 18,
                modifiers: 0x0100,
                otherRecordingKey: (label: "暂停 / 继续", keyCode: 19, modifiers: 0x0100),
                otherAppHotkeys: [(label: "剪贴板晾衣绳", keyCode: 9, modifiers: 0x0800)]
            ) == nil,
            "默认 ⌘1 不应存在冲突"
        )

        // 10. 连续软限幅（杜绝 0.85 -> 0.691 阶跃撕裂爆音）
        check(ScreenRecordingPolicy.softLimit(0.5) == 0.5, "阈值内线性无损通过")
        check(ScreenRecordingPolicy.softLimit(0.85) == 0.85, "阈值点精确连续")
        let below = ScreenRecordingPolicy.softLimit(0.849)
        let above = ScreenRecordingPolicy.softLimit(0.851)
        check(above > below && (above - below) < 0.003, "阈值两侧必须严格单调且平滑连续")
        check(ScreenRecordingPolicy.softLimit(5.0) <= 1.0 && ScreenRecordingPolicy.softLimit(5.0) > 0.99, "正向极端值平滑钳制在 1.0 内")
        check(ScreenRecordingPolicy.softLimit(-5.0) >= -1.0 && ScreenRecordingPolicy.softLimit(-5.0) < -0.99, "负向极端值平滑钳制在 -1.0 内")
        check(ScreenRecordingPolicy.softLimit(.nan) == 0 && ScreenRecordingPolicy.softLimit(.infinity) == 0, "非有限值归零保护")

        print("ScreenRecordingPolicyTests: PASS (\(passedCount) checks)")
    }
}
