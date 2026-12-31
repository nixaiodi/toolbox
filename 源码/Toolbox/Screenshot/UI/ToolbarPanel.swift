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
        if originY < sf.minY + 8 {                                  // ② 下方放不下 → 上方外部
            let aboveY = sel.maxY + margin
            if aboveY + size.height <= sf.maxY - 8 {
                originY = aboveY
            } else {                                                // ③ 上下都放不下 → 选区内侧底部
                originY = max(sf.minY + 8, sel.minY + margin)
            }
        }
        selectionGlobalRect = sel               // 记录选区：二级面板择优方位要用（内侧/上/下分支）
        setFrameOrigin(NSPoint(x: originX, y: originY))
    }

    /// 最近一次吸附的选区全局矩形（snapTo 落定；二级面板据此判断工具栏相对选区的方位）
    /// internal：ToolbarView.showOptions 经 barWindow as? ToolbarPanel 读取
    var selectionGlobalRect: CGRect = .zero
}

// MARK: - 统一苹果液态玻璃强调色板（对齐 ToolboxGlassTheme）

private enum Spectrum {
    static var blue: NSColor { ToolboxGlassTheme.accentBlue }
    static let band: [CGColor] = [
        ToolboxGlassTheme.accentBlue.withAlphaComponent(0.55).cgColor,
        ToolboxGlassTheme.accentBlue.withAlphaComponent(0.22).cgColor,
    ]
}

/// 渐变药丸按钮（支持物理按压微弹）：常驻保存键为克制苹果蓝 tinted 玻璃胶囊，工具按钮由滑动透镜承载选中态。
final class GradientPillButton: NSButton {

    /// 工具类按钮由滑动透镜指示；下载/保存键为常驻胶囊
    var isSelectedStyle = false { didSet { syncAppearance(); needsDisplay = true } }
    var alwaysPill = false { didSet { syncAppearance(); needsDisplay = true } }

    private var pillOn: Bool { alwaysPill }

    override func draw(_ dirtyRect: NSRect) {
        if pillOn {
            let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5),
                                    xRadius: 10, yRadius: 10)
            NSGradient(starting: Spectrum.blue, ending: Spectrum.blue.withAlphaComponent(0.84))?
                .draw(in: path, angle: -45)
            NSColor.white.withAlphaComponent(0.28).setStroke()
            path.lineWidth = 0.75
            path.stroke()
        }
        super.draw(dirtyRect)
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { super.mouseDown(with: event); return }
        LiquidMotion.animatePress(layer: layer, size: bounds.size, pressed: true)
        super.mouseDown(with: event)
        LiquidMotion.animatePress(layer: layer, size: bounds.size, pressed: false)
    }

    private func syncAppearance() {
        contentTintColor = (pillOn || isSelectedStyle) ? .white : ToolboxGlassTheme.labelPrimary
        guard wantsLayer, let l = layer else { return }
        l.shadowColor = Spectrum.blue.cgColor
        l.shadowOpacity = pillOn ? 0.18 : 0
        l.shadowRadius = pillOn ? 4 : 0
        l.shadowOffset = .zero
    }
}

/// 具备物理按压回弹手感的普通图标按钮（撤销/重做/贴图/复制/取消）
private final class SpringIconButton: NSButton {
    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { super.mouseDown(with: event); return }
        LiquidMotion.animatePress(layer: layer, size: bounds.size, pressed: true)
        super.mouseDown(with: event)
        LiquidMotion.animatePress(layer: layer, size: bounds.size, pressed: false)
    }
}

/// 滑动液态透镜：工具切换时在图标间以过冲弹簧轨迹平滑过渡
private final class LiquidLensView: NSView {
    private let grad = CAGradientLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false
        layer?.shadowColor = Spectrum.blue.cgColor
        layer?.shadowOpacity = 0.20
        layer?.shadowRadius = 4
        layer?.shadowOffset = .zero

        grad.frame = bounds
        grad.colors = [
            Spectrum.blue.cgColor,
            Spectrum.blue.withAlphaComponent(0.84).cgColor,
        ]
        grad.startPoint = CGPoint(x: 0, y: 1)
        grad.endPoint = CGPoint(x: 1, y: 0)
        grad.cornerRadius = 10
        grad.borderWidth = 0.75
        grad.borderColor = NSColor.white.withAlphaComponent(0.32).cgColor
        grad.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        layer?.addSublayer(grad)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        grad.frame = bounds
        CATransaction.commit()
    }
}

/// 玻璃边缘鼠标跟随微光层（纯事件驱动，悬停内移动才更新，零点击拦截）
private final class RimGlareView: NSView {
    private let glare = CAGradientLayer()
    private let borderMask = CAShapeLayer()
    private let cornerRadius: CGFloat

    init(frame: NSRect, cornerRadius: CGFloat) {
        self.cornerRadius = cornerRadius
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true

        glare.colors = [
            NSColor.white.withAlphaComponent(0.05).cgColor,
            Spectrum.blue.withAlphaComponent(0.28).cgColor,
            NSColor.white.withAlphaComponent(0.45).cgColor,
            Spectrum.blue.withAlphaComponent(0.24).cgColor,
            NSColor.white.withAlphaComponent(0.05).cgColor,
        ]
        glare.startPoint = CGPoint(x: 0, y: 0.5)
        glare.endPoint = CGPoint(x: 1, y: 0.5)
        glare.opacity = 0

        borderMask.fillColor = nil
        borderMask.strokeColor = NSColor.white.cgColor
        borderMask.lineWidth = 1.2
        glare.mask = borderMask
        layer?.addSublayer(glare)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        glare.frame = bounds
        borderMask.frame = bounds
        let inset = bounds.insetBy(dx: 0.6, dy: 0.6)
        borderMask.path = CGPath(roundedRect: inset,
                                 cornerWidth: cornerRadius,
                                 cornerHeight: cornerRadius,
                                 transform: nil)
        CATransaction.commit()
    }

    func update(pointerXRatio: CGFloat, visible: Bool) {
        let r = max(0.05, min(0.95, pointerXRatio))
        CATransaction.begin()
        CATransaction.setAnimationDuration(visible ? 0.08 : 0.24)
        glare.opacity = visible ? 1.0 : 0.0
        if visible {
            let span: CGFloat = 0.22
            glare.locations = [
                NSNumber(value: Double(max(0, r - span * 1.4))),
                NSNumber(value: Double(max(0, r - span * 0.6))),
                NSNumber(value: Double(r)),
                NSNumber(value: Double(min(1, r + span * 0.6))),
                NSNumber(value: Double(min(1, r + span * 1.4))),
            ]
        }
        CATransaction.commit()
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
        var setMosaicStyle: (MosaicStyle) -> Void = { _ in }   // 马赛克样式（像素格/毛玻璃/晶格体）
        var setEraserRect: (Bool) -> Void = { _ in }       // F4-12：橡皮擦 方框⇄画笔
        var undo: () -> Void = {}
        var redo: () -> Void = {}
        var ocr: () -> Void = {}
        var translate: () -> Void = {}
        var longScreenshot: () -> Void = {}
        var recordRegion: () -> Void = {}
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
    private var contentHost: NSView!
    private var backdropResult: GlassBackdrop.Result!
    private let mainStack = NSStackView()
    private let lensView = LiquidLensView(frame: .zero)
    private var glareView: RimGlareView?
    private var hasActiveLens = false
    private var selectedToolIndex: Int?
    private var topBandLayer: CAGradientLayer?
    private var undoButton: NSButton!
    private var redoButton: NSButton!
    private var ocrButton: GradientPillButton!
    private var translateButton: GradientPillButton!
    private var longScreenshotButton: NSButton!
    private var recordRegionButton: NSButton!

    // —— 光谱主题资产 ——
    private enum HoverRole { case normal, cancel }
    private var hoverRoles: [ObjectIdentifier: HoverRole] = [:]

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false

        // 液态玻璃底座：全明暗自适应原生玻璃底座（macOS 27+ 启用交互光泽）
        let cornerR: CGFloat = 16
        let res = GlassBackdrop.install(in: self, cornerRadius: cornerR, tintColor: .clear)
        backdropResult = res
        contentHost = res.contentHost

        // 滑动液态透镜放于控件栈下方
        lensView.alphaValue = 0
        lensView.isHidden = true
        contentHost.addSubview(lensView)
        bandLayer(in: contentHost, inset: res.usesNativeLiquidGlass ? 22 : 16)

        mainStack.orientation = .horizontal
        mainStack.spacing = 7
        mainStack.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        mainStack.translatesAutoresizingMaskIntoConstraints = false
        contentHost.addSubview(mainStack)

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
            mainStack.addArrangedSubview(b)
        }

        mainStack.addArrangedSubview(divider())

        undoButton = iconButton(symbol: "arrow.uturn.backward", fallbackTitle: "↩",
                                tip: "撤销 ⌘Z", size: 32)
        undoButton.action = #selector(undoTapped)
        styleBacked(undoButton)
        redoButton = iconButton(symbol: "arrow.uturn.forward", fallbackTitle: "↪",
                                tip: "重做 ⇧⌘Z", size: 32)
        redoButton.action = #selector(redoTapped)
        styleBacked(redoButton)

        // —— 动作 ——
        let ocrBtn = pillButton(symbol: "text.viewfinder", fallbackTitle: "文",
                                tip: "OCR 识别文字（中/英，原位对照划选复制）", size: 32)
        ocrBtn.action = #selector(ocrTapped)
        ocrButton = ocrBtn
        mainStack.addArrangedSubview(ocrBtn)

        let translateBtn = pillButton(symbol: "translate",
                                      fallbackImage: ToolbarIcons.translateIcon(),
                                      fallbackTitle: "译",
                                      tip: "英译中翻译（离线原位中文覆盖）", size: 32)
        translateBtn.action = #selector(translateTapped)
        registerHover(translateBtn, role: .normal)
        translateButton = translateBtn
        mainStack.addArrangedSubview(translateBtn)

        let longBtn = iconButton(symbol: "scroll",
                                 fallbackTitle: "长",
                                 tip: "长截图：手动向下滚动自动拼接，完成后可标注/保存/复制",
                                 size: 32)
        if NSImage(systemSymbolName: "scroll", accessibilityDescription: "长截图") == nil {
            longBtn.image = ToolbarIcons.longScreenshotIcon()
        }
        longBtn.contentTintColor = ToolboxGlassTheme.labelPrimary
        longBtn.action = #selector(longScreenshotTapped)
        longScreenshotButton = longBtn
        mainStack.addArrangedSubview(longBtn)

        let recordBtn = iconButton(symbol: "record.circle",
                                   fallbackTitle: "录",
                                   tip: "录屏：直接录制当前选区（H.265 / 60fps）",
                                   size: 32)
        recordBtn.contentTintColor = ToolboxGlassTheme.dangerRed
        recordBtn.action = #selector(recordRegionTapped)
        recordRegionButton = recordBtn
        mainStack.addArrangedSubview(recordBtn)

        let pinBtn = iconButton(symbol: "pin", fallbackTitle: "📌",
                                tip: "贴图：钉在屏幕原位置（双击 / ⌘W 关闭）", size: 32)
        pinBtn.action = #selector(pinTapped)
        mainStack.addArrangedSubview(pinBtn)

        let download = pillButton(symbol: "square.and.arrow.down", fallbackTitle: "存",
                                  tip: "下载：选择位置保存 PNG", size: 32)
        download.alwaysPill = true                               // 光谱签名：主行动作常驻渐变
        download.action = #selector(downloadTapped)
        mainStack.addArrangedSubview(download)

        let copy = iconButton(symbol: "doc.on.doc", fallbackTitle: "⧉",
                              tip: "复制到剪贴板 Enter", size: 32)
        copy.action = #selector(copyTapped)
        mainStack.addArrangedSubview(copy)

        let cancel = iconButton(symbol: "xmark.circle", fallbackTitle: "✕",
                                tip: "取消 Esc", size: 32)
        cancel.action = #selector(cancelTapped)
        registerHover(cancel, role: .cancel)                     // 悬停红色警示（光谱细节）
        mainStack.addArrangedSubview(cancel)

        NSLayoutConstraint.activate([
            mainStack.topAnchor.constraint(equalTo: contentHost.topAnchor),
            mainStack.bottomAnchor.constraint(equalTo: contentHost.bottomAnchor),
            mainStack.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor),
            mainStack.trailingAnchor.constraint(lessThanOrEqualTo: contentHost.trailingAnchor),
        ])

        // 玻璃边缘鼠标跟随微光（完全穿透点击，macOS 14/15 回退同样圆角）
        let glare = RimGlareView(frame: bounds, cornerRadius: cornerR)
        glare.autoresizingMask = [.width, .height]
        contentHost.addSubview(glare)
        glareView = glare

        // 自身级跟踪区：仅鼠标位于工具栏内部移动时触发微光位置更新
        addTrackingArea(NSTrackingArea(rect: .zero,
                                       options: [.activeAlways, .mouseEnteredAndExited, .mouseMoved, .inVisibleRect],
                                       owner: self, userInfo: ["glare": true]))
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override var fittingSize: NSSize {
        let s = mainStack.fittingSize
        return NSSize(width: max(460, s.width), height: toolbarSize.height)
    }

    // MARK: 光谱装饰层（静态布局）

    /// 品牌光带：顶部 2pt 蓝→青→紫静态渐变（光谱主题的视觉签名）
    private func bandLayer(in host: NSView, inset: CGFloat) {
        let band = CAGradientLayer()
        band.frame = CGRect(x: inset, y: bounds.height - 2,
                            width: max(0, bounds.width - inset * 2), height: 2)
        band.colors = Spectrum.band
        band.startPoint = CGPoint(x: 0, y: 0.5)
        band.endPoint = CGPoint(x: 1, y: 0.5)
        band.cornerRadius = 1
        band.opacity = 0.85
        host.layer?.addSublayer(band)
        topBandLayer = band
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let inset: CGFloat = backdropResult.usesNativeLiquidGlass ? 22 : 16
        topBandLayer?.frame = CGRect(x: inset, y: bounds.height - 2,
                                     width: max(0, bounds.width - inset * 2), height: 2)
        CATransaction.commit()
        syncLensPosition(index: selectedToolIndex, animated: false)
    }

    // MARK: 控件工厂

    private func iconButton(symbol: String, fallbackTitle: String, tip: String, size: CGFloat) -> NSButton {
        let b = SpringIconButton(title: "", target: self, action: nil)
        if let base = NSImage(systemSymbolName: symbol, accessibilityDescription: tip) {
            let img = base.withSymbolConfiguration(ToolbarIcons.symbolConfig) ?? base
            img.isTemplate = true
            b.image = img
            b.contentTintColor = ToolboxGlassTheme.labelPrimary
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
        image.isTemplate = true
        b.image = image
        b.imagePosition = .imageOnly
        b.contentTintColor = ToolboxGlassTheme.labelPrimary
        styleSelectable(b, size: 32)
        b.toolTip = tip
        return b
    }

    private func pillButton(symbol: String, fallbackImage: NSImage? = nil, fallbackTitle: String, tip: String, size: CGFloat) -> GradientPillButton {
        let b = GradientPillButton(title: "", target: self, action: nil)
        if let base = NSImage(systemSymbolName: symbol, accessibilityDescription: tip) {
            let img = base.withSymbolConfiguration(ToolbarIcons.symbolConfig) ?? base
            img.isTemplate = true
            b.image = img
            b.contentTintColor = ToolboxGlassTheme.labelPrimary
        } else if let fallbackImage {
            fallbackImage.isTemplate = true
            b.image = fallbackImage
            b.contentTintColor = ToolboxGlassTheme.labelPrimary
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
        b.layer?.backgroundColor = ToolboxGlassTheme.plainWellFill.cgColor
        b.layer?.borderWidth = 1
        b.layer?.borderColor = ToolboxGlassTheme.subtleDivider.cgColor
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
                ? ToolboxGlassTheme.dangerRed.withAlphaComponent(0.20).cgColor
                : nil
            button.contentTintColor = activeHighlight
                ? ToolboxGlassTheme.dangerRed : ToolboxGlassTheme.labelPrimary
        default:
            // 选中药丸自身已有强背景，移入不加底色；移出/失活一律清掉残留底色
            if let pill = button as? GradientPillButton, pill.pillVisible {
                button.layer?.backgroundColor = nil
                return
            }
            let backed = (button === undoButton || button === redoButton)   // F4-12：底座常在
            button.layer?.backgroundColor = activeHighlight
                ? ToolboxGlassTheme.labelPrimary.withAlphaComponent(0.12).cgColor
                : (backed ? ToolboxGlassTheme.plainWellFill.cgColor : nil)
        }
    }

    override public func mouseEntered(with event: NSEvent) {
        if event.trackingArea?.userInfo?["glare"] != nil {
            let p = convert(event.locationInWindow, from: nil)
            glareView?.update(pointerXRatio: p.x / max(1, bounds.width), visible: true)
            return
        }
        guard let b = event.trackingArea?.userInfo?["btn"] as? NSButton else { return }
        applyHover(true, button: b)
    }

    override public func mouseMoved(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if bounds.contains(p) {
            glareView?.update(pointerXRatio: p.x / max(1, bounds.width), visible: true)
        }
    }

    override public func mouseExited(with event: NSEvent) {
        if event.trackingArea?.userInfo?["glare"] != nil {
            glareView?.update(pointerXRatio: 0.5, visible: false)
            return
        }
        guard let b = event.trackingArea?.userInfo?["btn"] as? NSButton else { return }
        applyHover(false, button: b)
    }

    // MARK: 状态回刷

    func refresh(tool: ToolKind?, colorIndex: Int, strokeWidth: CGFloat,
                 canUndo: Bool, canRedo: Bool,
                 arrowLine: Bool = false, rectEllipse: Bool = false,
                 mosaicRect: Bool = false, mosaicStyle: MosaicStyle = .pixel,
                 eraserRect: Bool = false,
                 isOCRMode: Bool = false,
                 isTranslateMode: Bool = false,
                 showLongScreenshot: Bool = true) {
        // 无工具态（tool=nil）时所有药丸熄灭：拖动选区移动、点元素编辑
        let idx = tool.flatMap { ToolKind.allCases.firstIndex(of: $0) }
        let idxChanged = (idx != selectedToolIndex)
        selectedToolIndex = idx
        for (i, b) in toolButtons.enumerated() {
            b.isSelectedStyle = (idx != nil && i == idx)
            if b.isSelectedStyle { b.layer?.backgroundColor = nil }
            if let k = ToolKind.allCases[safe: i], k == .mosaic || k == .eraser {
                let rect = (k == .mosaic) ? mosaicRect : eraserRect
                b.image = toolIcon(k, rect: rect)       // 四态图标随模式切换
            }
        }
        syncLensPosition(index: idx, animated: idxChanged)
        undoButton.isEnabled = canUndo
        redoButton.isEnabled = canRedo
        undoButton.alphaValue = canUndo ? 1 : 0.5       // F4-12：底座常在，禁用态仍可辨
        redoButton.alphaValue = canRedo ? 1 : 0.5
        if !canUndo { applyHover(false, button: undoButton) }
        if !canRedo { applyHover(false, button: redoButton) }
        ocrButton.alwaysPill = isOCRMode
        if isOCRMode { ocrButton.layer?.backgroundColor = nil }
        translateButton.alwaysPill = isTranslateMode
        if isTranslateMode { translateButton.layer?.backgroundColor = nil }
        longScreenshotButton?.isHidden = !showLongScreenshot
        recordRegionButton?.isHidden = !showLongScreenshot

        // F4-12：二级选项面板开着 → 同步当前状态（滑条拖动中内部自行短路防打架）
        refreshState = ToolPanelState(colorIndex: colorIndex, width: strokeWidth,
                                      arrowLine: arrowLine, rectEllipse: rectEllipse,
                                      mosaicRect: mosaicRect, mosaicStyle: mosaicStyle,
                                      eraserRect: eraserRect)
        if optionsPanel != nil { optionsContent?.sync(state: refreshState) }
    }

    /// 液态透镜弹性追踪选中工具（切换工具时过冲滑行，首次激活弹现，取消时缩隐）
    private func syncLensPosition(index: Int?, animated: Bool) {
        guard let idx = index, let btn = toolButtons[safe: idx], btn.bounds.width > 0 else {
            guard hasActiveLens else { return }
            hasActiveLens = false
            if animated {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.16
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    lensView.animator().alphaValue = 0
                } completionHandler: { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, !self.hasActiveLens else { return }
                        self.lensView.isHidden = true
                    }
                }
            } else {
                lensView.alphaValue = 0
                lensView.isHidden = true
            }
            return
        }
        let target = btn.convert(btn.bounds, to: contentHost)
        guard target.width > 0, target.height > 0 else { return }
        let wasVisible = hasActiveLens
        hasActiveLens = true
        lensView.isHidden = false
        if !animated || !wasVisible {
            lensView.frame = target
            if animated && !wasVisible {
                lensView.alphaValue = 0
                lensView.layer?.sublayerTransform = LiquidMotion.centeredScaleTransform(size: target.size, scale: 0.78)
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.22
                    ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.28, 0.36, 1)
                    lensView.animator().alphaValue = 1
                }
                let spring = CASpringAnimation(keyPath: "sublayerTransform")
                spring.fromValue = lensView.layer?.sublayerTransform
                spring.toValue = CATransform3DIdentity
                spring.mass = 0.9
                spring.stiffness = 380
                spring.damping = 24
                spring.duration = spring.settlingDuration
                lensView.layer?.add(spring, forKey: "lensPop")
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                lensView.layer?.sublayerTransform = CATransform3DIdentity
                CATransaction.commit()
            } else {
                lensView.alphaValue = 1
            }
            return
        }
        guard lensView.frame != target else { return }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.30
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.24, 0.36, 1)
            lensView.animator().alphaValue = 1
            lensView.animator().frame = target
        }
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
        content.setMosaicStyle = { [weak self] s in self?.handlers.setMosaicStyle(s) }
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
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        content.layer?.sublayerTransform = LiquidMotion.centeredScaleTransform(size: panel.frame.size, scale: 0.94)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.20
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.25, 0.36, 1)
            panel.animator().alphaValue = 1
        }
        let spring = CASpringAnimation(keyPath: "sublayerTransform")
        spring.fromValue = content.layer?.sublayerTransform
        spring.toValue = CATransform3DIdentity
        spring.mass = 0.85
        spring.stiffness = 380
        spring.damping = 24
        spring.duration = spring.settlingDuration
        content.layer?.add(spring, forKey: "panelPop")
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        content.layer?.sublayerTransform = CATransform3DIdentity
        CATransaction.commit()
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
    @objc private func ocrTapped()       { handlers.ocr() }
    @objc private func translateTapped() { handlers.translate() }
    @objc private func longScreenshotTapped() { handlers.longScreenshot() }
    @objc private func recordRegionTapped()   { handlers.recordRegion() }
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
