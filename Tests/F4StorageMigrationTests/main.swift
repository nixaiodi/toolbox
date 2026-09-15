// Copyright 2026 Toolbox. All rights reserved.
//
// F4 存储迁移独立测试工具（F4-3）
// 编译真实源码 ToolboxStorage + AppSettings + Logger，
// 在临时目录模拟家目录，验证剪切板迁移链路与展示路径；任一断言失败即非零退出。
// F-4：截图历史归档已删除，HistoryStore 场景一并移除。
// 运行后清理全部临时产物（不触碰真实用户数据）。

import Foundation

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

// ============================================================
// F-4：场景一（截图历史迁移）已随截图历史归档功能整删。
// 场景二：剪切板旧键分支B——任意自定义目录 → 该目录即新根，库文件下移 Clipboard/
// ============================================================

do {
    let root = URL(fileURLWithPath: NSTemporaryDirectory() + "f4mig-\(UUID().uuidString)/custom", isDirectory: true)
    makeDir(root.appendingPathComponent("Images/ab"))
    writeData(Data([0x01]), to: root.appendingPathComponent("history.db"))
    writeData(Data([0x02]), to: root.appendingPathComponent("history.db-wal"))
    writeData(Data([0x03]), to: root.appendingPathComponent("Images/ab/img.png"))

    UserDefaults.standard.set(root.path, forKey: AppSettings.clipboardStoragePath)
    UserDefaults.standard.removeObject(forKey: AppSettings.toolboxStorageRoot)

    ToolboxStorage.migrateLegacyClipboardKeyIfNeeded()

    check(UserDefaults.standard.string(forKey: AppSettings.toolboxStorageRoot) == root.path, "场景二 根目录 = 旧自定义目录")
    check(UserDefaults.standard.string(forKey: AppSettings.clipboardStoragePath) == nil, "场景二 旧键已删除")
    let clip = ToolboxStorage.clipboardDirectory
    check(fm.fileExists(atPath: clip.appendingPathComponent("history.db").path), "场景二 history.db 下移 Clipboard/")
    check(fm.fileExists(atPath: clip.appendingPathComponent("history.db-wal").path), "场景二 WAL 文件下移")
    check(fm.fileExists(atPath: clip.appendingPathComponent("Images/ab/img.png").path), "场景二 Images 整体下移")
    check(!fm.fileExists(atPath: root.appendingPathComponent("history.db").path), "场景二 旧位置无残留库文件")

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
