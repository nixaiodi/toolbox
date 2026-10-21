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
    /// 写系统剪贴板（截图导出的唯一去向）。
    ///
    /// 2026-10-19 用户报修「截图后粘贴的是上一个截图」：原实现 clearContents +
    /// setData 全程不看返回值、不记日志——写失败时剪贴板原封不动留着上一张，
    /// 而截图模块按「零提示」设计不会有任何可见反馈，用户只能粘到旧图。
    /// 现在：写入成败一律记日志（INFO/WARN）+ 失败重试一次，让复发可取证。
    @discardableResult
    static func write(_ png: Data) -> Bool {
        let pb = NSPasteboard.general
        let before = pb.changeCount
        pb.clearContents()
        guard pb.setData(png, forType: .png) else {
            Logger.error("截图复制：写剪贴板失败（\(png.count) 字节，changeCount=\(before)）", module: "Screenshot")
            return false
        }
        let after = pb.changeCount
        if after == before {
            // changeCount 未推进 = daemon 没有认这次写（极罕见），补写一次
            Logger.warning("截图复制：写入后 changeCount 未推进（\(before)）→ 补写一次", module: "Screenshot")
            pb.clearContents()
            guard pb.setData(png, forType: .png) else {
                Logger.error("截图复制：补写失败（\(png.count) 字节）", module: "Screenshot")
                return false
            }
        }
        let settled = pb.changeCount
        Logger.info("截图复制：剪贴板已更新 \(png.count) 字节（changeCount \(before)→\(settled)）", module: "Screenshot")
        // 2026-10-21（F4-14）：写入后 0.5s 单次复核——不是轮询、不是常驻定时器，
        // 只是本次写入的一次性取证。若 changeCount 又被推进，说明别的程序（远程桌面
        // 客户端 / 剪贴板工具 / 另一实例）在我们写完之后改写了剪贴板：用户随后粘贴
        // 拿到的是别人的内容而不是这张截图，症状与「粘贴是上一张」完全一致。
        // 只留痕、不回抢——和系统剪贴板争所有权会把双方都弄坏。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            let now = NSPasteboard.general.changeCount
            if now != settled {
                Logger.warning("截图复制：剪贴板在写入 0.5s 内被其他程序改写（changeCount \(settled)→\(now)）——远程桌面/剪贴板工具的同步会让粘贴拿到别的内容，本次截图可能未被粘贴", module: "Screenshot")
            }
        }
        return true
    }
}

// MARK: - 轻量结果提示 HUD（已禁用）
// 2026-09-23 李工裁定：**截图全程零提示**——含操作反馈/成功/失败/取消。
// 根因：会话内 HUD（画标注、调选区、注释提交等）停留约 1.1s，用户点「复制到剪贴板」
// 时残留未消，被当成「截图完成后的系统提示」。
// 做法：show 空实现；dismiss 保证 teardown/导出时清掉任何历史窗口。
// 不影响其他模块（ToastHUD 等归宿主）。

@MainActor
enum HUD {

    private static var window: NSPanel?
    private static var task: Task<Void, Never>?

    /// 截图模块内一律不提示（2026-09-23 全程零提示）。
    /// - Parameter text: 忽略
    /// - Parameter duration: 忽略
    static func show(_ text: String, duration: TimeInterval = 1.1) {
        // 零提示：不创建窗口、不写日志噪音
    }

    /// 立即关闭可能残留的 HUD（导出/会话收尾时调用）。
    static func dismiss() {
        task?.cancel()
        task = nil
        window?.close()
        window = nil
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

// MARK: - 截图保存目录（F4-3：统一数据根目录 <root>/Screenshots）

enum SaveFolder {
    static var url: URL { ToolboxStorage.screenshotSaveDirectory }

    static func ensureExists() {
        ToolboxStorage.ensureProtectedDirectory(url)
    }

    /// 在 Finder 中显示（不存在则先创建）
    static func reveal() {
        ensureExists()
        NSWorkspace.shared.open(url)
    }

    /// HUD/菜单展示用路径（家目录缩写为 ~，超长中段截断）
    static var displayPath: String { ToolboxStorage.displayPath(url) }
}

// F-1：上次区域（LastRegion/LastRegionStore）已随「上次区域截图」功能整删
