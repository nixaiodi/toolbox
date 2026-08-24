import AppKit
import CaptureKit
import HotkeyKit
import HistoryKit

/// 设置窗口（M3）：热键自定义 + 历史保留条数 + 数据目录入口。
/// 单例惰性创建；关闭即释放，无驻留资源（铁律①）。
@MainActor
final class SettingsController: NSObject, NSWindowDelegate {

    static private(set) var shared: SettingsController?

    /// 注入：热键重注册回调（设置界面改键后立即生效）
    static func activate(hotkeys: HotkeyManager) {
        if let s = shared { s.hotkeys = hotkeys; return }
        shared = SettingsController(hotkeys: hotkeys)
    }

    private var hotkeys: HotkeyManager
    private var window: NSWindow?

    private init(hotkeys: HotkeyManager) {
        self.hotkeys = hotkeys
        super.init()
        NotificationCenter.default.addObserver(forName: .init("fs.hotkey.changed"),
                                               object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated { self?.refreshLabels() }
        }
    }

    func show() {
        if let w = window { w.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); return }
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 470, height: 210),
                         styleMask: [.titled, .closable],
                         backing: .buffered, defer: false)
        w.title = "轻截图 设置"
        w.delegate = self
        w.contentView = buildContent()
        w.center()
        window = w
        refreshLabels()
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    public func windowWillClose(_ notification: Notification) { window = nil }

    // MARK: - 界面

    private func buildContent() -> NSView {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 470, height: 210))

        func label(_ text: String, _ frame: NSRect) -> NSTextField {
            let l = NSTextField(labelWithString: text)
            l.frame = frame
            l.font = .systemFont(ofSize: 13)
            return l
        }

        container.addSubview(label("全局快捷键（点击右侧方框后按下新组合）",
                                   NSRect(x: 20, y: 172, width: 430, height: 18)))

        var y = 138
        for action in HotkeyAction.allCases {
            container.addSubview(label(action.displayName,
                                       NSRect(x: 24, y: y, width: 90, height: 22)))
            let box = HotkeyRecorderView(action: action) { [weak self] action, combo in
                self?.applyCombo(action, combo: combo)
            }
            box.frame = NSRect(x: 130, y: y - 2, width: 150, height: 26)
            container.addSubview(box)
            y -= 34
        }

        container.addSubview(label("历史记录保留条数",
                                   NSRect(x: 24, y: y + 4, width: 120, height: 18)))
        let slider = NSSlider(value: Double(HistoryStore.maxKeep), minValue: 10, maxValue: 100,
                              target: self, action: #selector(historyCountChanged(_:)))
        slider.frame = NSRect(x: 150, y: y, width: 180, height: 24)
        slider.allowsTickMarkValuesOnly = true
        slider.numberOfTickMarks = 10
        container.addSubview(slider)
        let countLabel = NSTextField(labelWithString: "\\(HistoryStore.maxKeep) 条")
        countLabel.frame = NSRect(x: 340, y: y + 3, width: 80, height: 18)
        countLabel.identifier = NSUserInterfaceItemIdentifier("historyCount")
        container.addSubview(countLabel)

        y -= 40
        let openData = NSButton(title: "打开数据目录", target: self,
                                action: #selector(openHistoryDir))
        openData.bezelStyle = .rounded
        openData.frame = NSRect(x: 24, y: y, width: 130, height: 28)
        container.addSubview(openData)
        let tip = NSTextField(labelWithString: "提示：热键冲突时启动会自动回退到备选组合")
        tip.font = .systemFont(ofSize: 11)
        tip.textColor = .secondaryLabelColor
        tip.frame = NSRect(x: 170, y: y + 7, width: 290, height: 16)
        container.addSubview(tip)

        return container
    }

    private func refreshLabels() {
        guard let view = window?.contentView else { return }
        // 显示以持久化覆盖为真值（registeredCombos 是启动注册表，改键后不回写会显得"没生效"）
        var combos = hotkeys.registeredCombos()
        for (a, c) in HotkeyStore.loadAll() { combos[a] = c }
        for sub in view.subviews where sub is HotkeyRecorderView {
            let rec = sub as! HotkeyRecorderView
            rec.display(combos[rec.action])
        }
    }

    private func applyCombo(_ action: HotkeyAction, combo: HotkeyCombo) {
        do {
            let final = try hotkeys.register(action, combo: combo)
            HotkeyStore.save(final, for: action)
            HUD.show("✓ \(action.displayName)快捷键已设为 \(final.displayString)\(action.displayLetter)", duration: 2.5)
        } catch {
            HUD.show("❌ 该组合已被占用，换一个试试", duration: 2.5)
        }
        refreshLabels()
    }

    @objc private func historyCountChanged(_ sender: NSSlider) {
        let v = Int(sender.doubleValue / 10) * 10
        HistoryStore.customKeep = max(10, min(100, v))
        if let label = window?.contentView?.subviews.first(where: { $0.identifier?.rawValue == "historyCount" })
            as? NSTextField {
            label.stringValue = "\\(HistoryStore.customKeep) 条"
        }
    }

    @objc private func openHistoryDir() {
        HistoryStore.prune()
        NSWorkspace.shared.open(HistoryStore.dir)
    }
}

// MARK: - 热键录制控件

/// 点击进入录制态，按下任意「修饰键+按键」组合完成；Esc 取消。
final class HotkeyRecorderView: NSView {

    let action: HotkeyAction
    var onCapture: (HotkeyAction, HotkeyCombo) -> Void
    private var recording = false

    private let field: NSTextField

    init(action: HotkeyAction, onCapture: @escaping (HotkeyAction, HotkeyCombo) -> Void) {
        self.action = action
        self.onCapture = onCapture
        field = NSTextField(labelWithString: "")
        field.font = .monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
        field.alignment = .center
        super.init(frame: .zero)
        wantsLayer = true
        layer?.borderColor = NSColor.separatorColor.cgColor
        layer?.borderWidth = 1
        layer?.cornerRadius = 6
        addSubview(field)
        toolTip = "点击后按下新组合；Esc 取消"
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        field.sizeToFit()
        field.frame.origin = NSPoint(x: (bounds.width - field.frame.width) / 2,
                                     y: (bounds.height - field.frame.height) / 2)
    }

    func display(_ combo: HotkeyCombo?) {
        field.stringValue = combo.map { "\($0.displayString)\(actionKey)" } ?? "未设置"
        needsDisplay = true
        needsLayout = true
    }

    private var actionKey: String { action.displayLetter }

    override func mouseDown(with event: NSEvent) {
        recording = true
        field.stringValue = "请按下新组合…"
        window?.makeFirstResponder(self)
        needsDisplay = true
    }

    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        guard recording else { return }
        if event.keyCode == 53 {                                    // Esc 取消
            cancelRecording(); return
        }
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard !mods.isEmpty else { return }
        var carbonMods: UInt32 = 0
        if mods.contains(.command) { carbonMods |= HotkeyCombo.command }
        if mods.contains(.option)  { carbonMods |= HotkeyCombo.option }
        if mods.contains(.shift)   { carbonMods |= HotkeyCombo.shift }
        if mods.contains(.control) { carbonMods |= HotkeyCombo.control }
        guard carbonMods != 0 else {
            field.stringValue = "需含 ⌘/⌥/⇧/⌃ 至少一个"
            return
        }
        recording = false
        onCapture(action, HotkeyCombo(keyCode: UInt32(event.keyCode), modifiers: carbonMods))
    }

    override func resignFirstResponder() -> Bool {
        cancelRecording()
        return super.resignFirstResponder()
    }

    private func cancelRecording() {
        guard recording else { return }
        recording = false
        display(nil)
        refreshFromManager()
    }

    private func refreshFromManager() {
        // 从当前注册表回显（SettingsController.refreshLabels 亦可）
        NotificationCenter.default.post(name: .init("fs.hotkey.changed"), object: action)
    }

}
