// Copyright 2026 Toolbox. All rights reserved.
//
// F4 存储迁移独立测试工具（F4-3）
// 编译真实源码 ToolboxStorage + AppSettings + Logger，
// 在临时目录模拟家目录，验证剪切板迁移链路与展示路径；任一断言失败即非零退出。
// F-4：截图历史归档已删除，HistoryStore 场景一并移除。
// 运行后清理全部临时产物（不触碰真实用户数据）。

import Foundation
import SQLite3

var failures = 0
func check(_ cond: Bool, _ name: String) {
    if cond {
        print("✅ \(name)")
    } else {
        failures += 1
        print("❌ \(name)")
    }
}

let fm = FileManager.default
func makeDir(_ url: URL) { try? fm.createDirectory(at: url, withIntermediateDirectories: true) }
func writeData(_ data: Data, to url: URL) { try? data.createParentAndWrite(to: url) }
extension Data {
    func createParentAndWrite(to url: URL) throws {
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try write(to: url, options: .atomic)
    }
}

/// 造一个「结构真实」的剪切板库（BUG-2c 起迁移会开库改写 file_path，
/// 假的 1 字节 history.db 不再是有效替身：sqlite 打开会因文件头非法回收 WAL）。
func makeRealClipboardDB(at url: URL, filePaths: [String]) {
    makeDir(url.deletingLastPathComponent())
    var db: OpaquePointer?
    guard sqlite3_open(url.path, &db) == SQLITE_OK, let db else {
        print("❌ 无法创建测试用剪切板库"); failures += 1; return
    }
    sqlite3_exec(db, "CREATE TABLE items (id INTEGER PRIMARY KEY, category INTEGER, preview TEXT, full_text TEXT, file_path TEXT, content_hash TEXT)", nil, nil, nil)
    let trans = unsafeBitCast(OpaquePointer(bitPattern: -1), to: sqlite3_destructor_type.self)
    for (i, p) in filePaths.enumerated() {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT INTO items (id, category, preview, file_path, content_hash) VALUES (?1, 1, 'p', ?2, 'h')", -1, &stmt, nil) == SQLITE_OK else { continue }
        sqlite3_bind_int(stmt, 1, Int32(i + 1))
        sqlite3_bind_text(stmt, 2, p, -1, trans)
        sqlite3_step(stmt)
        sqlite3_finalize(stmt)
    }
    sqlite3_close(db)
}

/// 读回全部 file_path（校验迁移是否真的改写了库内绝对路径）
func readFilePaths(at url: URL) -> [String] {
    var db: OpaquePointer?
    guard sqlite3_open(url.path, &db) == SQLITE_OK, let db else { return [] }
    defer { sqlite3_close(db) }
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, "SELECT file_path FROM items ORDER BY id", -1, &stmt, nil) == SQLITE_OK else { return [] }
    defer { sqlite3_finalize(stmt) }
    var out: [String] = []
    while sqlite3_step(stmt) == SQLITE_ROW {
        if let c = sqlite3_column_text(stmt, 0) { out.append(String(cString: c)) }
    }
    return out
}

// ============================================================
// F-4：场景一（截图历史迁移）已随截图历史归档功能整删。
// 场景二：剪切板旧键分支B——任意自定义目录 → 该目录即新根，库文件下移 Clipboard/
// ============================================================

do {
    let root = URL(fileURLWithPath: NSTemporaryDirectory() + "f4mig-\(UUID().uuidString)/custom", isDirectory: true)
    makeDir(root.appendingPathComponent("Images/ab"))
    // 结构真实的库：含一条指向「旧目录」的图片绝对路径——正是 BUG-2c 会丢图的那条
    let oldImagePath = root.appendingPathComponent("Images/ab/img.png").path
    makeRealClipboardDB(at: root.appendingPathComponent("history.db"), filePaths: [oldImagePath])
    writeData(Data([0x03]), to: root.appendingPathComponent("Images/ab/img.png"))

    UserDefaults.standard.set(root.path, forKey: AppSettings.clipboardStoragePath)
    UserDefaults.standard.removeObject(forKey: AppSettings.toolboxStorageRoot)

    ToolboxStorage.migrateLegacyClipboardKeyIfNeeded()

    check(UserDefaults.standard.string(forKey: AppSettings.toolboxStorageRoot) == root.path, "场景二 根目录 = 旧自定义目录")
    check(UserDefaults.standard.string(forKey: AppSettings.clipboardStoragePath) == nil, "场景二 旧键已删除")
    let clip = ToolboxStorage.clipboardDirectory
    check(fm.fileExists(atPath: clip.appendingPathComponent("history.db").path), "场景二 history.db 下移 Clipboard/")
    check(fm.fileExists(atPath: clip.appendingPathComponent("Images/ab/img.png").path), "场景二 Images 整体下移")
    check(!fm.fileExists(atPath: root.appendingPathComponent("history.db").path), "场景二 旧位置无残留库文件")

    // BUG-2c 回归：库内绝对路径必须同步改写，否则历史图片全部「已丢失」
    let migratedPaths = readFilePaths(at: clip.appendingPathComponent("history.db"))
    let expected = clip.appendingPathComponent("Images/ab/img.png").path
    check(migratedPaths == [expected], "场景二 库内 image 路径已改写为新目录（实际 \(migratedPaths.first ?? "nil")）")
    check(migratedPaths.first.map { fm.fileExists(atPath: $0) } == true, "场景二 改写后的路径确实指向存在的文件（BUG-2c 核心断言）")

    try? fm.removeItem(at: root.deletingLastPathComponent())
}

// ============================================================
// 场景二·补：搬运失败时必须保留旧键（下次启动可重试），不得静默丢历史
// ============================================================

do {
    let root = URL(fileURLWithPath: NSTemporaryDirectory() + "f4mig-\(UUID().uuidString)/blocked", isDirectory: true)
    makeRealClipboardDB(at: root.appendingPathComponent("history.db"), filePaths: [])
    // 预先把目标 Clipboard 目录造成「同名文件」占位，令 moveItem 必然失败
    makeDir(root.deletingLastPathComponent())
    writeData(Data([0x09]), to: root.appendingPathComponent("Clipboard"))

    UserDefaults.standard.set(root.path, forKey: AppSettings.clipboardStoragePath)
    UserDefaults.standard.removeObject(forKey: AppSettings.toolboxStorageRoot)

    ToolboxStorage.migrateLegacyClipboardKeyIfNeeded()

    check(UserDefaults.standard.string(forKey: AppSettings.clipboardStoragePath) == root.path,
          "场景二·补 搬运失败时旧键必须保留（否则下次启动不再重试）")
    check(fm.fileExists(atPath: root.appendingPathComponent("history.db").path),
          "场景二·补 源库文件必须原地保留，用户数据不丢")

    UserDefaults.standard.removeObject(forKey: AppSettings.clipboardStoragePath)
    UserDefaults.standard.removeObject(forKey: AppSettings.toolboxStorageRoot)
    try? fm.removeItem(at: root.deletingLastPathComponent())
}

// ============================================================
// 场景三：剪切板旧键分支A——目录名恰为 Clipboard → 零搬运，根取父目录
// ============================================================

do {
    let parent = URL(fileURLWithPath: NSTemporaryDirectory() + "f4mig-\(UUID().uuidString)/CustomPlace", isDirectory: true)
    let clipDir = parent.appendingPathComponent("Clipboard", isDirectory: true)
    makeDir(clipDir)
    writeData(Data([0x01]), to: clipDir.appendingPathComponent("history.db"))

    UserDefaults.standard.set(clipDir.path, forKey: AppSettings.clipboardStoragePath)
    UserDefaults.standard.removeObject(forKey: AppSettings.toolboxStorageRoot)

    ToolboxStorage.migrateLegacyClipboardKeyIfNeeded()

    check(UserDefaults.standard.string(forKey: AppSettings.toolboxStorageRoot) == parent.path, "场景三 根 = Clipboard 父目录")
    check(ToolboxStorage.clipboardDirectory.standardizedFileURL == clipDir.standardizedFileURL, "场景三 剪切板目录物理位置不变")
    check(fm.fileExists(atPath: clipDir.appendingPathComponent("history.db").path), "场景三 库文件原地未动")

    try? fm.removeItem(at: parent.deletingLastPathComponent())
}

// ============================================================
// 场景四：旧键为空字符串（从未自定义）→ 仅清键，根回默认
// ============================================================

do {
    UserDefaults.standard.set("", forKey: AppSettings.clipboardStoragePath)
    UserDefaults.standard.set("/tmp/somewhere", forKey: AppSettings.toolboxStorageRoot)
    ToolboxStorage.migrateLegacyClipboardKeyIfNeeded()
    check(UserDefaults.standard.string(forKey: AppSettings.clipboardStoragePath) == nil, "场景四 空旧键已清除")
    check(UserDefaults.standard.string(forKey: AppSettings.toolboxStorageRoot) == "/tmp/somewhere", "场景四 不覆盖已存在的根设置")
    UserDefaults.standard.removeObject(forKey: AppSettings.toolboxStorageRoot)
}

// ============================================================
// 场景五：展示路径缩写
// ============================================================

check(ToolboxStorage.displayPath(URL(fileURLWithPath: NSHomeDirectory() + "/a/b/c")).hasPrefix("~"), "场景五 家目录前缀缩写为 ~")
let long = URL(fileURLWithPath: "/" + String(repeating: "d/", count: 60))
check(ToolboxStorage.displayPath(long).count <= 64, "场景五 超长路径中段截断 ≤64 字符")

if failures == 0 {
    print("✅ F4 存储迁移测试全部通过")
} else {
    print("❌ \(failures) 项断言失败")
    exit(1)
}
