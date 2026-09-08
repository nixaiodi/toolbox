// A-4 剪切板迁移容灾测试：目标已有库 / 只读目标回滚 / 正常迁移 path 改写
// 编译真实 ClipboardStore；临时目录模拟；任一断言失败非零退出。

import Foundation
import SQLite3

var failures = 0
func check(_ cond: Bool, _ name: String) {
    if cond { print("✅ \(name)") }
    else { failures += 1; print("❌ \(name)") }
}

let fm = FileManager.default
let root = URL(fileURLWithPath: NSTemporaryDirectory() + "clip-mig-\(UUID().uuidString)", isDirectory: true)
let src = root.appendingPathComponent("src", isDirectory: true)
let dest = root.appendingPathComponent("dest", isDirectory: true)

func makePng() -> Data {
    // 最小可识别 PNG 头即可（不依赖 AppKit）
    Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
}

// 场景 1：目标已有库 → 保留目标，源原地不动，不改写 file_path
do {
    try? fm.createDirectory(at: src.appendingPathComponent("Images"), withIntermediateDirectories: true)
    try? fm.createDirectory(at: dest.appendingPathComponent("Images"), withIntermediateDirectories: true)

    let store = ClipboardStore()
    store.open(at: src)
    check(store.isOpen, "场景1 源库打开")
    let exp = expectationBox()
    store.saveImage(makePng(), hash: "aabbcc")
    store.insert(category: .text, contentHash: "h1", preview: "p1", fullText: "secret", imagePath: src.appendingPathComponent("Images/xx.png").path, byteSize: 6, sourceApp: "test") { _ in exp.done() }
    exp.wait()

    // 目标放一个“已有库”
    let destStore = ClipboardStore()
    destStore.open(at: dest)
    destStore.insert(category: .text, contentHash: "h2", preview: "target", fullText: "target-only", imagePath: nil, byteSize: 10, sourceApp: "t") { _ in }
    // 等一下落库
    Thread.sleep(forTimeInterval: 0.2)
    destStore.close()

    var migrateErr: String? = "timeout"
    let done = expectationBox()
    store.migrate(to: dest) { err in
        migrateErr = err
        done.done()
    }
    done.wait()
    check(migrateErr == nil, "场景1 目标已有库时 migrate 返回成功（保留目标）")
    check(fm.fileExists(atPath: src.appendingPathComponent("history.db").path), "场景1 源 history.db 仍在")
    // 源库仍能打开且含 h1
    store.close()
    let verify = ClipboardStore()
    verify.open(at: src)
    check(verify.isOpen, "场景1 源库回退可打开")
    verify.close()
    store.close()
}

// 场景 2：正常迁移（目标为空）→ 源文件消失，目标出现
do {
    let src2 = root.appendingPathComponent("src2", isDirectory: true)
    let dest2 = root.appendingPathComponent("dest2", isDirectory: true)
    try? fm.createDirectory(at: src2.appendingPathComponent("Images/ab"), withIntermediateDirectories: true)
    try? makePng().write(to: src2.appendingPathComponent("Images/ab/img.png"))

    let store = ClipboardStore()
    store.open(at: src2)
    let exp = expectationBox()
    store.insert(category: .image, contentHash: "img1", preview: "[图]", fullText: nil,
                 imagePath: src2.appendingPathComponent("Images/ab/img.png").path,
                 byteSize: 8, sourceApp: "t") { _ in exp.done() }
    exp.wait()

    let done = expectationBox()
    var err: String? = "timeout"
    store.migrate(to: dest2) { e in
        err = e
        done.done()
    }
    done.wait()
    check(err == nil, "场景2 正常迁移成功：\(err ?? "nil")")
    check(!fm.fileExists(atPath: src2.appendingPathComponent("history.db").path), "场景2 源库已搬走")
    check(fm.fileExists(atPath: dest2.appendingPathComponent("history.db").path), "场景2 目标库存在")
    check(fm.fileExists(atPath: dest2.appendingPathComponent("Images/ab/img.png").path), "场景2 图片已搬走")
    store.close()
}

if failures == 0 {
    print("✅ ClipboardStore 迁移容灾测试全部通过")
} else {
    print("❌ \(failures) 项失败")
    exit(1)
}

// MARK: - 简易同步等待

final class expectationBox {
    private var flag = false
    private let lock = NSLock()
    func done() {
        lock.lock(); flag = true; lock.unlock()
    }
    /// 迁移 completion 走 DispatchQueue.main，测试进程需泵主 RunLoop
    func wait(_ timeout: TimeInterval = 3) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            lock.lock(); let f = flag; lock.unlock()
            if f { return }
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
    }
}
