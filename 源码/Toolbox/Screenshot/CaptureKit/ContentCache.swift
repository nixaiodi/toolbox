import Foundation
import ScreenCaptureKit

/// SCShareableContent 缓存（capcap 模式：窗口/屏幕枚举是贵操作，必须摊薄）。
/// TTL 2 秒 + actor 串行化，避免并发截图时重复全盘枚举。
public actor ContentCache {

    public static let defaultTTL: TimeInterval = 2.0
    private var cached: SCShareableContent?
    private var fetchedAt: ContinuousClock.Instant?
    private let ttl: TimeInterval

    public init(ttl: TimeInterval = ContentCache.defaultTTL) {
        self.ttl = ttl
    }

    public func content(forceRefresh: Bool = false) async throws -> SCShareableContent {
        if !forceRefresh, let cached, let fetchedAt {
            let elapsed = ContinuousClock.now - fetchedAt
            if Double(elapsed.components.seconds) < ttl { return cached }
        }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        cached = content
        fetchedAt = .now
        return content
    }

    /// 会话结束调用，主动释放缓存引用。
    public func invalidate() {
        cached = nil
        fetchedAt = nil
    }
}
