// Copyright 2026 Toolbox. All rights reserved.
//
// ScreenRecordingModels.swift
// 录屏模块值类型与配置模型（默认 H.265 + MP4 + 60fps，保存至 ~/Movies/Toolbox）。

import CoreGraphics
import Foundation

/// 录屏模式
enum RecordingMode: String, CaseIterable, Identifiable {
    case display
    case region
    case window

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .display: return "录制全屏"
        case .region: return "录制区域"
        case .window: return "录制窗口"
        }
    }

    var subtitle: String {
        switch self {
        case .display: return "捕获整块显示器画面"
        case .region: return "拖拽框选指定区域"
        case .window: return "点击直接录制单个窗口"
        }
    }

    var symbolName: String {
        switch self {
        case .display: return "display"
        case .region: return "viewfinder.rectangular"
        case .window: return "macwindow"
        }
    }
}

/// 视频容器格式
enum RecordingContainer: String, CaseIterable, Identifiable {
    case mp4
    case mov

    var id: String { rawValue }

    var displayName: String { rawValue.uppercased() }

    var fileExtension: String { rawValue }
}

/// 视频编码器
enum RecordingCodec: String, CaseIterable, Identifiable {
    case hevc
    case h264

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .hevc: return "H.265 (HEVC)"
        case .h264: return "H.264"
        }
    }

    var shortName: String {
        switch self {
        case .hevc: return "H.265"
        case .h264: return "H.264"
        }
    }

    var isHEVC: Bool { self == .hevc }
}

/// 帧率
enum RecordingFrameRate: Int, CaseIterable, Identifiable {
    case fps30 = 30
    case fps60 = 60

    var id: Int { rawValue }

    var displayName: String { "\(rawValue) fps" }
}

/// 画质档位
enum RecordingQuality: String, CaseIterable, Identifiable {
    case low
    case medium
    case high

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .low: return "省空间"
        case .medium: return "标准"
        case .high: return "高画质"
        }
    }

    var multiplier: Double {
        switch self {
        case .low: return 0.6
        case .medium: return 1.0
        case .high: return 1.5
        }
    }
}

/// 录制会话配置快照（每次启动录制时从 SettingsService 读取，会话期间保持不可变）
struct RecordingConfig {
    var container: RecordingContainer
    var codec: RecordingCodec
    var frameRate: RecordingFrameRate
    var quality: RecordingQuality
    var recordSystemAudio: Bool
    var recordMicrophone: Bool
    var showsCursor: Bool
    var excludeSelf: Bool
    var countdownSeconds: Int
    var showPreviewAfterRecording: Bool
    var hideOtherAppsForWindow: Bool
    var outputDirectoryPath: String
    var excludedBundleIDs: [String]

    static func from(settings: SettingsService) -> RecordingConfig {
        RecordingConfig(
            container: RecordingContainer(rawValue: settings.screenRecordContainer) ?? .mp4,
            codec: RecordingCodec(rawValue: settings.screenRecordCodec) ?? .hevc,
            frameRate: RecordingFrameRate(rawValue: settings.screenRecordFPS) ?? .fps60,
            quality: RecordingQuality(rawValue: settings.screenRecordQuality) ?? .medium,
            recordSystemAudio: settings.screenRecordSystemAudio,
            recordMicrophone: settings.screenRecordMicrophone,
            showsCursor: settings.screenRecordShowsCursor,
            excludeSelf: settings.screenRecordExcludeSelf,
            countdownSeconds: max(0, min(5, settings.screenRecordCountdown)),
            showPreviewAfterRecording: settings.screenRecordShowPreview,
            hideOtherAppsForWindow: settings.screenRecordHideOtherApps,
            outputDirectoryPath: settings.screenRecordOutputDir,
            excludedBundleIDs: ScreenRecordingPolicy.normalizedBlocklist(settings.screenRecordExcludedApps)
        )
    }
}

/// 录制目标
enum RecordingTarget {
    case display(displayID: CGDirectDisplayID, frame: CGRect, scaleFactor: CGFloat)
    case region(displayID: CGDirectDisplayID, globalRect: CGRect, screenFrame: CGRect, scaleFactor: CGFloat)
    case window(windowID: CGWindowID, ownerPID: pid_t, frame: CGRect, scaleFactor: CGFloat, title: String)
}

/// 录制完成结果
struct RecordingCompletedResult {
    let fileURL: URL
    let duration: TimeInterval
    let fileSizeBytes: Int64
    let pixelWidth: Int
    let pixelHeight: Int
    let stoppedUnexpectedly: Bool
    let notice: String?
}

/// 供启动面板展示的显示器摘要（纯值类型，用后即丢）
struct RecordingDisplayInfo: Identifiable, Hashable {
    let id: CGDirectDisplayID
    let name: String
    let frame: CGRect
    let scaleFactor: CGFloat
    let pixelWidth: Int
    let pixelHeight: Int
    let isMain: Bool
}

/// 供窗口二级选择页使用的窗口快照（纯值类型，会话结束即释放）
struct RecordingWindowCandidate: Identifiable {
    var id: CGWindowID { windowID }
    let windowID: CGWindowID
    let ownerPID: pid_t
    let appName: String
    let bundleID: String
    let title: String
    /// 全局 AppKit 坐标（左下角原点）
    let globalRect: CGRect
    let scaleFactor: CGFloat
    /// 是否当前在屏幕上可见（false 表示在后台/其他 Space/最小化/隐藏）
    let isOnScreen: Bool
}

/// 供屏蔽列表弹窗使用的运行中应用项
struct RecordingAppItem: Identifiable, Hashable {
    var id: String { bundleID }
    let bundleID: String
    let name: String
}

/// 录制状态
enum RecordingState: Equatable {
    case idle
    case selecting
    case countdown(remaining: Int)
    case recording
    case paused
    case finalizing
}
