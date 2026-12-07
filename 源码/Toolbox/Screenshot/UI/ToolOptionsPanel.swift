import AppKit

// MARK: - F4-12 二级选项面板（泛化自 F4-8 色板子面板模式）
// 纪律红线（F4-8b 教训，docs/decisions/2026-08-26-NSPopover-transient吞色板点击改子面板.md）：
// 禁用 NSPopover；一律自建无边框子面板（nonactivating + addChildWindow 随工具栏拖动）。
// 展开期限定本地监视器：show 装 / close 拆 / teardown 兜底拆——非常驻（能耗红线①）。

/// 面板状态快照（ToolbarView.refresh 从 SelectionView 取值后回刷同步）
struct ToolPanelState {
    var colorIndex: Int = 0
    var width: CGFloat = 4
    var arrowLine: Bool = false
    var rectEllipse: Bool = false
    var mosaicRect: Bool = true
    var mosaicStyle: MosaicStyle = .pixel
    var eraserRect: Bool = true
}

/// 无铬边框子面板：层级 screenSaver+2（工具栏 +1 之上），挂工具栏窗口下随拖动
final class ToolOptionsPanel: NSPanel {

    init(contentView: NSView) {
        let fit = contentView.fittingSize
        super.init(
            contentRect: NSRect(origin: .zero,
                                size: fit.width > 0 ? fit : NSSize(width: 208, height: 120)),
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

    override var canBecomeKey: Bool { false }
}

/// 面板内容：按工具装配行——形状段 / 颜色行 / 大小滑条行（方案 §4.2 逐工具矩阵）
final class ToolOptionsContentView: NSView {

    // 回调（ToolbarView 转发 Handlers → SelectionView）
    var selectColor: (Int) -> Void = { _ in }
    var widthLive: (CGFloat) -> Void = { _ in }
    var widthCommit: () -> Void = {}
    var setArrowLine: (Bool) -> Void = { _ in }
    var setRectEllipse: (Bool) -> Void = { _ in }
    var setMosaicRect: (Bool) -> Void = { _ in }
    var setMosaicStyle: (MosaicStyle) -> Void = { _ in }
    var setEraserRect: (Bool) -> Void = { _ in }

    private let kind: ToolKind
    private var colorRow: ColorDotsRow?
    private var sliderRow: SliderRow?
    private var shapeRow: ShapeSegmentRow?
    private var styleRow: MosaicStyleRow?
    private let contentStack = NSStackView()

    init(kind: ToolKind, state: ToolPanelState) {
        self.kind = kind
        super.init(frame: .zero)
        wantsLayer = true
        // macOS 26+ 原生液态玻璃底座（圆角 14）；14–15 自动回退直角深空玻璃
        let tint = NSColor(srgbRed: 0.086, green: 0.086, blue: 0.114, alpha: 0.62)
        let backdrop = GlassBackdrop.install(in: self, cornerRadius: 14, tintColor: tint)
        let host = backdrop.contentHost

        contentStack.orientation = .vertical
        contentStack.alignment = .leading
        contentStack.spacing = 8
        contentStack.edgeInsets = NSEdgeInsets(top: 10, left: 10, bottom: 10, right: 10)
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(contentStack)

        switch kind {
        case .arrow:
            // 2026-09 用户规格：模式切换 + 大小滑条合并一行，压缩面板高度（3 行 → 2 行）
            let row = ShapeSegmentRow(
                options: [(ToolbarIcons.arrowIcon(), "箭头：拖拽绘制指向箭头"),
                          (ToolbarIcons.lineIcon(), "直线：拖拽绘制（⇧ 锁水平/垂直）")],
                tips: nil)
            row.setSelected(state.arrowLine ? 1 : 0)
            row.onSelect = { [weak self] i in self?.setArrowLine(i == 1) }
            shapeRow = row
            contentStack.addArrangedSubview(combinedShapeSliderRow(shape: row, state: state))
            addColors(to: contentStack, state: state)
        case .rectangle:
            let row = ShapeSegmentRow(
                options: [(ToolbarIcons.rectIcon(), "方框：拖拽框选标注"),
                          (ToolbarIcons.ellipseIcon(), "圆形：拖拽绘制（⇧ 正圆）")],
                tips: nil)
            row.setSelected(state.rectEllipse ? 1 : 0)
            row.onSelect = { [weak self] i in self?.setRectEllipse(i == 1) }
            shapeRow = row
            contentStack.addArrangedSubview(combinedShapeSliderRow(shape: row, state: state))
            addColors(to: contentStack, state: state)
        case .text, .counter, .callout:
            addColorAndSlider(to: contentStack, state: state)
        case .mosaic:
            // 2026-09 用户规格：大小滑条恒常驻（不再要求切到画笔模式才能调），
            // 与模式切换合并一行；滑条对框选态即边框粗细，语义连续
            let row = ShapeSegmentRow(
                options: [(toolIcon(.mosaic, rect: true), "方框遮盖：拖拽框选打码区域"),
                          (toolIcon(.mosaic, rect: false), "画笔涂抹：涂抹打码")],
                tips: nil, optionSize: 34)
            row.setSelected(state.mosaicRect ? 0 : 1)
            row.onSelect = { [weak self] i in self?.setMosaicRect(i == 0) }
            shapeRow = row
            contentStack.addArrangedSubview(combinedShapeSliderRow(shape: row, state: state))
            let styles = MosaicStyleRow()
            styles.setSelected(state.mosaicStyle)
            styles.onSelect = { [weak self] s in self?.setMosaicStyle(s) }
            styleRow = styles
            contentStack.addArrangedSubview(styles)
        case .eraser:
            let row = ShapeSegmentRow(
                options: [(toolIcon(.eraser, rect: true), "框选擦除：拖拽框选还原原图"),
                          (toolIcon(.eraser, rect: false), "画笔擦除：涂抹还原原图")],
                tips: nil, optionSize: 34)
            row.setSelected(state.eraserRect ? 0 : 1)
            row.onSelect = { [weak self] i in self?.setEraserRect(i == 0) }
            shapeRow = row
            contentStack.addArrangedSubview(combinedShapeSliderRow(shape: row, state: state))
        }

        NSLayoutConstraint.activate([
            contentStack.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            contentStack.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            contentStack.topAnchor.constraint(equalTo: host.topAnchor),
            contentStack.bottomAnchor.constraint(equalTo: host.bottomAnchor),
        ])
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override var fittingSize: NSSize { contentStack.fittingSize }

    private func addColorAndSlider(to stack: NSStackView, state: ToolPanelState) {
        addColors(to: stack, state: state)
        addSlider(to: stack, state: state)
    }

    private func addColors(to stack: NSStackView, state: ToolPanelState) {
        let colors = ColorDotsRow()
        colors.setSelected(state.colorIndex)
        colors.selectColor = { [weak self] i in self?.selectColor(i) }
        colorRow = colors
        stack.addArrangedSubview(colors)
    }

    /// 模式段选 + 大小滑条同行（2026-09 用户规格：压缩二级面板高度；
    /// 马赛克/橡皮擦滑条恒常驻——框选态调边框粗细，画笔态调涂抹粗细，语义连续）
    private func combinedShapeSliderRow(shape: NSView, state: ToolPanelState) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.spacing = 10
        row.alignment = .centerY
        row.translatesAutoresizingMaskIntoConstraints = false
        let slider = SliderRow(value: state.width, showsCaption: false, contentWidth: 90)
        slider.onLive = { [weak self] v in self?.widthLive(v) }
        slider.onCommit = { [weak self] in self?.widthCommit() }
        sliderRow = slider
        row.addArrangedSubview(shape)
        row.addArrangedSubview(slider)
        return row
    }

    /// 纯大小滑条行（马赛克/橡皮擦画笔专用：不吃颜色，只调粗细）
    private func addSlider(to stack: NSStackView, state: ToolPanelState) {
        let slider = SliderRow(value: state.width)
        slider.onLive = { [weak self] v in self?.widthLive(v) }
        slider.onCommit = { [weak self] in self?.widthCommit() }
        sliderRow = slider
        stack.addArrangedSubview(slider)
    }

    /// refresh 回刷同步（滑条拖动中不回写数值，防打架）
    func sync(state: ToolPanelState) {
        colorRow?.setSelected(state.colorIndex)
        sliderRow?.setValue(state.width)
        switch kind {
        case .arrow:     shapeRow?.setSelected(state.arrowLine ? 1 : 0)
        case .rectangle: shapeRow?.setSelected(state.rectEllipse ? 1 : 0)
        case .mosaic:
            shapeRow?.setSelected(state.mosaicRect ? 0 : 1)   // 滑条恒常驻，只切模式
            styleRow?.setSelected(state.mosaicStyle)
        case .eraser:
            shapeRow?.setSelected(state.eraserRect ? 0 : 1)
        default: break
        }
    }
}

// MARK: - 行组件

/// 物理回弹按钮（二级面板色点与形态段共用）
private final class SpringOptionButton: NSButton {
    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { super.mouseDown(with: event); return }
        LiquidMotion.animatePress(layer: layer, size: bounds.size, pressed: true)
        super.mouseDown(with: event)
        LiquidMotion.animatePress(layer: layer, size: bounds.size, pressed: false)
    }
}

/// 六色行（样式与 F4-8 色板一致：20pt 圆点 + 选中白描边加粗 + 物理回弹）
final class ColorDotsRow: NSView {

    var selectColor: (Int) -> Void = { _ in }
    private var dots: [NSButton] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        for (i, entry) in Palette.colors.enumerated() {
            let b = SpringOptionButton(title: "", target: self, action: #selector(dotTapped(_:)))
            b.tag = i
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

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func setSelected(_ index: Int) {
        for (i, d) in dots.enumerated() {
            let on = (i == index)
            d.layer?.borderWidth = on ? 2 : 1
            d.layer?.borderColor = NSColor.white.withAlphaComponent(on ? 0.95 : 0.25).cgColor
        }
    }

    @objc private func dotTapped(_ sender: NSButton) { selectColor(sender.tag) }
}

/// 形状段行：2 个图标选项，选中 = 蓝底高亮（光谱蓝，与工具药丸同色系）
final class ShapeSegmentRow: NSView {

    var onSelect: (Int) -> Void = { _ in }
    private var buttons: [NSButton] = []
    private var selected = -1

    init(options: [(icon: NSImage, tip: String)], tips: [String]?, optionSize: CGFloat = 30) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        for (i, entry) in options.enumerated() {
            let b = SpringOptionButton(title: "", target: self, action: #selector(tap(_:)))
            b.tag = i
            b.image = entry.icon
            b.imagePosition = .imageOnly
            b.isBordered = false
            b.wantsLayer = true
            b.layer?.cornerRadius = 8
            b.layer?.backgroundColor = NSColor.clear.cgColor
            b.layer?.borderWidth = 1
            b.layer?.borderColor = NSColor.white.withAlphaComponent(0.14).cgColor
            b.toolTip = entry.tip
            buttons.append(b)
            stack.addArrangedSubview(b)
            NSLayoutConstraint.activate([
                b.widthAnchor.constraint(equalToConstant: optionSize),
                b.heightAnchor.constraint(equalToConstant: optionSize),
            ])
        }
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        setSelected(0)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func setSelected(_ i: Int) {
        selected = i
        applySelected()
    }

    private func applySelected() {
        for (j, b) in buttons.enumerated() {
            let on = (j == selected)
            CATransaction.begin()
            CATransaction.setAnimationDuration(0.16)
            b.layer?.backgroundColor = on
                ? NSColor(srgbRed: 0.04, green: 0.52, blue: 1.00, alpha: 0.85).cgColor   // Spectrum.blue
                : NSColor.white.withAlphaComponent(0.06).cgColor
            b.layer?.borderColor = NSColor.white.withAlphaComponent(on ? 0.85 : 0.14).cgColor
            b.layer?.shadowColor = NSColor(srgbRed: 0.04, green: 0.52, blue: 1.00, alpha: 1).cgColor
            b.layer?.shadowOpacity = on ? 0.45 : 0
            b.layer?.shadowRadius = on ? 6 : 0
            b.layer?.shadowOffset = .zero
            CATransaction.commit()
        }
    }

    @objc private func tap(_ sender: NSButton) {
        setSelected(sender.tag)
        onSelect(sender.tag)
    }
}

/// 马赛克风格三段选择行：「像素格 / 毛玻璃 / 晶格体」
final class MosaicStyleRow: NSView {

    var onSelect: (MosaicStyle) -> Void = { _ in }
    private var buttons: [NSButton] = []
    private var selected: MosaicStyle = .pixel

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        for style in MosaicStyle.allCases {
            let b = SpringOptionButton(title: style.displayName, target: self, action: #selector(tap(_:)))
            b.tag = style.rawValue
            b.isBordered = false
            b.wantsLayer = true
            b.font = NSFont.systemFont(ofSize: 11, weight: .medium)
            b.contentTintColor = .white
            b.layer?.cornerRadius = 7
            b.layer?.borderWidth = 1
            b.toolTip = "打码样式：\(style.displayName)"
            buttons.append(b)
            stack.addArrangedSubview(b)
            NSLayoutConstraint.activate([
                b.widthAnchor.constraint(equalToConstant: 56),
                b.heightAnchor.constraint(equalToConstant: 24),
            ])
        }
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        applySelected()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func setSelected(_ style: MosaicStyle) {
        selected = style
        applySelected()
    }

    private func applySelected() {
        for b in buttons {
            let on = (b.tag == selected.rawValue)
            CATransaction.begin()
            CATransaction.setAnimationDuration(0.16)
            b.layer?.backgroundColor = on
                ? NSColor(srgbRed: 0.04, green: 0.52, blue: 1.00, alpha: 0.85).cgColor
                : NSColor.white.withAlphaComponent(0.08).cgColor
            b.layer?.borderColor = NSColor.white.withAlphaComponent(on ? 0.85 : 0.14).cgColor
            b.layer?.shadowColor = NSColor(srgbRed: 0.04, green: 0.52, blue: 1.00, alpha: 1).cgColor
            b.layer?.shadowOpacity = on ? 0.42 : 0
            b.layer?.shadowRadius = on ? 5 : 0
            b.layer?.shadowOffset = .zero
            CATransaction.commit()
        }
    }

    @objc private func tap(_ sender: NSButton) {
        guard let style = MosaicStyle(rawValue: sender.tag) else { return }
        setSelected(style)
        onSelect(style)
    }
}

/// 大小滑条行：2–24 连续可调 + 数值标签（2026-08-28 李工修订）
final class SliderRow: NSView {

    var onLive: (CGFloat) -> Void = { _ in }
    var onCommit: () -> Void = {}

    private let slider = NSSlider(value: 8, minValue: 2, maxValue: 24,
                                  target: nil, action: nil)
    private let valueLabel = NSTextField(labelWithString: "12")
    private var tracking = false

    init(value: CGFloat, showsCaption: Bool = true, contentWidth: CGFloat = 160) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        slider.minValue = 2
        slider.maxValue = 24
        slider.doubleValue = Double(value)
        slider.isContinuous = true
        slider.translatesAutoresizingMaskIntoConstraints = false
        slider.target = self
        slider.action = #selector(sliderChanged)
        // 关键：把 action 派发扩展到 leftMouseUp——松手事件也要触发，
        // 借 NSApp.currentEvent.type 区分「拖动中(live)」与「松手(commit)」
        (slider.cell as? NSSliderCell)?.sendAction(on: [.leftMouseDragged, .leftMouseUp])
        slider.toolTip = "大小：2–24 连续可调"

        valueLabel.translatesAutoresizingMaskIntoConstraints = false
        valueLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        valueLabel.textColor = NSColor.white.withAlphaComponent(0.85)

        addSubview(slider)
        addSubview(valueLabel)
        var constraints: [NSLayoutConstraint] = [
            slider.centerYAnchor.constraint(equalTo: centerYAnchor),
            valueLabel.leadingAnchor.constraint(equalTo: slider.trailingAnchor, constant: 8),
            valueLabel.trailingAnchor.constraint(equalTo: trailingAnchor),
            valueLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            valueLabel.widthAnchor.constraint(equalToConstant: 22),
            heightAnchor.constraint(equalToConstant: 26),
        ]
        if showsCaption {
            let cap = NSTextField(labelWithString: "大小")
            cap.font = NSFont.systemFont(ofSize: 11)
            cap.textColor = NSColor.white.withAlphaComponent(0.6)
            cap.translatesAutoresizingMaskIntoConstraints = false
            addSubview(cap)
            constraints += [
                cap.leadingAnchor.constraint(equalTo: leadingAnchor),
                cap.centerYAnchor.constraint(equalTo: centerYAnchor),
                slider.leadingAnchor.constraint(equalTo: cap.trailingAnchor, constant: 8),
            ]
        } else {
            // 紧凑模式（与模式段选同行）：省去「大小」标题，靠 toolTip 说明
            constraints.append(slider.leadingAnchor.constraint(equalTo: leadingAnchor))
        }
        NSLayoutConstraint.activate(constraints)
        valueLabel.stringValue = "\(Int(value))"
        // 2026-09-08 修复：宽度对齐六色行（6×20 + 5×8 = 160），否则马赛克/橡皮擦画笔面板
        // 无色板行撑宽，滑条被 NSSlider 固有内容尺寸压得显示不全
        widthAnchor.constraint(equalToConstant: contentWidth).isActive = true
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func setValue(_ v: CGFloat) {
        guard !tracking else { return }   // 拖动中不回写：用户手上的值优先于 refresh 同步
        slider.doubleValue = Double(v)
        valueLabel.stringValue = "\(Int(v))"
    }

    @objc private func sliderChanged() {
        let v = CGFloat(slider.doubleValue)
        valueLabel.stringValue = "\(Int(v))"
        switch NSApp.currentEvent?.type {
        case .leftMouseDragged:
            tracking = true
            onLive(v)                       // 拖动中：实时应用（首帧自动快照）
        case .leftMouseUp:
            tracking = false
            onLive(v)                       // 终值应用
            onCommit()                      // 松手：落一条 Replace（一次拖动一步撤销）
        default:
            onLive(v)                       // 键盘微调等：即时一步一提交
            onCommit()
        }
    }
}
