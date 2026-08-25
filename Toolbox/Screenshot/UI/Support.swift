import AppKit

// MARK: - 截图模块性能埋点（FSLOG=1 时写 /tmp/fsperf.csv，发布零副作用）
// 原为 FeatherSnapApp.AppDelegate.fsMark；并入工具箱后独立成模块内助手，
// 解除对宿主 AppDelegate 的横向引用（2026-08-24 集成迁移）。

enum FSPerf {
    static func mark(_ tag: String) {
        guard ProcessInfo.processInfo.environment["FSLOG"] != nil else { return }
        let line = "\(tag),\(Int(Date().timeIntervalSince1970 * 1000))\n"
        if let fh = FileHandle(forWritingAtPath: "/tmp/fsperf.csv") {
            fh.seekToEndOfFile(); fh.write(line.data(using: .utf8)!); fh.closeFile()
        } else {
            try? line.write(toFile: "/tmp/fsperf.csv", atomically: true, encoding: .utf8)
        }
    }
}

// MARK: - 剪贴板

enum Clipboard {
    static func write(_ png: Data) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setData(png, forType: .png)
    }
}

// MARK: - 轻量结果提示 HUD
// 单次出现，Task.sleep 单次延迟后淡出——不用 Timer（铁律①）。

@MainActor
enum HUD {

    private static var window: NSPanel?
    private static var task: Task<Void, Never>?

    /// - Parameters:
    ///   - duration: 停留秒数（路径类信息建议 3~4s）
    static func show(_ text: String, duration: TimeInterval = 1.1) {
        task?.cancel()
        window?.close()

        let mainFrame = NSScreen.main?.frame ?? .zero
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium),
        ]
        let textSize = text.size(withAttributes: attrs)
        let maxW = mainFrame.width * 0.62
        let width = min(max(textSize.width + 36, 180), maxW)
        let size = NSSize(width: width, height: 44)
        let origin = NSPoint(
            x: mainFrame.midX - size.width / 2,
            y: mainFrame.maxY - 90
        )

        let panel = NSPanel(
            contentRect: NSRect(origin: origin, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false
        )
        panel.level = .statusBar
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = HUDView(frame: NSRect(origin: .zero, size: size), text: text)
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.15
            panel.animator().alphaValue = 1
        }
        window = panel

        task = Task { [weak panel] in
            try? await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let panel else { return }
                NSAnimationContext.runAnimationGroup({ ctx in
                    ctx.duration = 0.2
                    panel.animator().alphaValue = 0
                }, completionHandler: {
                    MainActor.assumeIsolated {
                        panel.close()
                        if HUD.window === panel { HUD.window = nil }
                    }
                })
            }
        }
    }
}

final class HUDView: NSView {
    private let text: String
    init(frame: NSRect, text: String) { self.text = text; super.init(frame: frame) }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        let box = bounds.insetBy(dx: 0, dy: 0)
        NSColor.black.withAlphaComponent(0.78).setFill()
        NSBezierPath(roundedRect: box, xRadius: 10, yRadius: 10).fill()
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium),
            .foregroundColor: NSColor.white,
        ]
        let size = text.size(withAttributes: attrs)
        text.draw(at: NSPoint(x: (bounds.width - size.width) / 2,
                              y: (bounds.height - size.height) / 2), withAttributes: attrs)
    }
}

// MARK: - 截图保存目录（F4-3：统一数据根目录 <root>/Screenshots，跟随剪切板存储位置）

enum SaveFolder {
    static var url: URL { ToolboxStorage.screenshotSaveDirectory }

    static func ensureExists() {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    /// 在 Finder 中显示（不存在则先创建）
    static func reveal() {
        ensureExists()
        NSWorkspace.shared.open(url)
    }

    /// HUD/菜单展示用路径（家目录缩写为 ~，超长中段截断）
    static var displayPath: String { ToolboxStorage.displayPath(url) }
}

// MARK: - 上次区域（归一化存储，跨分辨率/跨屏幕复用）

struct LastRegion: Codable {
    let displayID: CGDirectDisplayID
    let normalized: CGRect   // 0...1，相对所在屏幕 frame
}

enum LastRegionStore {
    private static let key = "fs.lastRegion.v1"

    static func save(_ region: LastRegion) {
        guard let data = try? JSONEncoder().encode(region) else { return }
        UserDefaults.standard.set(data, forKey: key)
    }

    static func load() -> LastRegion? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(LastRegion.self, from: data)
    }
}

// MARK: - 小扩展

extension NSScreen {
    /// 光标当前所在的屏幕
    static func screenContainingMouse() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        return screens.first { $0.frame.contains(mouse) }
    }
}
