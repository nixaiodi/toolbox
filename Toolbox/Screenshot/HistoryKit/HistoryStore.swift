import AppKit
import CoreGraphics

/// 截图历史（M2，ADR-004）：零依赖文件方案。
/// - 图片：history/<uuid>.png
/// - 索引：history/index.json（新条目在前，原子写入）
/// - 决策记录：GRDB 推迟至查询复杂度真正需要 SQL 时再引入（能耗/简洁优先）。
/// 纪律：仅在截图产生/菜单展开时同步读写，无任何缓存线程或定时器（铁律①）。
/// 容灾（A-3）：索引损坏时先 bak 恢复，再按 PNG 文件名重建，绝不因 decode 失败 prune 掉全部历史。
public struct HistoryEntry: Codable, Equatable {
    public let id: UUID
    public let created: Date
    public let file: String          // 相对 history 目录的文件名
    public let width: Int
    public let height: Int

    public var imageURL: URL { HistoryStore.dir.appendingPathComponent(file) }
}

/// 索引完整性状态：决定 prune 是否允许清理「索引外」的 PNG（孤儿）。
public enum HistoryIndexIntegrity: Equatable {
    /// 正常读到索引，或目录是全新安装（无索引文件）
    case ok
    /// 索引损坏，已从 index.json.bak 恢复
    case recoveredFromBackup
    /// 索引与 bak 均损坏，已从磁盘 PNG 文件名重建；corrupt 文件已隔离
    case reconstructedFromImages(corruptBackupName: String?)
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
            protectPrivate(target, isDirectory: true)
        } catch {
            NSLog("⚠️ 截图历史迁移中止：目标目录创建失败 \(error)")
            return
        }

        var merged = loadAll().entries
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
    private static var backupURL: URL { dir.appendingPathComponent("index.json.bak") }

    /// Kit 纯净：不引用宿主 ToolboxStorage，本地收紧权限（A-2）。
    private static func protectPrivate(_ url: URL, isDirectory: Bool = false) {
        let perms: NSNumber = isDirectory ? 0o700 : 0o600
        try? FileManager.default.setAttributes([.posixPermissions: perms], ofItemAtPath: url.path)
    }

    /// 记录一次截图。写文件 + 追加索引（单次小 IO）。
    @discardableResult
    public static func record(png: Data, width: Int, height: Int) -> HistoryEntry? {
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            protectPrivate(dir, isDirectory: true)
            let entry = HistoryEntry(id: UUID(),
                                     created: Date(),
                                     file: "\(UUID().uuidString).png",
                                     width: width, height: height)
            try png.write(to: entry.imageURL, options: .atomic)
            protectPrivate(entry.imageURL)
            let loaded = loadAll()
            var list = loaded.entries
            list.insert(entry, at: 0)
            writeIndex(list)
            // 仅在索引完整（或全新）时清理孤儿；损坏重建后的孤儿 PNG 是刚找回的历史，禁止删
            switch loaded.integrity {
            case .ok:
                prune(list, keep: maxKeep)
            case .recoveredFromBackup, .reconstructedFromImages:
                // bak 恢复后列表可信，可正常 prune；重建场景只裁剪超出 keep 的已索引条目，
                // 不按「目录有 PNG 但不在索引」的孤儿规则删文件（那些可能正是未入索引的历史）。
                if case .recoveredFromBackup = loaded.integrity {
                    prune(list, keep: maxKeep)
                } else {
                    trimIndexedOnly(list, keep: maxKeep)
                }
                NSLog("⚠️ 截图历史索引曾损坏，本次已恢复（integrity=\(loaded.integrity)），跳过孤儿清理")
            }
            return entry
        } catch {
            NSLog("⚠️ 历史记录写入失败: \(error)")
            return nil
        }
    }

    /// 全量索引（新在前）。文件缺失视为空；损坏时自动 bak → PNG 重建。
    public static func loadAll() -> (entries: [HistoryEntry], integrity: HistoryIndexIntegrity) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: indexURL.path) else {
            // 全新目录：无索引不算损坏
            return ([], .ok)
        }
        if let data = try? Data(contentsOf: indexURL),
           let list = try? JSONDecoder().decode([HistoryEntry].self, from: data) {
            return (list, .ok)
        }

        // 索引损坏：先隔离，再尝试 bak，最后按 PNG 重建
        let stamp = Self.timestampString()
        let corruptName = "index.json.corrupt-\(stamp)"
        try? fm.moveItem(at: indexURL, to: dir.appendingPathComponent(corruptName))
        NSLog("⚠️ 截图历史索引损坏，已隔离为 \(corruptName)")

        if let bakData = try? Data(contentsOf: backupURL),
           let bakList = try? JSONDecoder().decode([HistoryEntry].self, from: bakData) {
            writeIndex(bakList)
            NSLog("✅ 已从 index.json.bak 恢复截图历史（%d 条）", bakList.count)
            return (bakList, .recoveredFromBackup)
        }

        // bak 也不可解码：一并隔离，避免下次 writeIndex 把坏 bak 当「上一份」再拷回去
        if fm.fileExists(atPath: backupURL.path) {
            try? fm.moveItem(at: backupURL, to: dir.appendingPathComponent("index.json.bak.corrupt-\(stamp)"))
        }
        let rebuilt = reconstructFromImages()
        writeIndex(rebuilt)
        NSLog("⚠️ bak 不可用，已从磁盘 PNG 重建截图历史（%d 条）", rebuilt.count)
        return (rebuilt, .reconstructedFromImages(corruptBackupName: corruptName))
    }

    /// 兼容旧调用点：只要条目列表。
    public static func loadEntries() -> [HistoryEntry] { loadAll().entries }

    /// 读取某条记录的图像。
    public static func loadImage(_ entry: HistoryEntry) -> CGImage? {
        guard let data = try? Data(contentsOf: entry.imageURL) else { return nil }
        return NSImage(data: data)?.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }

    /// 启动时调用的事件驱动清理：只保留最近 keep 条，删除孤儿文件。
    public static func prune(keep: Int = HistoryStore.maxKeep) {
        let loaded = loadAll()
        // 索引损坏重建期间禁止孤儿清理——否则会把找回的历史 PNG 再次删光
        if case .reconstructedFromImages = loaded.integrity {
            trimIndexedOnly(loaded.entries, keep: keep)
            return
        }
        let list = loaded.entries
        guard list.count > keep || hasOrphans(kept: list) else { return }
        prune(list, keep: keep)
    }

    public static func clear() {
        prune([], keep: 0)
    }

    // MARK: - 私有

    private static func timestampString() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f.string(from: Date())
    }

    /// 从目录中现有 <uuid>.png 重建索引（文件 mtime 作时间，图片像素作尺寸）。
    /// 仅在 index 与 bak 均不可解码时调用；宁可尺寸偶发为 0，也不丢条目。
    private static func reconstructFromImages() -> [HistoryEntry] {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(atPath: dir.path) else { return [] }
        var entries: [HistoryEntry] = []
        for name in files where name.hasSuffix(".png") {
            let stem = String(name.dropLast(4))
            guard let id = UUID(uuidString: stem) else { continue }
            let url = dir.appendingPathComponent(name)
            let mtime = (try? fm.attributesOfItem(atPath: url.path)[.modificationDate] as? Date) ?? Date.distantPast
            var w = 0, h = 0
            if let data = try? Data(contentsOf: url), let img = NSImage(data: data) {
                w = Int(img.size.width)
                h = Int(img.size.height)
            }
            entries.append(HistoryEntry(id: id, created: mtime, file: name, width: w, height: h))
        }
        // 新文件在前（与索引约定一致）
        entries.sort { $0.created > $1.created }
        return entries
    }

    /// 只裁剪「已在索引中」且超出 keep 的条目及其 PNG；不扫描目录孤儿。
    private static func trimIndexedOnly(_ list: [HistoryEntry], keep: Int) {
        let kept = Array(list.prefix(keep))
        let dropped = list.dropFirst(keep)
        writeIndex(kept)
        let fm = FileManager.default
        for entry in dropped {
            try? fm.removeItem(at: entry.imageURL)
        }
    }

    private static func prune(_ list: [HistoryEntry], keep: Int) {
        let kept = Array(list.prefix(keep))
        writeIndex(kept)
        let keepFiles = Set(kept.map(\.file) + ["index.json", "index.json.bak"])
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

    /// 原子写索引：先把现有 index.json 复制为 bak，再写入新内容（.atomic）。
    /// bak 只保留一份「上一份成功索引」，损坏恢复时最多回退一步。
    private static func writeIndex(_ list: [HistoryEntry]) {
        guard let data = try? JSONEncoder().encode(list) else {
            NSLog("⚠️ 截图历史索引编码失败，保留原文件")
            return
        }
        let fm = FileManager.default
        if fm.fileExists(atPath: indexURL.path) {
            try? fm.removeItem(at: backupURL)
            try? fm.copyItem(at: indexURL, to: backupURL)
            protectPrivate(backupURL)
        }
        do {
            try data.write(to: indexURL, options: .atomic)
            protectPrivate(indexURL)
        } catch {
            NSLog("⚠️ 截图历史索引写入失败: \(error)")
        }
    }
}
