import AppKit

/// 会话覆盖层面板：每屏一张，无边框、透明、屏幕保护级层级。
/// 会话结束即 close + 置 nil —— 空闲期不存在任何会话窗口（能耗铁律③⑥）。
final class OverlayPanel: NSPanel {

    init(contentFrame: NSRect, contentView: NSView) {
        super.init(
            contentRect: contentFrame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        self.level = .screenSaver
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        self.backgroundColor = .clear
        self.isOpaque = false
        self.hasShadow = false
        self.hidesOnDeactivate = false
        self.ignoresMouseEvents = false
        self.acceptsMouseMovedEvents = true
        self.worksWhenModal = true
        self.contentView = contentView
    }

    override var canBecomeKey: Bool { true }   // 接收 Esc/Enter 键盘事件
}
