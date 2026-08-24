// swift-tools-version:5.10
// 轻截图 (FeatherSnap) — M0 骨架
// 模块边界即未来整合边界：Kit 不 import App 壳（见 docs/轻截图-产品设计文档.md §12）
import PackageDescription

let package = Package(
    name: "FeatherSnap",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "FeatherSnap", targets: ["FeatherSnapApp"]),
    ],
    targets: [
        // 纯逻辑/系统能力层：对宿主零感知
        .target(
            name: "CaptureKit",
            path: "Sources/CaptureKit"
        ),
        .target(
            name: "HotkeyKit",
            path: "Sources/HotkeyKit"
        ),
        .target(
            name: "AnnotateKit",
            path: "Sources/AnnotateKit"
        ),
        .target(
            name: "HistoryKit",
            path: "Sources/HistoryKit"
        ),
        // App 壳：组装、菜单栏、会话编排、覆盖层 UI
        .executableTarget(
            name: "FeatherSnapApp",
            dependencies: ["CaptureKit", "HotkeyKit", "AnnotateKit", "HistoryKit"],
            path: "Sources/FeatherSnapApp"
        ),
        // 微型自测运行器（ADR-002：CLT 环境无 XCTest/Swift Testing，采用零依赖自检；
        // Xcode 就绪后迁移回 XCTest 并删除本 target）
        .executableTarget(
            name: "SelfTest",
            dependencies: ["CaptureKit", "HotkeyKit", "AnnotateKit", "HistoryKit"],
            path: "Sources/SelfTest"
        ),
    ]
)
