import AppKit

// 轻截图 FeatherSnap 入口（顶层代码运行于主线程，显式声明隔离）
MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
