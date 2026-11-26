import AppKit

/// 贴图控制器：管理所有悬浮贴图窗（M2）。
/// 能耗纪律：贴图是静态窗口，零定时器；关闭即彻底释放。
@MainActor
final class PinController {

    private(set) var pins: [PinPanel] = []
    weak var coordinator: SessionCoordinator?      // 供右键菜单"保存/复制"复用导出能力

    /// ⌘W 关闭贴图的本地键监视器：仅在「存在贴图」期间挂载，末贴图关闭即拆——
    /// 纯事件推送、零轮询（铁律①）。贴图窗自身 canBecomeKey=false（ADR 红线，
    /// 防止吞掉截图会话的 Esc/mouseMoved），键盘因此必须走监视器而非窗口链路。
    private var keyMonitor: Any?

    var count: Int { pins.count }

    /// 在全局矩形处钉一张成图
    func pin(image: CGImage, at globalRect: CGRect) {
        let panel = PinPanel(image: image, at: globalRect, controller: self)
        pins.append(panel)
        panel.makeKeyAndOrderFront(nil)
        installKeyMonitor()
    }

    func remove(_ panel: PinPanel) {
        pins.removeAll { $0 === panel }
        if pins.isEmpty { uninstallKeyMonitor() }
    }

    func closeAll() {
        for p in pins { p.close() }
        pins.removeAll()
        uninstallKeyMonitor()
    }

    // MARK: ⌘W 关闭（用户裁定 2026-08-24）

    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(
            matching: .keyDown
        ) { [weak self] event in
            guard let self, !self.pins.isEmpty else { return event }
            guard event.keyCode == 13,                      // W
                  event.modifierFlags.contains(.command) else { return event }
            self.closePinUnderCursorOrNewest()
            return nil                                      // 已消费
        }
    }

    private func uninstallKeyMonitor() {
        if let m = keyMonitor { NSEvent.removeMonitor(m) }
        keyMonitor = nil
    }

    /// 光标下优先、否则最新一贴（与用户注意力一致）
    private func closePinUnderCursorOrNewest() {
        let mouse = NSEvent.mouseLocation
        guard let target = pins.first(where: { $0.frame.contains(mouse) }) ?? pins.last else { return }
        target.requestClose()
        HUD.show("✓ 已关闭贴图（⌘W）")
    }
}

/// 悬浮贴图窗：置顶、拖拽移动、滚轮缩放、双击 / ⌘W / 右键关闭。
final class PinPanel: NSPanel {

    let pinView: PinView

    init(image: CGImage, at globalRect: CGRect, controller: PinController) {
        pinView = PinView(image: image, controller: controller)
        super.init(
            contentRect: globalRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false
        )
        self.level = .floating
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = true
        self.isMovableByWindowBackground = true          // 拖拽移动（系统实现，零代码）
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        self.ignoresMouseEvents = false
        self.contentView = pinView
    }

    // 键盘焦点必须永远让给截图覆盖层：贴图若持有 key，会吞掉覆盖层的
    // Esc 且 mouseMoved 只派发给 key 窗口链（M3 回归 bug 根因）。
    // 关闭交互 = 双击 / ⌘W（PinController 本地监视器）/ 右键菜单。
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// 统一关闭入口（双击 / ⌘W / 右键共用），保证 controller 登记同步移除
    func requestClose() { pinView.performClose() }
}

final class PinView: NSView {

    private let image: CGImage
    private weak var controller: PinController?

    init(image: CGImage, controller: PinController) {
        self.image = image
        self.controller = controller
        super.init(frame: NSRect(origin: .zero,
                                 size: NSSize(width: image.width, height: image.height)))
        // 光标反馈跟踪区（inVisibleRect 随缩放自动更新；零轮询）
        addTrackingArea(NSTrackingArea(rect: .zero,
                                       options: [.activeAlways, .cursorUpdate, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        NSImage(cgImage: image,
                size: NSSize(width: image.width, height: image.height)).draw(
            in: bounds, from: .zero, operation: .copy, fraction: 1)
        drawCornerGrips()
    }

    // MARK: - 四角拖拽缩放（等比，对角锚定）

    private enum Corner { case nw, ne, sw, se }
    private var resizeGesture: (corner: Corner, startFrame: NSRect, startLoc: NSPoint)?
    private let cornerHot: CGFloat = 16

    private func corner(at p: NSPoint) -> Corner? {
        let w = bounds.width, h = bounds.height
        if hypot(p.x - 0, p.y - h) <= cornerHot { return .nw }
        if hypot(p.x - w, p.y - h) <= cornerHot { return .ne }
        if hypot(p.x - 0, p.y - 0) <= cornerHot { return .sw }
        if hypot(p.x - w, p.y - 0) <= cornerHot { return .se }
        return nil
    }

    /// 角部视觉提示：黑白双描 L 形，任何背景可见
    private func drawCornerGrips() {
        let w = bounds.width, h = bounds.height
        let specs: [(NSPoint, CGFloat, CGFloat)] = [
            (NSPoint(x: 0, y: h), 1, -1), (NSPoint(x: w, y: h), -1, -1),
            (NSPoint(x: 0, y: 0), 1, 1),  (NSPoint(x: w, y: 0), -1, 1),
        ]
        for (pt, hx, hy) in specs {
            let o = NSPoint(x: pt.x + hx * 2, y: pt.y + hy * 2)
            let p = NSBezierPath()
            p.move(to: NSPoint(x: o.x + hx * 13, y: o.y))
            p.line(to: o)
            p.line(to: NSPoint(x: o.x, y: o.y + hy * 13))
            p.lineWidth = 4; p.lineCapStyle = .round
            NSColor.black.withAlphaComponent(0.45).setStroke(); p.stroke()
            p.lineWidth = 1.8
            NSColor.white.withAlphaComponent(0.92).setStroke(); p.stroke()
        }
    }

    override public func cursorUpdate(with event: NSEvent) {
        if corner(at: convert(event.locationInWindow, from: nil)) != nil {
            NSCursor.crosshair.set()
            return
        }
        super.cursorUpdate(with: event)
    }

    override public func mouseDragged(with event: NSEvent) {
        guard let g = resizeGesture, let win = window,
              let screen = win.screen?.visibleFrame ?? NSScreen.main?.visibleFrame
        else { super.mouseDragged(with: event); return }
        let p = convert(event.locationInWindow, from: nil)
        // 拖出为正的等效位移：西角反向、南角反向（视图坐标 y 向上）
        var dxE = p.x - g.startLoc.x
        var dyE = p.y - g.startLoc.y
        if g.corner == .nw || g.corner == .sw { dxE = -dxE }
        if g.corner == .sw || g.corner == .se { dyE = -dyE }
        let w0 = g.startFrame.width, h0 = g.startFrame.height
        // 等比锁定：取两轴中较松的一轴（跟随光标主方向），钳制到尺寸上下限
        var s = max((w0 + dxE) / w0, (h0 + dyE) / h0)
        s = max(s, max(60 / w0, 40 / h0))
        s = min(s, min(screen.width * 4 / w0, screen.height * 4 / h0))
        let newW = round(w0 * s), newH = round(h0 * s)
        // 对角锚定：西角拖→右缘不动；南角拖→上缘不动
        let originX = (g.corner == .nw || g.corner == .sw)
            ? g.startFrame.maxX - newW : g.startFrame.minX
        let originY = (g.corner == .sw || g.corner == .se)
            ? g.startFrame.maxY - newH : g.startFrame.minY
        win.setFrame(NSRect(origin: NSPoint(x: originX, y: originY),
                            size: NSSize(width: newW, height: newH)), display: true)
    }

    public override func mouseUp(with event: NSEvent) {
        resizeGesture = nil      // 结束缩放手势（未起手则无副作用）
    }

    // MARK: - 缩放（滚轮，光标为锚点）

    override public func scrollWheel(with event: NSEvent) {
        guard !event.hasPreciseScrollingDeltas || abs(event.scrollingDeltaY) > 0.01 else { return }
        let factor = max(0.5, min(1.6, pow(1.0022, -event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 12 : 3))))
        applyZoom(factor, anchorInWindow: convert(event.locationInWindow, from: nil))
    }

    private func applyZoom(_ factor: CGFloat, anchorInWindow anchor: NSPoint) {
        guard let win = window else { return }
        let newW = round(win.frame.width * factor)
        let newH = round(win.frame.height * factor)
        // NSScreen.main 可空（唤醒/拔屏瞬间）；三级兜底失败时放弃本次缩放
        guard let screen = win.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? NSScreen.screens.first?.visibleFrame else { return }
        guard newW >= 60, newH >= 40, newW <= screen.width * 4, newH <= screen.height * 4 else { return }
        var origin = win.frame.origin
        // 光标锚定：缩放前后光标下的内容不动
        origin.x += anchor.x * (1 - factor)
        origin.y += anchor.y * (1 - factor)
        win.setFrame(NSRect(origin: origin, size: NSSize(width: newW, height: newH)), display: true)
    }

    // MARK: - 关闭交互

    override public func mouseDown(with event: NSEvent) {
        // 点击贴图即把 App 带回前台：⌘W 走本地监视器，依赖本 App 处于活跃接收状态。
        // 仅用户显式点击时触发一次，无轮询、无后台激活。
        NSApp.activate(ignoringOtherApps: true)
        let p = convert(event.locationInWindow, from: nil)
        // 四角起手 → 缩放手势（吞掉事件，不触发窗口拖动/双击）
        if let c = corner(at: p), let f = window?.frame {
            resizeGesture = (c, f, p)
            return
        }
        if event.clickCount == 2 { performClose() }      // 双击关闭
        // 其余情况交给 isMovableByWindowBackground 拖拽
    }

    public override func menu(for event: NSEvent) -> NSMenu? { contextMenu() }

    /// 关闭此贴图（双击 / ⌘W / 右键菜单共用出口）
    func performClose() {
        if let panel = window as? PinPanel { controller?.remove(panel) }
        window?.close()
    }

    private func contextMenu() -> NSMenu {
        let menu = NSMenu()
        let copyItem = NSMenuItem(title: "复制图像", action: #selector(copyAction), keyEquivalent: "")
        copyItem.target = self; menu.addItem(copyItem)
        let saveItem = NSMenuItem(title: "保存到截图目录", action: #selector(saveAction), keyEquivalent: "")
        saveItem.target = self; menu.addItem(saveItem)
        menu.addItem(.separator())
        let closeAll = NSMenuItem(title: "关闭全部贴图", action: #selector(closeAllAction), keyEquivalent: "")
        closeAll.target = self; menu.addItem(closeAll)
        let close = NSMenuItem(title: "关闭此贴图 ⌘W", action: #selector(closeSelfAction), keyEquivalent: "")
        close.target = self; menu.addItem(close)
        return menu
    }

    @objc private func copyAction() {
        if let png = ScreenCaptor.pngData(renderCurrent()) { Clipboard.write(png) }
        // 2026-09-18 用户裁定：导出后的描述性提示不保留
    }

    @objc private func saveAction() {
        guard let png = ScreenCaptor.pngData(renderCurrent()),
              SessionCoordinator.saveToFile(png) != nil else {
            controller?.coordinator?.onFeedback?("保存失败，请检查目录权限")
            return
        }
        // 2026-09-18 用户裁定：保存成功后的路径/信息提示不保留
    }

    @objc private func closeSelfAction() { performClose() }
    @objc private func closeAllAction() { controller?.closeAll() }

    /// 以当前缩放渲染成图（位图上下文按窗口 backing 分辨率输出）
    private func renderCurrent() -> CGImage {
        guard let win = window else { return image }
        let sf = win.backingScaleFactor
        let w = max(1, Int(bounds.width * sf))
        let h = max(1, Int(bounds.height * sf))
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h,
                                         bitsPerSample: 8, samplesPerPixel: 4,
                                         hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let ctx = NSGraphicsContext(bitmapImageRep: rep)
        else { return image }
        rep.size = bounds.size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        NSColor.clear.setFill()
        bounds.fill()
        NSImage(cgImage: image,
                size: NSSize(width: image.width, height: image.height)).draw(
            in: bounds, from: .zero, operation: .copy, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        return rep.cgImage ?? image
    }
}
