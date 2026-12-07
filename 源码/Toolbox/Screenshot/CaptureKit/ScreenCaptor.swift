import AppKit
import CoreGraphics
import os.signpost
import ScreenCaptureKit

/// 冻结帧：一块屏幕在会话开始瞬间的完整位图
public struct FrozenFrame: @unchecked Sendable {
    public let displayID: CGDirectDisplayID
    public let image: CGImage
    public let geometry: ScreenGeometry

    /// 图像像素宽高与视图点尺寸的实际比例（以真实图像为准，不依赖理论 scale）
    public func actualScale(viewSize: CGSize) -> CGFloat {
        guard viewSize.width > 0 else { return geometry.scaleFactor }
        return CGFloat(image.width) / viewSize.width
    }
}

/// 屏幕目标的值类型快照（NSScreen 非 Sendable，并发任务一律使用此结构）
public struct ScreenTarget: Sendable {
    public let displayID: CGDirectDisplayID
    public let geometry: ScreenGeometry

    public init(displayID: CGDirectDisplayID, geometry: ScreenGeometry) {
        self.displayID = displayID
        self.geometry = geometry
    }

    public init(screen: NSScreen) {
        self.displayID = screen.displayID
        self.geometry = ScreenGeometry(frame: screen.frame, scaleFactor: screen.backingScaleFactor)
    }
}

/// 冻结帧双通道捕获（设计文档 §4.2）：
/// 快速通道 CGDisplayCreateImage 抢时间 → SCK 主通道兜底（质量与未来保证）。
/// 注意：CGDisplayCreateImage 自 macOS14 标记废弃但功能正常，此处为隔离的兼容层（铁律④允许项）。
public struct ScreenCaptor: Sendable {

    private let signposter = OSSignposter(subsystem: "com.toolbox.app.screenshot", category: "freeze")
    private let contentCache: ContentCache

    public init(contentCache: ContentCache = ContentCache()) {
        self.contentCache = contentCache
    }

    // MARK: - 冻结帧

    /// 捕获一块屏幕的冻结帧。快速通道失败自动降级 SCK。
    public func freeze(screen: NSScreen) async throws -> FrozenFrame {
        try await freeze(target: ScreenTarget(screen: screen))
    }

    public func freeze(target: ScreenTarget) async throws -> FrozenFrame {
        let state = signposter.beginInterval("freeze.display")
        defer { signposter.endInterval("freeze.display", state) }

        if let fast = LegacyCaptureBridge.displayImage(target.displayID) {
            return FrozenFrame(displayID: target.displayID, image: fast, geometry: target.geometry)
        }
        return try await freezeViaSCK(displayID: target.displayID, geometry: target.geometry)
    }

    /// SCK 单帧截图（macOS 14+）。窗口模式等更精细的过滤在后续里程碑扩展。
    private func freezeViaSCK(displayID: CGDirectDisplayID, geometry: ScreenGeometry) async throws -> FrozenFrame {
        let content = try await contentCache.content()
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
            throw CaptureError.displayNotFound(displayID)
        }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        config.width = Int(geometry.frame.width * geometry.scaleFactor)
        config.height = Int(geometry.frame.height * geometry.scaleFactor)
        config.showsCursor = false
        config.ignoreShadowsDisplay = true   // 显示捕获忽略窗口投影（macOS 14+）

        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        return FrozenFrame(displayID: displayID, image: image, geometry: geometry)
    }

    /// 会话结束主动释放 SCShareableContent 缓存，避免滞留系统窗口引用
    public func invalidateCache() async {
        await contentCache.invalidate()
    }

    // MARK: - 裁剪 / 编码

    /// 按像素 rect 裁剪（rect 需落在图像范围内，超界部分被钳制）。
    public static func crop(_ image: CGImage, pixelRect: CGRect) -> CGImage? {
        let clamped = pixelRect.intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard !clamped.isNull, clamped.width >= 1, clamped.height >= 1 else { return nil }
        return image.cropping(to: clamped)
    }

    /// PNG 编码（离主线程调用）。
    public static func pngData(_ image: CGImage) -> Data? {
        let rep = NSBitmapImageRep(cgImage: image)
        rep.size = NSSize(width: image.width, height: image.height)
        return rep.representation(using: .png, properties: [:])
    }
}

public enum CaptureError: Error, CustomStringConvertible {
    case displayNotFound(CGDirectDisplayID)

    public var description: String {
        switch self {
        case let .displayNotFound(id): return "SCShareableContent 中未找到显示器 id=\(id)"
        }
    }
}

/// 隔离的兼容层：废弃 API 只允许出现在这里（AGENTS.md 铁律④）
enum LegacyCaptureBridge {
    /// CG 快速通道：单次调用约 20-50ms，macOS14 起标记 deprecated 但仍工作。
    static func displayImage(_ displayID: CGDirectDisplayID) -> CGImage? {
        CGDisplayCreateImage(displayID)
    }
}

extension NSScreen {
    /// CGDirectDisplayID（供跨模块屏幕定位使用）
    public var displayID: CGDirectDisplayID {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }
}
