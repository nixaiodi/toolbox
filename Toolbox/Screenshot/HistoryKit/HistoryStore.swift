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

    /// 历史库当前目录（宿主注入优先，见 relocate）。Kit 纪律：本文件不引用壳层符号，
    /// 统一数据目录由 ScreenshotModule 启动时注入（F4-4），SelfTest 门禁独立编译不受影响。
    private static var relocatedDir: URL?

    /// 宿主注入历史库目录（统一数据根 <root>/ScreenshotHistory）；存储位置变更时重新注入。
    public static func relocate(to url: URL) { relocatedDir = url }

    public static var dir: URL {
        if let relocatedDir { return relocatedDir }
        // 兜底：并入前旧位置（未注入时使用，如 SelfTest 门禁环境）
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent("FeatherSnap/history", isDirectory: true)
    }

    /// 一次性迁移（幂等，启动事件驱动、无定时器）：
    /// 并入前旧库 Application Support/FeatherSnap/history → 当前统一数据目录。
    /// 旧条目时间更早，合并后排在现有记录之后；完成后清空旧目录。
    /// - Parameter baseOverride: 模拟「家目录 Application Support」的注入点（独立测试工具用），nil = 真实路径
    public static func migrateLegacyIfNeeded(baseOverride: URL? = nil) {
        let fm = FileManager.default
        guard let base = baseOverride ?? fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        let legacy = base.appendingPathComponent("FeatherSnap/history", isDirectory: true)
        guard fm.fileExists(atPath: legacy.path) else { return }
        let target = dir
        guard target.standardizedFileURL != legacy.standardizedFileURL else { return }
        do {
            try fm.createDirectory(at: target, withIntermediateDirectories: true)
        } catch {
            NSLog("⚠️ 截图历史迁移中止：目标目录创建失败 \(error)")
            return
        }

        var merged = loadAll()
        let knownFiles = Set(merged.map(\.file))
        var movedCount = 0
        if let data = try? Data(contentsOf: legacy.appendingPathComponent("index.json")),
           let legacyEntries = try? JSONDecoder().decode([HistoryEntry].self, from: data) {
            for entry in legacyEntries where !knownFiles.contains(entry.file) {
                let source = legacy.appendingPathComponent(entry.file)
                guard fm.fileExists(atPath: source.path) else { continue }
                do {
                    try fm.moveItem(at: source, to: target.appendingPathComponent(entry.file))
                    merged.append(entry)   // 旧记录时间更早，追加到尾部维持新在前
                    movedCount += 1
                } catch {
                    NSLog("⚠️ 截图历史迁移跳过 \(entry.file): \(error)")
                }
            }
        }
        writeIndex(merged)

        // 清空旧目录：逐文件删除后再移除空目录（不做递归删除，防误删未知内容）
        if let files = try? fm.contentsOfDirectory(atPath: legacy.path) {
            for f in files { try? fm.removeItem(at: legacy.appendingPathComponent(f)) }
        }
        try? fm.removeItem(at: legacy)

        // 父目录 FeatherSnap 仅在「除 .DS_Store 外为空」时移除（Finder 元数据不算内容）
        let parent = base.appendingPathComponent("FeatherSnap", isDirectory: true)
        if let leftovers = try? fm.contentsOfDirectory(atPath: parent.path) {
            let meaningful = leftovers.filter { $0 != ".DS_Store" }
            if meaningful.isEmpty {
                for f in leftovers { try? fm.removeItem(at: parent.appendingPathComponent(f)) }
                try? fm.removeItem(at: parent)
            }
        }
        // Kit 纯净纪律：不引用宿主 Logger，用系统 NSLog（宿主日志管道会转发捕获）
        NSLog("✅ 截图历史库已从 FeatherSnap/history 迁移至 %@（%d 条）", target.path, movedCount)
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
