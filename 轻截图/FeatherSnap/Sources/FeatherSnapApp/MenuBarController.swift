import AppKit
import CoreGraphics
import CaptureKit
import HotkeyKit
import HistoryKit

@MainActor
final class MenuBarController: NSObject, NSMenuDelegate {

    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let coordinator: SessionCoordinator
    private let permission: PermissionGate
    private let hotkeys: HotkeyManager
    private let menu = NSMenu()

    init(coordinator: SessionCoordinator, permission: PermissionGate, hotkeys: HotkeyManager) {
        self.coordinator = coordinator
        self.permission = permission
        self.hotkeys = hotkeys
        super.init()
        menu.delegate = self          // 每次展开时刷新（热键标签/权限状态）
        guard let button = statusItem.button else { return }
        button.image = NSImage(systemSymbolName: "camera.viewfinder", accessibilityDescription: "轻截图")
        statusItem.menu = menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        rebuild(menu)
    }

    private func rebuild(_ menu: NSMenu) {
        let granted = CGPreflightScreenCaptureAccess()
        let status = NSMenuItem(title: granted ? "权限正常 ✓" : "⚠️ 屏幕录制权限未授权", action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)
        menu.addItem(.separator())

        let combos = hotkeys.registeredCombos()
        func title(_ action: HotkeyAction, _ name: String) -> String {
            if let c = combos[action] { return "\(name)　\(c.displayString)\(action.displayLetter)" }
            return "\(name)　（无快捷键）"
        }
        menu.addItem(item(title(.region, "区域截图"), action: #selector(captureRegion)))
        menu.addItem(item(title(.fullScreen, "全屏截图"), action: #selector(captureFullScreen)))
        menu.addItem(item(title(.lastRegion, "上次区域"), action: #selector(captureLastRegion)))
        menu.addItem(item(title(.pin, "贴图当前选区"), action: #selector(pinSelection)))
        menu.addItem(.separator())
        menu.addItem(item("打开截图文件夹", action: #selector(openSaveFolder)))
        let settings = NSMenuItem(title: "设置…", action: #selector(openSettings), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)
        menu.addItem(.separator())

        // —— 贴图 ——
        if coordinator.pinCount > 0 {
            let closePins = item("关闭全部贴图（\(coordinator.pinCount)）",
                                 action: #selector(closeAllPins))
            closePins.isAlternate = false
            menu.addItem(closePins)
            menu.addItem(.separator())
        }

        // —— 历史记录（最近 10 条：点击=复制，⌥点击=重新贴图）——
        let entries = HistoryStore.loadAll().prefix(10)
        if entries.isEmpty {
            let empty = NSMenuItem(title: "历史记录（空）", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        } else {
            let hist = NSMenuItem(title: "历史记录", action: nil, keyEquivalent: "")
            let sub = NSMenu()
            let fmt = DateFormatter()
            fmt.dateFormat = "MM-dd HH:mm"
            for e in entries {
                let base = NSMenuItem(title: "\(fmt.string(from: e.created)) · \(e.width)×\(e.height)",
                                      action: #selector(historyCopy(_:)), keyEquivalent: "")
                base.target = self
                base.representedObject = e.id.uuidString
                sub.addItem(base)
                let alt = NSMenuItem(title: "贴图该记录",
                                     action: #selector(historyPin(_:)), keyEquivalent: "")
                alt.target = self
                alt.representedObject = e.id.uuidString
                alt.isAlternate = true
                alt.keyEquivalentModifierMask = .option
                sub.addItem(alt)
            }
            sub.addItem(.separator())
            let clear = NSMenuItem(title: "清空历史记录", action: #selector(clearHistory), keyEquivalent: "")
            clear.target = self
            sub.addItem(clear)
            hist.submenu = sub
            menu.addItem(hist)
        }
        menu.addItem(.separator())
        menu.addItem(item("退出轻截图", action: #selector(NSApplication.terminate(_:))))
    }

    private func item(_ title: String, action: Selector) -> NSMenuItem {
        let it = NSMenuItem(title: title, action: action, keyEquivalent: "")
        it.target = self
        return it
    }

    @objc private func captureRegion()     { coordinator.start(mode: .region) }
    @objc private func captureFullScreen() { coordinator.start(mode: .fullScreen) }
    @objc private func captureLastRegion() { coordinator.start(mode: .lastRegion) }
    @objc private func pinSelection()      { coordinator.pinActiveSelection() }
    @objc private func openSaveFolder()    { SaveFolder.reveal() }
    @objc private func openSettings()      { SettingsController.shared?.show() }
    @objc private func closeAllPins()      { coordinator.closeAllPins() }

    private func entry(from sender: NSMenuItem) -> HistoryEntry? {
        guard let idStr = sender.representedObject as? String, let id = UUID(uuidString: idStr)
        else { return nil }
        return HistoryStore.loadAll().first { $0.id == id }
    }
    @objc private func historyCopy(_ sender: NSMenuItem) {
        guard let e = entry(from: sender) else { return }
        coordinator.copyHistory(e)
    }
    @objc private func historyPin(_ sender: NSMenuItem) {
        guard let e = entry(from: sender) else { return }
        coordinator.pinHistory(e)
    }
    @objc private func clearHistory() {
        HistoryStore.clear()
        HUD.show("✓ 已清空历史记录")
    }
}
