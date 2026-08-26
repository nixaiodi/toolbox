import AppKit

/// 工具栏固定尺寸（文件级常量）。粗细三点已移除（滚轮无级调节，用户裁定 2026-08-24）
/// 「光谱」主题（HTML 评审方案F，用户选定）：高度 50 → 54，给品牌光带留呼吸位。
let toolbarSize = NSSize(width: 513, height: 54)

/// 工具栏面板：选区确认后出现，吸附选区下缘（空间不足自动翻转到上方）。
/// 以 addChildWindow 挂在覆盖层 key 面板下；会话结束即移除。
final class ToolbarPanel: NSPanel {

    init(contentView: NSView) {
        super.init(
            contentRect: NSRect(origin: .zero, size: toolbarSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false
        )
        self.level = .screenSaver + 1
        self.backgroundColor = .clear
        self.isOpaque = false
        self.hasShadow = true
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        self.worksWhenModal = true
        self.contentView = contentView
    }

    override var canBecomeKey: Bool { false }   // 键盘焦点始终留在覆盖层
    override var canBecomeMain: Bool { false }

    /// 依据选区全局矩形计算吸附位置。
    /// 两级吸附策略（2026-08-24 用户裁定，冻结交互）：① 恒在选区下方外部；
    /// ② 下方放不下 → 选区内侧底部。不再翻转到上方——
    /// 「区域往下拖、工具栏往上跳」即旧三级策略的上翻分支所致。
    /// F4-7（2026-08-26）：水平钳位改用约束解算后的真实尺寸——控件栈内容宽 ≈597
    /// 大于设计常量 toolbarSize.width=513，按常量钳位贴右缘时整条溢出屏幕 84pt；
    /// 所在屏改为按选区矩形反推（原 window.screen 传参为 nil 时退主屏，副屏选区会钳错屏）。
    func snapTo(selectionGlobalRect sel: CGRect, screenFrame: CGRect) {
        // 先把窗口尺寸同步到内容视图的 fittingSize（约束系统的最小满足尺寸，
        // 与布局收敛后的实际尺寸一致），再做几何计算——消除「吸附时尺寸未收敛」的时序差。
        if let cv = contentView {
            let fit = cv.fittingSize
            if fit.width > 0, fit.height > 0, fit != frame.size {
                setContentSize(fit)
            }
        }
        let size = frame.size
        // 所在屏：选区必然落在其覆盖层所在屏内，按矩形反推最可靠
        let screen = NSScreen.screens.first { $0.frame.intersects(sel) }
            ?? NSScreen.screens.first { $0.frame == screenFrame }
            ?? NSScreen.main
        let sf = screen?.frame ?? screenFrame
        let margin: CGFloat = 12
        let originX = max(sf.minX + 8,
                          min(sel.midX - size.width / 2, sf.maxX - size.width - 8))
        var originY = sel.minY - margin - size.height               // ① 下方外部
        let branch: String
        if originY < sf.minY + 8 {                                  // ② 选区内侧底部兜底
            originY = max(sf.minY + 8, sel.minY + margin)
            branch = "inside"
        } else {
            branch = "below"
        }
        NSLog("[FSBAR] snapTo \(branch): sel=\(sel) size=\(size) screen=\(String(describing: sf)) -> x=\(originX) y=\(originY)")
        setFrameOrigin(NSPoint(x: originX, y: originY))
    }
}

// MARK: - 光谱主题色板（与工具箱官网同源：蓝→青→紫）

private enum Spectrum {
    static let blue   = NSColor(srgbRed: 0.04, green: 0.52, blue: 1.00, alpha: 1)   // 0A84FF
    static let cyan   = NSColor(srgbRed: 0.39, green: 0.82, blue: 1.00, alpha: 1)   // 64D2FF
    static let violet = NSColor(srgbRed: 0.75, green: 0.35, blue: 0.95, alpha: 1)   // BF5AF2
    static let band: [CGColor] = [blue.cgColor, cyan.cgColor, violet.cgColor]
    static let pill: [NSColor] = [blue, cyan]
}

/// 渐变药丸按钮：选中态/常驻态以 NSGradient 自绘背景。
/// 不用 sublayer 做背景——CALayer 渲染序为 contents→sublayers，sublayer 会盖住图标。
final class GradientPillButton: NSButton {

    /// 工具类按钮由 refresh 切换；保存键为常驻渐变
    var isSelectedStyle = false { didSet { syncGlow(); needsDisplay = true } }
    var alwaysPill = false { didSet { syncGlow(); needsDisplay = true } }

    private var pillOn: Bool { isSelectedStyle || alwaysPill }

    override func draw(_ dirtyRect: NSRect) {
        if pillOn {
            let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5),
                                    xRadius: 9, yRadius: 9)
            NSGradient(starting: Spectrum.pill[0], ending: Spectrum.pill[1])!
                .draw(in: path, angle: -45)          // 视觉：左上蓝 → 右下青（CSS 135deg 同向）
        }
        super.draw(dirtyRect)
    }

    private func syncGlow() {
        guard wantsLayer, let l = layer else { return }
        l.shadowColor = Spectrum.blue.cgColor
        l.shadowOpacity = pillOn ? 0.55 : 0
        l.shadowRadius = pillOn ? 7 : 0
        l.shadowOffset = .zero
    }
}

/// 工具栏内容视图：「光谱」主题——深空玻璃 + 品牌渐变光带 + 渐变选中态。
/// 设计参考 CleanShot / Flameshot（仅借鉴交互设计，不引用其代码，许可合规）。
/// 能耗纪律：全部装饰为静态图层/静态绘制，零动画、零定时器。
final class ToolbarView: NSView {

    struct Handlers {
        var selectTool: (ToolKind) -> Void = { _ in }
        var selectColor: (Int) -> Void = { _ in }
        var selectMosaicMode: (Int) -> Void = { _ in }   // 0=画笔 1=方框
        var undo: () -> Void = {}
        var redo: () -> Void = {}
        var pin: () -> Void = {}
        var save: () -> Void = {}
        var copy: () -> Void = {}
        var cancel: () -> Void = {}
    }

    var handlers = Handlers()

    private var toolButtons: [GradientPillButton] = []
    private var colorMasterButton: NSButton!
    /// 当前色圆点与展开指示（图层引用，refresh 时改填充即可，与尺寸无关）
    private var colorDotLayer: CAShapeLayer?
    private var chevronLayer: CAShapeLayer?
    /// 颜色二级色板子面板（F4-8）：挂在工具栏窗口下，随工具栏拖动
    private var colorPalettePanel: ColorPalettePanel?
    private var colorPaletteContent: ColorPopoverContentView?
    /// 色板展开期的点击监视器（仅展开期存在：收起即拆，会话收尾兜底拆除——能耗红线①纪律）
    private var paletteClickMonitor: Any?
    private var undoButton: NSButton!
    private var redoButton: NSButton!

    // —— 光谱主题资产 ——
    private enum HoverRole { case normal, cancel }
    private var hoverRoles: [ObjectIdentifier: HoverRole] = [:]

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true

        // 根层不裁剪：承载外部蓝色辉光（静态 shadow，无动画）
        layer?.masksToBounds = false
        layer?.shadowColor = Spectrum.blue.cgColor
        layer?.shadowOpacity = 0.22
        layer?.shadowRadius = 16
        layer?.shadowOffset = .zero

        // 玻璃底座：直角 + 发丝描边（描边挂在裁剪层上）。
        // 直角是用户裁定（2026-08-25）：macOS 26 液态玻璃下 layer.cornerRadius 与
        // maskImage 都无法完整裁剪材质 backdrop 与窗口阴影，圆角外侧总会露出直角残影；
        // 内容与窗口同为直角后两者形状恒一致，残影在几何上不可能出现。
        let glass = NSVisualEffectView(frame: bounds)
        glass.material = .hudWindow
        glass.state = .active
        glass.isEmphasized = true
        glass.autoresizingMask = [.width, .height]
        glass.wantsLayer = true
        glass.layer?.masksToBounds = true
        glass.layer?.borderColor = NSColor.white.withAlphaComponent(0.13).cgColor
        glass.layer?.borderWidth = 1
        addSubview(glass)
        glass.layer.map { tintLayer($0) }
        bandLayer()

        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.spacing = 7
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        // —— 六个标注工具（四态图标随子模式切换）——
        let toolTips: [ToolKind: String] = [
            .arrow: "箭头：拖拽绘制指向箭头",
            .rectangle: "矩形：拖拽框选标注",
            .text: "文字：点击选位置后直接打字，Enter 提交",
            .mosaic: "马赛克：再次点击切换画笔／方框",
            .eraser: "橡皮擦：再次点击切换画笔／方框",
            .counter: "序号：点击放置自动递增的数字",
            .callout: "注释：点击放置气泡标注，Enter 提交 · 空文本时点框体翻转尾巴",
        ]
        for (i, kind) in ToolKind.allCases.enumerated() {
            let b = pillButton(image: ToolbarIcons.icon(for: kind),
                               tip: toolTips[kind] ?? kind.displayName)
            b.tag = i
            b.action = #selector(toolTapped(_:))
            toolButtons.append(b)
            registerHover(b, role: .normal)
            stack.addArrangedSubview(b)
        }

        stack.addArrangedSubview(divider())

        // —— 颜色：收起为单钮（F4-8，2026-08-26 用户裁定）：显示当前色 + 展开指示，
        //    点击弹出二级色板。六色全展占 ~155pt，收起后色区仅 ~41pt ——
        colorMasterButton = NSButton(title: "", target: self, action: #selector(colorMasterTapped))
        colorMasterButton.isBordered = false
        colorMasterButton.wantsLayer = true
        colorMasterButton.layer?.masksToBounds = false
        colorMasterButton.setButtonType(.momentaryChange)
        registerHover(colorMasterButton, role: .normal)
        colorMasterButton.toolTip = "颜色：点击展开色板"
        stack.addArrangedSubview(colorMasterButton)
        NSLayoutConstraint.activate([
            colorMasterButton.widthAnchor.constraint(equalToConstant: 34),
            colorMasterButton.heightAnchor.constraint(equalToConstant: 30),
        ])
        // 当前色圆点（左）+ 下展开指示（右），图层坐标原点在左下
        let dot = CAShapeLayer()
        dot.fillColor = NSColor.labelColor.cgColor          // 初值，refresh 按当前色回刷（F4-10b 自适应）
        dot.path = CGPath(ellipseIn: CGRect(x: 5, y: 7, width: 16, height: 16), transform: nil)
        colorMasterButton.layer?.addSublayer(dot)
        colorDotLayer = dot
        let chevron = CAShapeLayer()
        let chev = CGMutablePath()
        chev.move(to: CGPoint(x: 24, y: 17))
        chev.addLine(to: CGPoint(x: 27, y: 14))
        chev.addLine(to: CGPoint(x: 30, y: 17))
        chevron.path = chev
        chevron.fillColor = nil
        chevron.strokeColor = NSColor.labelColor.withAlphaComponent(0.85).cgColor   // F4-10b：随外观自适应
        chevron.lineWidth = 1.6
        chevron.lineCap = .round
        chevron.lineJoin = .round
        colorMasterButton.layer?.addSublayer(chevron)
        chevronLayer = chevron

        stack.addArrangedSubview(divider())

        // —— 撤销 / 重做 ——
        undoButton = iconButton(symbol: "arrow.uturn.backward", fallbackTitle: "↩",
                                tip: "撤销 ⌘Z", size: 30)
        undoButton.action = #selector(undoTapped)
        redoButton = iconButton(symbol: "arrow.uturn.forward", fallbackTitle: "↪",
                                tip: "重做 ⇧⌘Z", size: 30)
        redoButton.action = #selector(redoTapped)

        stack.addArrangedSubview(divider())

        // —— 动作 ——
        let pinBtn = iconButton(symbol: "pin", fallbackTitle: "📌",
                                tip: "贴图：钉在屏幕原位置（双击 / ⌘W 关闭）", size: 30)
        pinBtn.action = #selector(pinTapped)
        stack.addArrangedSubview(pinBtn)

        let save = pillButton(symbol: "square.and.arrow.down", fallbackTitle: "存",
                              tip: "保存到截图目录 · 双击空白 = 复制到剪贴板", size: 30)
        save.alwaysPill = true                                   // 光谱签名：保存键常驻渐变
        save.action = #selector(saveTapped)
        stack.addArrangedSubview(save)

        let copy = iconButton(symbol: "doc.on.doc", fallbackTitle: "⧉",
                              tip: "复制到剪贴板 Enter", size: 30)
        copy.action = #selector(copyTapped)
        stack.addArrangedSubview(copy)

        let cancel = iconButton(symbol: "xmark.circle.fill", fallbackTitle: "✕",
                                tip: "取消 Esc", size: 30)
        cancel.action = #selector(cancelTapped)
        registerHover(cancel, role: .cancel)                     // 悬停红色警示（光谱细节）
        stack.addArrangedSubview(cancel)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            widthAnchor.constraint(greaterThanOrEqualToConstant: 460),
            heightAnchor.constraint(equalToConstant: toolbarSize.height),
        ])
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    // MARK: 光谱装饰层（静态，一次性布局）

    /// 深空色调层：压暗 HUD 材质贴近评审稿 rgba(22,22,29,.45)。
    /// 直角（2026-08-25 用户裁定，理由见 init 内玻璃底座注释）。
    private func tintLayer(_ below: CALayer) {
        let tint = CALayer()
        tint.frame = bounds
        tint.backgroundColor = NSColor(srgbRed: 0.086, green: 0.086, blue: 0.114,
                                       alpha: 0.45).cgColor
        layer?.insertSublayer(tint, above: below)
    }

    /// 品牌光带：顶部 2pt 蓝→青→紫静态渐变（光谱主题的视觉签名）
    private func bandLayer() {
        let band = CAGradientLayer()
        band.frame = CGRect(x: 16, y: bounds.height - 2, width: bounds.width - 32, height: 2)
        band.colors = Spectrum.band
        band.startPoint = CGPoint(x: 0, y: 0.5)
        band.endPoint = CGPoint(x: 1, y: 0.5)
        band.cornerRadius = 1
        layer?.addSublayer(band)
        // 控件栈随后 addSubview，自然位于光带之上
    }

    // MARK: 颜色二级色板（F4-8）
    // 不用 NSPopover：macOS 26 实测其 transient 关闭机制会吞掉弹层内部点击
    //（合成真实点击探针 4/4 复现：弹层被当外部点击收起、色值不变），
    // 且外部修改其窗口层级后关闭状态机粘滞。改用与工具栏同源的子面板模式（本项目已验证可靠）。

    var isColorPopoverShown: Bool { colorPalettePanel != nil }

    /// 锚定当前色钮弹出：优先上方 6pt（不遮挡工具栏），贴屏顶翻转到下方；
    /// 水平对齐色钮并钳进所在屏（F4-7 同纪律：全部用真实尺寸计算）
    private func showColorPopover() {
        guard colorPalettePanel == nil, let barWindow = colorMasterButton.window else { return }
        let content = ColorPopoverContentView()
        content.selectColor = { [weak self] index in
            self?.handlers.selectColor(index)
            self?.closeColorPopover()                   // 选中即收起
        }
        colorPaletteContent = content
        let panel = ColorPalettePanel(contentView: content)
        let btnFrame = barWindow.convertToScreen(
            colorMasterButton.convert(colorMasterButton.bounds, to: nil))
        let screen = NSScreen.screens.first { $0.frame.intersects(btnFrame) }
            ?? barWindow.screen ?? NSScreen.main
        let sf = screen?.frame ?? btnFrame
        let size = panel.frame.size
        var origin = NSPoint(x: btnFrame.midX - size.width / 2, y: btnFrame.maxY + 6)
        if origin.y + size.height > sf.maxY - 8 {
            origin.y = btnFrame.minY - 6 - size.height  // 上方放不下 → 色钮下方
        }
        origin.x = max(sf.minX + 8, min(origin.x, sf.maxX - size.width - 8))
        panel.setFrameOrigin(origin)
        barWindow.addChildWindow(panel, ordered: .above)
        panel.orderFrontRegardless()
        colorPalettePanel = panel
        content.setSelected(refreshColorIndex)
        installPaletteDismissMonitor()
    }

    func closeColorPopover() {
        guard let panel = colorPalettePanel else { return }
        colorPalettePanel = nil                         // 先摘状态：监视器/重入均据此短路
        if let m = paletteClickMonitor { NSEvent.removeMonitor(m) }
        paletteClickMonitor = nil
        panel.parent?.removeChildWindow(panel)
        panel.close()
    }

    /// 展开期点击监视器：点在色板内放行给色点；点在主钮放行（由主钮自身开合，避免关了又开）；
    /// 其余外部点击收起色板且事件继续投递（工具钮等照常响应）。
    /// 生命周期严格有界：show 时装、close 时拆、teardown 兜底拆——非常驻（能耗红线①）。
    private func installPaletteDismissMonitor() {
        guard paletteClickMonitor == nil else { return }
        paletteClickMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            guard let self, self.colorPalettePanel != nil else { return event }
            if event.window === self.colorPalettePanel { return event }
            if event.window === self.colorMasterButton.window,
               self.colorMasterButton.bounds.contains(
                   self.colorMasterButton.convert(event.locationInWindow, from: nil)) {
                return event
            }
            self.closeColorPopover()
            return event
        }
    }

    /// refresh 回刷的最新色索引（色板展开瞬间同步选中高亮用）
    private var refreshColorIndex = 0

    // MARK: 控件工厂

    private func iconButton(symbol: String, fallbackTitle: String, tip: String, size: CGFloat) -> NSButton {
        let b = NSButton(title: "", target: self, action: nil)
        if let img = NSImage(systemSymbolName: symbol, accessibilityDescription: tip) {
            b.image = img
            b.contentTintColor = .white
        } else {
            b.title = fallbackTitle                     // SF Symbols 缺失时的兜底
        }
        styleSelectable(b, size: size)
        registerHover(b, role: .normal)
        b.toolTip = tip
        return b
    }

    private func pillButton(image: NSImage, tip: String) -> GradientPillButton {
        let b = GradientPillButton(title: "", target: self, action: nil)
        b.image = image
        b.imagePosition = .imageOnly
        styleSelectable(b, size: 34)
        b.toolTip = tip
        return b
    }

    private func pillButton(symbol: String, fallbackTitle: String, tip: String, size: CGFloat) -> GradientPillButton {
        let b = GradientPillButton(title: "", target: self, action: nil)
        if let img = NSImage(systemSymbolName: symbol, accessibilityDescription: tip) {
            b.image = img
            b.contentTintColor = .white
        } else {
            b.title = fallbackTitle
        }
        styleSelectable(b, size: size)
        b.toolTip = tip
        return b
    }

    private func styleSelectable(_ b: NSButton, size: CGFloat) {
        b.isBordered = false
        b.wantsLayer = true
        b.layer?.cornerRadius = 9
        b.layer?.masksToBounds = false                  // 选中辉光允许外溢
        b.setButtonType(.momentaryChange)
        NSLayoutConstraint.activate([
            b.widthAnchor.constraint(equalToConstant: size),
            b.heightAnchor.constraint(equalToConstant: size),
        ])
    }

    private func divider() -> NSView {
        let v = NSBox()
        v.boxType = .separator
        v.translatesAutoresizingMaskIntoConstraints = false
        v.heightAnchor.constraint(equalToConstant: 22).isActive = true
        return v
    }

    // MARK: 悬停反馈（跟踪区驱动，零轮询）

    private func registerHover(_ b: NSButton, role: HoverRole) {
        hoverRoles[ObjectIdentifier(b)] = role
        // inVisibleRect：约束布局前后 bounds 变化自动跟随（零手动同步）
        let area = NSTrackingArea(rect: .zero,
                                  options: [.activeAlways, .mouseEnteredAndExited, .inVisibleRect],
                                  owner: self, userInfo: ["btn": b])
        b.addTrackingArea(area)
    }

    private func applyHover(_ entered: Bool, button: NSButton) {
        guard button.isEnabled else { return }
        switch hoverRoles[ObjectIdentifier(button)] {
        case .cancel:
            button.layer?.backgroundColor = entered
                ? NSColor(srgbRed: 1.00, green: 0.27, blue: 0.23, alpha: 0.25).cgColor
                : nil
            button.contentTintColor = entered
                ? NSColor(srgbRed: 1.00, green: 0.50, blue: 0.47, alpha: 1) : .white
        default:
            // 选中药丸自身已有强背景，悬停不加底色避免脏色
            if let pill = button as? GradientPillButton, pill.pillVisible { return }
            button.layer?.backgroundColor = entered
                ? NSColor.white.withAlphaComponent(0.10).cgColor : nil
        }
    }

    override public func mouseEntered(with event: NSEvent) {
        guard let b = event.trackingArea?.userInfo?["btn"] as? NSButton else { return }
        applyHover(true, button: b)
    }

    override public func mouseExited(with event: NSEvent) {
        guard let b = event.trackingArea?.userInfo?["btn"] as? NSButton else { return }
        applyHover(false, button: b)
    }

    // MARK: 状态回刷

    func refresh(tool: ToolKind?, colorIndex: Int, strokeWidth: CGFloat,
                 canUndo: Bool, canRedo: Bool,
                 mosaicRect: Bool = false, eraserRect: Bool = false) {
        // 无工具态（tool=nil）时所有药丸熄灭：拖动选区移动、点元素编辑
        let idx = tool.flatMap { ToolKind.allCases.firstIndex(of: $0) }
        for (i, b) in toolButtons.enumerated() {
            b.isSelectedStyle = (idx != nil && i == idx) // 光谱渐变药丸 + 辉光
            if let k = ToolKind.allCases[safe: i], k == .mosaic || k == .eraser {
                let rect = (k == .mosaic) ? mosaicRect : eraserRect
                b.image = toolIcon(k, rect: rect)       // 四态图标随模式切换
            }
        }
        refreshColorIndex = colorIndex
        colorDotLayer?.fillColor = Palette.cgColor(colorIndex)   // 单钮显示当前色
        if colorPalettePanel != nil { colorPaletteContent?.setSelected(colorIndex) }
        undoButton.isEnabled = canUndo
        redoButton.isEnabled = canRedo
        undoButton.alphaValue = canUndo ? 1 : 0.35      // 禁用态视觉降噪
        redoButton.alphaValue = canRedo ? 1 : 0.35
    }

    // MARK: 事件

    override public func mouseDown(with event: NSEvent) {
        window?.performDrag(with: event)   // 空白处拖动工具栏
    }

    @objc private func toolTapped(_ sender: NSButton) {
        if let kind = ToolKind.allCases[safe: sender.tag] { handlers.selectTool(kind) }
    }
    @objc private func colorMasterTapped() {
        isColorPopoverShown ? closeColorPopover() : showColorPopover()
    }
    @objc private func undoTapped()   { handlers.undo() }
    @objc private func redoTapped()   { handlers.redo() }
    @objc private func pinTapped()    { handlers.pin() }
    @objc private func saveTapped()   { handlers.save() }
    @objc private func copyTapped()   { handlers.copy() }
    @objc private func cancelTapped() { handlers.cancel() }
}

/// 颜色二级色板面板（F4-8）：与 ToolbarPanel 同源的无铬边框子面板模式。
/// 层级 screenSaver+2（工具栏 +1 之上）；以 addChildWindow 挂工具栏窗口下，随工具栏拖动。
final class ColorPalettePanel: NSPanel {

    init(contentView: NSView) {
        let fit = contentView.fittingSize
        super.init(
            contentRect: NSRect(origin: .zero,
                                size: fit.width > 0 ? fit : NSSize(width: 192, height: 36)),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false
        )
        self.level = .screenSaver + 2
        self.backgroundColor = .clear
        self.isOpaque = false
        self.hasShadow = true
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        self.worksWhenModal = true
        self.contentView = contentView
    }

    override var canBecomeKey: Bool { false }   // 键盘焦点始终留在覆盖层（与工具栏同纪律）
    override var canBecomeMain: Bool { false }
}

/// 颜色二级色板内容（F4-8）：六色横排。选中=白色描边加粗（与旧主栏「回归经典样式」一致）。
/// 自带深空底色 + 发丝描边（宿主是无铬边框面板，不再依赖 NSPopover 的系统外观）；
/// 直角与工具栏一致（2026-08-25 用户裁定）。
final class ColorPopoverContentView: NSView {

    var selectColor: (Int) -> Void = { _ in }

    private var dots: [NSButton] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor(srgbRed: 0.086, green: 0.086, blue: 0.114,
                                         alpha: 0.92).cgColor   // 深空色调（与工具栏 tint 同源）
        layer?.borderColor = NSColor.white.withAlphaComponent(0.13).cgColor
        layer?.borderWidth = 1
        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        for (i, entry) in Palette.colors.enumerated() {
            let b = NSButton(title: "", target: self, action: #selector(dotTapped(_:)))
            b.tag = i                                           // ⚠ action 靠 tag 区分色索引
            b.isBordered = false
            b.wantsLayer = true
            b.layer?.cornerRadius = 10
            b.layer?.masksToBounds = false
            let rgb = entry.rgb
            b.layer?.backgroundColor = NSColor(srgbRed: rgb.0, green: rgb.1, blue: rgb.2, alpha: 1).cgColor
            b.layer?.borderWidth = 1
            b.layer?.borderColor = NSColor.white.withAlphaComponent(0.25).cgColor
            b.toolTip = "颜色：\(entry.name)"
            dots.append(b)
            stack.addArrangedSubview(b)
            NSLayoutConstraint.activate([
                b.widthAnchor.constraint(equalToConstant: 20),
                b.heightAnchor.constraint(equalToConstant: 20),
            ])
        }
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    /// 选中高亮：白描边加粗（展开瞬间与色值变化时由宿主回刷）
    func setSelected(_ index: Int) {
        for (i, d) in dots.enumerated() {
            let on = (i == index)
            d.layer?.borderWidth = on ? 2 : 1
            d.layer?.borderColor = NSColor.white.withAlphaComponent(on ? 0.95 : 0.25).cgColor
        }
    }

    @objc private func dotTapped(_ sender: NSButton) { selectColor(sender.tag) }


    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
}

extension GradientPillButton {
    /// 供悬停逻辑判断当前是否处于药丸可见态
    var pillVisible: Bool { isSelectedStyle || alwaysPill }
}

extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
