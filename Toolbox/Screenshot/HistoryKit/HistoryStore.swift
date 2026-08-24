import AppKit
import CoreGraphics

/// 截图历史（M2，ADR-004）：零依赖文件方案。
/// - 图片：history/<uuid>.png
/// - 索引：history/index.json（新条目在前，原子写入）
/// - 决策记录：GRDB 推迟至查询复杂度真正需要 SQL 时再引入（能耗/简洁优先）。
/// 纪律：仅在截图产生/菜单展开时同步读写，无任何缓存线程或定时器（铁律①）。
public struct HistoryEntry: Codable, Equatable {
    public let id: UUID
    public let created: Date
    public let file: String          // 相对 history 目录的文件名
    public let width: Int
    public let height: Int

    public var imageURL: URL { HistoryStore.dir.appendingPathComponent(file) }
}

public enum HistoryStore {

    /// 用户可配置的保留条数（设置界面调节；默认 50）
    public static var customKeep: Int {
        get { UserDefaults.standard.object(forKey: "fs.history.keep") as? Int ?? 50 }
        set { UserDefaults.standard.set(newValue, forKey: "fs.history.keep") }
    }

    public static var maxKeep: Int { customKeep }

    public static var dir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent("FeatherSnap/history", isDirectory: true)
    }

    private static var indexURL: URL { dir.appendingPathComponent("index.json") }

    /// 记录一次截图。写文件 + 追加索引（单次小 IO）。
    @discardableResult
    public static func record(png: Data, width: Int, height: Int) -> HistoryEntry? {
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let entry = HistoryEntry(id: UUID(),
                                     created: Date(),
                                     file: "\(UUID().uuidString).png",
                                     width: width, height: height)
            try png.write(to: entry.imageURL, options: .atomic)
            var list = loadAll()
            list.insert(entry, at: 0)
            writeIndex(list)
            prune(list, keep: maxKeep)
            return entry
        } catch {
            NSLog("⚠️ 历史记录写入失败: \(error)")
            return nil
        }
    }

    /// 全量索引（新在前）。文件缺失视为空。
    public static func loadAll() -> [HistoryEntry] {
        guard let data = try? Data(contentsOf: indexURL),
              let list = try? JSONDecoder().decode([HistoryEntry].self, from: data)
        else { return [] }
        return list
    }

    /// 读取某条记录的图像。
    public static func loadImage(_ entry: HistoryEntry) -> CGImage? {
        guard let data = try? Data(contentsOf: entry.imageURL) else { return nil }
        return NSImage(data: data)?.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }

    /// 启动时调用的事件驱动清理：只保留最近 keep 条，删除孤儿文件。
    public static func prune(keep: Int = HistoryStore.maxKeep) {
        let list = loadAll()
        guard list.count > keep || hasOrphans(kept: list) else { return }
        prune(list, keep: keep)
    }

    public static func clear() {
        prune([], keep: 0)
    }

    // MARK: - 私有

    private static func prune(_ list: [HistoryEntry], keep: Int) {
        let kept = Array(list.prefix(keep))
        writeIndex(kept)
        let keepFiles = Set(kept.map(\.file) + ["index.json"])
        let fm = FileManager.default
        if let files = try? fm.contentsOfDirectory(atPath: dir.path) {
            for f in files where f.hasSuffix(".png") && !keepFiles.contains(f) {
                try? fm.removeItem(at: dir.appendingPathComponent(f))
            }
        }
    }

    private static func hasOrphans(kept: [HistoryEntry]) -> Bool {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        let pngCount = files.filter { $0.hasSuffix(".png") }.count
        return pngCount != kept.count
    }

    private static func writeIndex(_ list: [HistoryEntry]) {
        guard let data = try? JSONEncoder().encode(list) else { return }
        try? data.write(to: indexURL, options: .atomic)
    }
}
