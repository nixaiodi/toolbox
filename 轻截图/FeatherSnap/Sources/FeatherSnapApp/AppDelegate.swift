import AppKit
import Darwin
import CaptureKit
import HotkeyKit
import HistoryKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {

    private var menuBarController: MenuBarController?
    private let hotkeys = HotkeyManager()
    private lazy var coordinator = SessionCoordinator()
    private let pins = PinController()
    private let permission = PermissionGate()

    static func fsMark(_ tag: String) {
        guard ProcessInfo.processInfo.environment["FSLOG"] != nil else { return }
        let line = "\(tag),\(Int(Date().timeIntervalSince1970 * 1000))\n"
        if let fh = FileHandle(forWritingAtPath: "/tmp/fsperf.csv") {
            fh.seekToEndOfFile(); fh.write(line.data(using: .utf8)!); fh.closeFile()
        } else {
            try? line.write(toFile: "/tmp/fsperf.csv", atomically: true, encoding: .utf8)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if ProcessInfo.processInfo.environment["FSLOG"] != nil { Self.fsMark("launch") }
        if ProcessInfo.processInfo.arguments.contains("-fsAutoSession") {
            let path = "/tmp/fs-autosess.log"
            if FileManager.default.createFile(atPath: path, contents: nil),
               let fh = FileHandle(forWritingAtPath: path) {
                dup2(fh.fileDescriptor, 2)
                fh.closeFile()
            }
        }
        if let idx = ProcessInfo.processInfo.arguments.firstIndex(of: "-fsAutoSession"),
           idx + 1 < ProcessInfo.processInfo.arguments.count,
           let delay = Double(ProcessInfo.processInfo.arguments[idx + 1]) {
            // 调试用一次性延迟触发（DEBUG 工作流专用，发布包无此参数即死代码）
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                AppDelegate.fsMark("trigger")
                self?.coordinator.start(mode: .region)
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                    guard let v = self?.coordinator.activeView else {
                        NSLog("[FSDBG] 基准失败：无覆盖层"); return }
                    if v.phase == .selecting {
                        v.debugConfirmAndExport(rect: NSRect(x: 200, y: 200, width: 500, height: 350))
                    }
                }
            }
        }
        NSApp.setActivationPolicy(.accessory)
        coordinator.onPermissionRequest = { [weak self] onGranted in
            self?.requestScreenPermissionThen(onGranted)
        }
        coordinator.pinController = pins
        HistoryStore.prune()   // 启动时事件驱动清理旧记录（无定时器）

        hotkeys.onAction = { [weak self] action in
            MainActor.assumeIsolated {
                guard let self else { return }
                switch action {
                case .region:     self.coordinator.start(mode: .region)
                case .fullScreen: self.coordinator.start(mode: .fullScreen)
                case .lastRegion: self.coordinator.start(mode: .lastRegion)
                case .pin:        self.coordinator.pinActiveSelection()
                }
            }
        }

        SettingsController.activate(hotkeys: hotkeys)
        let effective = hotkeys.registerWithOverrides()
        let fallbacks = effective.filter(\.usedFallback)
        for hk in fallbacks {
            NSLog("⚠️ 默认热键被占用，已回退: \(hk.action.rawValue) → \(hk.combo.displayString)\(hk.action.displayLetter)")
        }

        menuBarController = MenuBarController(coordinator: coordinator, permission: permission, hotkeys: hotkeys)
        NSLog("✅ FeatherSnap 已启动（M1）")
        if !fallbacks.isEmpty {
            // 延迟提示：等首屏稳定后再弹（单次 Task.sleep，无轮询）
            let notes = fallbacks.map {
                "\($0.action.rawValue)已改用 \($0.combo.displayString)\($0.action.displayLetter)"
            }.joined(separator: "，")
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 800_000_000)
                HUD.show("快捷键冲突，\(notes)", duration: 4.0)
            }
        } else if effective.isEmpty {
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 800_000_000)
                HUD.show("⚠️ 全部快捷键注册失败，请用菜单栏截图", duration: 4.0)
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        hotkeys.unregisterAll()
    }

    /// 权限引导流：preflight 失败 → 引导窗 + 0.75s 临时轮询（唯一合法的临时轮询，授权达成立即销毁）
    func requestScreenPermissionThen(_ onGranted: @escaping @MainActor () -> Void) {
        _ = permission.ensure {
            self.requestScreenPermissionThen(onGranted)
        } onGranted: {
            onGranted()
        }
    }
}
