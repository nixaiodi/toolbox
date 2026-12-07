import AppKit

/// 工具栏固定尺寸（文件级常量）。粗细三点已移除（滚轮无级调节，用户裁定 2026-08-24）
/// 「光谱」主题（HTML 评审方案F，用户选定）：高度 50 → 54，给品牌光带留呼吸位。
let toolbarSize = NSSize(width: 513, height: 54)

/// 工具栏面板：选区确认后出现，优先吸附选区下缘外部（下方放不下翻上方，上下均放不下进区域内）。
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
    /// 三级吸附策略（2026-09 用户裁定，取代 2026-08-24 两级冻结）：① 恒在选区下方外部；
    /// ② 下方放不下 → 选区上方外部；③ 上下都放不下 → 选区内侧底部。
    /// 原则：区域外只要有空间就永远显示在区域外，只有区域外完全没空间才进区域内。
    /// 全屏截图时选区即整屏，上下均无空间，自然落入 ③ 内侧。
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
        if originY < sf.minY + 8 {                                  // ② 下方放不下 → 上方外部
            let aboveY = sel.maxY + margin
            if aboveY + size.height <= sf.maxY - 8 {
                originY = aboveY
                branch = "above"
            } else {                                                // ③ 上下都放不下 → 选区内侧底部
                originY = max(sf.minY + 8, sel.minY + margin)
                branch = "inside"
            }
        } else {
            branch = "below"
        }
        NSLog("[FSBAR] snapTo \(branch): sel=\(sel) size=\(size) screen=\(String(describing: sf)) -> x=\(originX) y=\(originY)")
        selectionGlobalRect = sel               // 记录选区：二级面板择优方位要用（内侧/上/下分支）
        setFrameOrigin(NSPoint(x: originX, y: originY))
    }

    /// 最近一次吸附的选区全局矩形（snapTo 落定；二级面板据此判断工具栏相对选区的方位）
    /// internal：ToolbarView.showOptions 经 barWindow as? ToolbarPanel 读取
    var selectionGlobalRect: CGRect = .zero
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
        var widthLive: (CGFloat) -> Void = { _ in }        // F4-12：滑条拖动中实时应用
        var widthCommit: () -> Void = {}                   // F4-12：滑条松手落撤销栈
        var setArrowLine: (Bool) -> Void = { _ in }        // F4-12：箭头⇄直线
        var setRectEllipse: (Bool) -> Void = { _ in }      // F4-12：方框⇄圆形
        var setMosaicRect: (Bool) -> Void = { _ in }       // F4-12：马赛克 方框⇄画笔
        var setEraserRect: (Bool) -> Void = { _ in }       // F4-12：橡皮擦 方框⇄画笔
        var undo: () -> Void = {}
        var redo: () -> Void = {}
        var pin: () -> Void = {}
        var download: () -> Void = {}                      // F4-12：原「存固定目录」升级为 NSSavePanel 自选位置
        var copy: () -> Void = {}
        var cancel: () -> Void = {}
    }

    var handlers = Handlers()

    private var toolButtons: [GradientPillButton] = []
    /// 二级选项子面板（F4-12）：挂在工具栏窗口下，随工具栏拖动；展开期限定监视器
    private var optionsPanel: ToolOptionsPanel?
    private var optionsContent: ToolOptionsContentView?
    private var optionsDismissMonitor: Any?
    private(set) var optionsTool: ToolKind?
    var isOptionsPanelShown: Bool { optionsPanel != nil }
    /// refresh 回刷的最新状态（面板展开瞬间与同步用）
    private var refreshState = ToolPanelState()
    private var tintBgLayer: CALayer?
    private var topBandLayer: CAGradientLayer?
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

        // —— 七个标注工具（单击 = 激活 + 展开二级选项面板，F4-12 决策#6）——
        let toolTips: [ToolKind: String] = [
            .arrow: "箭头：点击激活并展开面板（直线切换/颜色/大小）",
            .rectangle: "方框：点击激活并展开面板（圆形切换/颜色/粗细）",
            .text: "文字：点击选位置后直接打字，Enter 提交（面板可调颜色/字号）",
            .mosaic: "马赛克：点击激活并展开面板（方框遮盖/画笔涂抹）",
            .eraser: "橡皮擦：点击激活并展开面板（框选擦除/画笔擦除）",
            .counter: "序号：点击放置自动递增的数字（面板可调颜色/大小）",
            .callout: "注释：点击放置气泡标注 · 回车=换行(上下拉伸) · ⌘回车或点其他处=提交 · 空文本点框体=翻转方位",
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

        // —— 撤销 / 重做（F4-12 决策#2 重建：加底座保证任何状态肉眼可辨，
        //     旧版禁用态 35% 透明度在深空玻璃上等于隐形——李工从未见过该按钮）——
        undoButton = iconButton(symbol: "arrow.uturn.backward", fallbackTitle: "↩",
                                tip: "撤销 ⌘Z", size: 30)
        undoButton.action = #selector(undoTapped)
        styleBacked(undoButton)
        redoButton = iconButton(symbol: "arrow.uturn.forward", fallbackTitle: "↪",
                                tip: "重做 ⇧⌘Z", size: 30)
        redoButton.action = #selector(redoTapped)
        styleBacked(redoButton)

        stack.addArrangedSubview(divider())

        // —— 动作 ——
        let pinBtn = iconButton(symbol: "pin", fallbackTitle: "📌",
                                tip: "贴图：钉在屏幕原位置（双击 / ⌘W 关闭）", size: 30)
        pinBtn.action = #selector(pinTapped)
        stack.addArrangedSubview(pinBtn)

        let download = pillButton(symbol: "square.and.arrow.down", fallbackTitle: "存",
                                  tip: "下载：选择位置保存 PNG", size: 30)
        download.alwaysPill = true                               // 光谱签名：主行动作常驻渐变
        download.action = #selector(downloadTapped)
        stack.addArrangedSubview(download)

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
        tintBgLayer = tint
    }

    /// 品牌光带：顶部 2pt 蓝→青→紫静态渐变（光谱主题的视觉签名）
    private func bandLayer() {
        let band = CAGradientLayer()
        band.frame = CGRect(x: 16, y: bounds.height - 2, width: max(0, bounds.width - 32), height: 2)
        band.colors = Spectrum.band
        band.startPoint = CGPoint(x: 0, y: 0.5)
        band.endPoint = CGPoint(x: 1, y: 0.5)
        band.cornerRadius = 1
        layer?.addSublayer(band)
        topBandLayer = band
        // 控件栈随后 addSubview，自然位于光带之上
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        tintBgLayer?.frame = bounds
        topBandLayer?.frame = CGRect(x: 16, y: bounds.height - 2,
                                     width: max(0, bounds.width - 32), height: 2)
        CATransaction.commit()
    }

    // MARK: 颜色二级色板（F4-8）已由 F4-12 二级选项面板取代：见 showOptions/closeOptions。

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

    /// F4-12：底座样式（撤销/重做专用）——半透明白底 + 发丝描边，
    /// 禁用态仅图标置灰、底座常在，任何状态下肉眼可辨（决策#2）
    private func styleBacked(_ b: NSButton) {
        b.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.10).cgColor
        b.layer?.borderWidth = 1
        b.layer?.borderColor = NSColor.white.withAlphaComponent(0.10).cgColor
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
        let activeHighlight = entered && button.isEnabled
        switch hoverRoles[ObjectIdentifier(button)] {
        case .cancel:
            button.layer?.backgroundColor = activeHighlight
                ? NSColor(srgbRed: 1.00, green: 0.27, blue: 0.23, alpha: 0.25).cgColor
                : nil
            button.contentTintColor = activeHighlight
                ? NSColor(srgbRed: 1.00, green: 0.50, blue: 0.47, alpha: 1) : .white
        default:
            // 选中药丸自身已有强背景，移入不加底色；移出/失活一律清掉残留底色
            if let pill = button as? GradientPillButton, pill.pillVisible {
                button.layer?.backgroundColor = nil
                return
            }
            let backed = (button === undoButton || button === redoButton)   // F4-12：底座常在
            button.layer?.backgroundColor = activeHighlight
                ? NSColor.white.withAlphaComponent(0.18).cgColor
                : (backed ? NSColor.white.withAlphaComponent(0.10).cgColor : nil)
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
                 arrowLine: Bool = false, rectEllipse: Bool = false,
                 mosaicRect: Bool = false, eraserRect: Bool = false) {
        // 无工具态（tool=nil）时所有药丸熄灭：拖动选区移动、点元素编辑
        let idx = tool.flatMap { ToolKind.allCases.firstIndex(of: $0) }
        for (i, b) in toolButtons.enumerated() {
            b.isSelectedStyle = (idx != nil && i == idx) // 光谱渐变药丸 + 辉光
            if b.isSelectedStyle { b.layer?.backgroundColor = nil }
            if let k = ToolKind.allCases[safe: i], k == .mosaic || k == .eraser {
                let rect = (k == .mosaic) ? mosaicRect : eraserRect
                b.image = toolIcon(k, rect: rect)       // 四态图标随模式切换
            }
        }
        undoButton.isEnabled = canUndo
        redoButton.isEnabled = canRedo
        undoButton.alphaValue = canUndo ? 1 : 0.5       // F4-12：底座常在，禁用态仍可辨
        redoButton.alphaValue = canRedo ? 1 : 0.5
        if !canUndo { applyHover(false, button: undoButton) }
        if !canRedo { applyHover(false, button: redoButton) }

        // F4-12：二级选项面板开着 → 同步当前状态（滑条拖动中内部自行短路防打架）
        refreshState = ToolPanelState(colorIndex: colorIndex, width: strokeWidth,
                                      arrowLine: arrowLine, rectEllipse: rectEllipse,
                                      mosaicRect: mosaicRect, eraserRect: eraserRect)
        if optionsPanel != nil { optionsContent?.sync(state: refreshState) }
        // 2026-09：马赛克/橡皮擦滑条恒常驻后，面板内容不再随子模式变化，
        // 原「子模式变化 → 整面板重建」分支删除（sync 即可全覆盖，避免重建闪烁）。
    }

    // MARK: 二级选项面板（F4-12）

    /// 在对应工具钮旁展开选项面板（方位择优：背离截图区域的一侧优先，放不下翻另一侧，
    /// 两侧都放不下钳位兜底）；换工具 = 换内容重开
    func showOptions(for kind: ToolKind, state: ToolPanelState) {
        guard let barWindow = window else { return }
        closeOptions()                                   // 幂等：换内容重开
        optionsTool = kind
        refreshState = state
        let content = ToolOptionsContentView(kind: kind, state: state)
        content.selectColor = { [weak self] i in self?.handlers.selectColor(i) }
        content.widthLive = { [weak self] v in self?.handlers.widthLive(v) }
        content.widthCommit = { [weak self] in self?.handlers.widthCommit() }
        content.setArrowLine = { [weak self] b in self?.handlers.setArrowLine(b) }
        content.setRectEllipse = { [weak self] b in self?.handlers.setRectEllipse(b) }
        content.setMosaicRect = { [weak self] b in self?.handlers.setMosaicRect(b) }
        content.setEraserRect = { [weak self] b in self?.handlers.setEraserRect(b) }
        optionsContent = content

        let panel = ToolOptionsPanel(contentView: content)
        // 锚定对应工具钮（按钮序 = ToolKind.allCases 序，与 tag 映射一致）
        guard let btn = toolButtons.first(where: { ToolKind.allCases[safe: $0.tag] == kind }) else {
            optionsContent = nil
            return
        }
        let btnFrame = barWindow.convertToScreen(btn.convert(btn.bounds, to: nil))
        let origin = computeOptionsOrigin(btnFrame: btnFrame, panelSize: panel.frame.size, barWindow: barWindow)
        panel.setFrameOrigin(origin)
        barWindow.addChildWindow(panel, ordered: .above)
        panel.orderFrontRegardless()
        optionsPanel = panel
        installOptionsDismissMonitor()
    }

    /// 选区移动导致工具栏在选区上下方翻转时，同步重算二级选项面板方位
    func repositionOptionsIfNeeded() {
        guard let panel = optionsPanel, let barWindow = window, let kind = optionsTool,
              let btn = toolButtons.first(where: { ToolKind.allCases[safe: $0.tag] == kind }) else { return }
        let btnFrame = barWindow.convertToScreen(btn.convert(btn.bounds, to: nil))
        panel.setFrameOrigin(computeOptionsOrigin(btnFrame: btnFrame, panelSize: panel.frame.size, barWindow: barWindow))
    }

    private func computeOptionsOrigin(btnFrame: NSRect, panelSize size: NSSize, barWindow: NSWindow) -> NSPoint {
        let screen = NSScreen.screens.first { $0.frame.intersects(btnFrame) }
            ?? barWindow.screen ?? NSScreen.main
        let sf = screen?.frame ?? btnFrame
        let belowY = btnFrame.minY - 6 - size.height
        let aboveY = btnFrame.maxY + 6
        let fits: (CGFloat) -> Bool = { $0 >= sf.minY + 8 && $0 + size.height <= sf.maxY - 8 }
        let sel = (barWindow as? ToolbarPanel)?.selectionGlobalRect ?? .zero
        let barFrame = barWindow.frame
        let preferAbove: Bool
        if sel == .zero {
            preferAbove = false
        } else if barFrame.minY >= sel.maxY - 1 {
            preferAbove = true
        } else if barFrame.maxY <= sel.minY + 1 {
            preferAbove = false
        } else {
            preferAbove = false
        }
        var origin = NSPoint(x: btnFrame.midX - size.width / 2,
                             y: preferAbove ? aboveY : belowY)
        if !fits(origin.y) {
            let flipped = preferAbove ? belowY : aboveY
            if fits(flipped) {
                origin.y = flipped
            } else {
                origin.y = max(sf.minY + 8, min(origin.y, sf.maxY - size.height - 8))
            }
        }
        origin.x = max(sf.minX + 8, min(origin.x, sf.maxX - size.width - 8))
        return origin
    }

    /// 收起面板；拖动滑条中被收起时先落撤销栈（幂等）
    func closeOptions() {
        guard let panel = optionsPanel else { return }
        optionsPanel = nil                        // 先摘状态：监视器/重入均据此短路
        handlers.widthCommit()
        optionsContent = nil
        optionsTool = nil
        if let m = optionsDismissMonitor { NSEvent.removeMonitor(m) }
        optionsDismissMonitor = nil
        panel.parent?.removeChildWindow(panel)
        panel.close()
    }

    /// 展开期点击监视器：点在面板内放行；点工具栏任意处先收面板（钮动作照常，
    /// 切换工具会经 onToolActivated 重开新面板——交互无缝）；其余外部点击收起且事件继续。
    /// 生命周期严格有界：show 装 / close 拆 / teardown 兜底拆——非常驻（能耗红线①）。
    private func installOptionsDismissMonitor() {
        guard optionsDismissMonitor == nil else { return }
        optionsDismissMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            guard let self, self.optionsPanel != nil else { return event }
            if event.window === self.optionsPanel { return event }
            // 点击工具栏或点击画布任意区域（含点选序号、点选已有标注或空白）均收起面板，不遮挡操作
            self.closeOptions()
            return event
        }
    }

    // MARK: 事件

    override public func mouseDown(with event: NSEvent) {
        window?.performDrag(with: event)   // 空白处拖动工具栏
    }

    @objc private func toolTapped(_ sender: NSButton) {
        if let kind = ToolKind.allCases[safe: sender.tag] { handlers.selectTool(kind) }
    }
    @objc private func undoTapped()      { handlers.undo() }
    @objc private func redoTapped()      { handlers.redo() }
    @objc private func pinTapped()       { handlers.pin() }
    @objc private func downloadTapped()  { handlers.download() }
    @objc private func copyTapped()      { handlers.copy() }
    @objc private func cancelTapped()    { handlers.cancel() }
}

/// 颜色二级色板面板/内容（F4-8）已由 F4-12 ToolOptionsPanel（ToolOptionsPanel.swift）取代并删除：
/// 颜色下沉到各工具的二级选项面板，全局色钮同步移除（2026-08-26 决策#4）。

extension GradientPillButton {
    /// 供悬停逻辑判断当前是否处于药丸可见态
    var pillVisible: Bool { isSelectedStyle || alwaysPill }
}

extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
