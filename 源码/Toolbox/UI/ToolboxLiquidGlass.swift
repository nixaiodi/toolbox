// Copyright 2026 Toolbox. All rights reserved.
//
// ToolboxLiquidGlass.swift
// 全工具箱统一 Apple Liquid Glass 共享组件库（AppKit + SwiftUI）
// - 严格 100% 纯公开 API（macOS 26+ 使用 NSGlassEffectView / NSGlassEffectContainerView，
//   macOS 27+ 安全按需启用 effectIsInteractive，macOS 14.2–15.x 自适应清透磨砂兜底）
// - 零常驻 Timer、零轮询、零 as!/try!/fatalError、全明暗系统外观自适应

import AppKit
import QuartzCore
import SwiftUI

// MARK: - 1. 视觉常量与动态语义色（ToolboxGlassTheme）

/// 全工具箱统一的 Apple Liquid Glass 动态语义色与视觉主题常量。
/// 所有语义色均跟随当前 `NSAppearance`（浅色桌面白玻璃 / 深色桌面冰玻璃）实时解析。
enum ToolboxGlassTheme {

    // MARK: 品牌与状态强调色

    /// 克制苹果蓝（浅色 `#007AFF` / 深色 `#0A84FF`）
    static let accentBlue: NSColor = dynamicColor(
        light: NSColor(srgbRed: 0.000, green: 0.478, blue: 1.000, alpha: 1.0),
        dark: NSColor(srgbRed: 0.039, green: 0.518, blue: 1.000, alpha: 1.0)
    )

    /// 开关激活绿（浅色 `#34C759` / 深色 `#30D158`）
    static let switchGreen: NSColor = dynamicColor(
        light: NSColor(srgbRed: 0.204, green: 0.780, blue: 0.349, alpha: 1.0),
        dark: NSColor(srgbRed: 0.188, green: 0.820, blue: 0.345, alpha: 1.0)
    )

    /// 绿色文字专用高对比语义色（浅色深翠绿 `#0E7A2E` / 深色柔亮绿 `#5CE87E`，确保液态玻璃小字清晰锐利）
    static let switchGreenText: NSColor = dynamicColor(
        light: NSColor(srgbRed: 0.055, green: 0.478, blue: 0.180, alpha: 1.0),
        dark: NSColor(srgbRed: 0.361, green: 0.910, blue: 0.494, alpha: 1.0)
    )

    /// 蓝色文字专用高对比语义色（浅色深蓝 `#0058CC` / 深色柔亮蓝 `#54A8FF`）
    static let accentBlueText: NSColor = dynamicColor(
        light: NSColor(srgbRed: 0.000, green: 0.345, blue: 0.800, alpha: 1.0),
        dark: NSColor(srgbRed: 0.329, green: 0.659, blue: 1.000, alpha: 1.0)
    )

    /// 警示/危险红（浅色 `#FF3B30` / 深色 `#FF453A`）
    static let dangerRed: NSColor = dynamicColor(
        light: NSColor(srgbRed: 1.000, green: 0.231, blue: 0.188, alpha: 1.0),
        dark: NSColor(srgbRed: 1.000, green: 0.271, blue: 0.227, alpha: 1.0)
    )

    /// 提示/警告橙（浅色 `#FF9500` / 深色 `#FFC74D`）
    static let warningOrange: NSColor = dynamicColor(
        light: NSColor(srgbRed: 1.000, green: 0.584, blue: 0.000, alpha: 1.0),
        dark: NSColor(srgbRed: 1.000, green: 0.780, blue: 0.302, alpha: 1.0)
    )

    // MARK: 动态语义文字、边框与容器底槽色

    /// 主文字色：浅玻璃深墨 `rgba(17,22,32,0.90)` / 深玻璃柔白 `rgba(255,255,255,0.94)`
    static let labelPrimary: NSColor = dynamicColor(
        light: NSColor(srgbRed: 17.0 / 255.0, green: 22.0 / 255.0, blue: 32.0 / 255.0, alpha: 0.90),
        dark: NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.94)
    )

    /// 次文字色：浅玻璃 `rgba(17,22,32,0.56)` / 深玻璃 `rgba(255,255,255,0.72)`
    static let labelSecondary: NSColor = dynamicColor(
        light: NSColor(srgbRed: 17.0 / 255.0, green: 22.0 / 255.0, blue: 32.0 / 255.0, alpha: 0.56),
        dark: NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.72)
    )

    /// 弱提示/禁用文字色：浅玻璃 `rgba(17,22,32,0.34)` / 深玻璃 `rgba(255,255,255,0.46)`
    static let labelMuted: NSColor = dynamicColor(
        light: NSColor(srgbRed: 17.0 / 255.0, green: 22.0 / 255.0, blue: 32.0 / 255.0, alpha: 0.34),
        dark: NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.46)
    )

    /// 玻璃面板外轮廓发丝描边（防止浅色背景边界丢失）
    static let panelBorder: NSColor = dynamicColor(
        light: NSColor(srgbRed: 17.0 / 255.0, green: 22.0 / 255.0, blue: 32.0 / 255.0, alpha: 0.11),
        dark: NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.15)
    )

    /// 内部细分隔线 / 安静内衬边框
    static let subtleDivider: NSColor = dynamicColor(
        light: NSColor(srgbRed: 17.0 / 255.0, green: 22.0 / 255.0, blue: 32.0 / 255.0, alpha: 0.09),
        dark: NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.11)
    )

    /// Plain Panel 内衬安静底槽色（浅玻璃微白 / 深玻璃深墨压暗层次）
    static let plainWellFill: NSColor = dynamicColor(
        light: NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.24),
        dark: NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.24)
    )

    /// 开关关闭态轨道底色
    static let trackOffFill: NSColor = dynamicColor(
        light: NSColor(srgbRed: 17.0 / 255.0, green: 22.0 / 255.0, blue: 32.0 / 255.0, alpha: 0.14),
        dark: NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.18)
    )

    /// 清透玻璃控件顶部渐变高光
    static let clearControlTop: NSColor = dynamicColor(
        light: NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.36),
        dark: NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.12)
    )

    /// 清透玻璃控件底部渐变收底
    static let clearControlBottom: NSColor = dynamicColor(
        light: NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.10),
        dark: NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.04)
    )

    /// 清透玻璃控件轮廓描边
    static let clearControlBorder: NSColor = dynamicColor(
        light: NSColor(srgbRed: 17.0 / 255.0, green: 22.0 / 255.0, blue: 32.0 / 255.0, alpha: 0.11),
        dark: NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.22)
    )

    /// 浅色外观面板极克制微 tint（几乎透明，保留真实光线折射与弯曲！）
    static let panelTintLight = NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.04)

    /// 深色外观面板黑曜烟熏液态玻璃 tint（压得住白底网页，保留边缘折射轮廓）
    static let panelTintDark = NSColor(srgbRed: 0.04, green: 0.05, blue: 0.08, alpha: 0.62)

    /// 自适应面板默认淡 tint
    static let panelTint: NSColor = NSColor(name: nil) { appearance in
        panelTint(for: appearance)
    }

    /// 按指定外观返回面板淡 tint
    static func panelTint(for appearance: NSAppearance) -> NSColor {
        isDark(appearance) ? panelTintDark : panelTintLight
    }

    /// 判断外观是否为深色系
    static func isDark(_ appearance: NSAppearance) -> Bool {
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    /// 生成跟随明暗外观的动态 `NSColor`
    static func dynamicColor(light: NSColor, dark: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            isDark(appearance) ? dark : light
        }
    }

    // MARK: SwiftUI 对应静态颜色

    static let swiftUIAccentBlue = Color(nsColor: accentBlue)
    static let swiftUIAccentBlueText = Color(nsColor: accentBlueText)
    static let swiftUISwitchGreen = Color(nsColor: switchGreen)
    static let swiftUISwitchGreenText = Color(nsColor: switchGreenText)
    static let swiftUIDangerRed = Color(nsColor: dangerRed)
    static let swiftUIWarningOrange = Color(nsColor: warningOrange)

    static let swiftUILabelPrimary = Color(nsColor: labelPrimary)
    static let swiftUILabelSecondary = Color(nsColor: labelSecondary)
    static let swiftUILabelMuted = Color(nsColor: labelMuted)
    static let swiftUIPanelBorder = Color(nsColor: panelBorder)
    static let swiftUISubtleDivider = Color(nsColor: subtleDivider)
    static let swiftUIPlainWellFill = Color(nsColor: plainWellFill)
    static let swiftUITrackOffFill = Color(nsColor: trackOffFill)
    static let swiftUIClearControlTop = Color(nsColor: clearControlTop)
    static let swiftUIClearControlBottom = Color(nsColor: clearControlBottom)
    static let swiftUIClearControlBorder = Color(nsColor: clearControlBorder)
    static let swiftUIPanelTint = Color(nsColor: panelTint)
    static let swiftUIPanelTintLight = Color(nsColor: panelTintLight)
    static let swiftUIPanelTintDark = Color(nsColor: panelTintDark)
}

// MARK: - 2. 内部几何与运行时辅助工具

private enum ToolboxLiquidHelper {

    static var reduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    /// 围绕中心的安全缩放+位移矩阵（不改动 anchorPoint，不破坏 Auto Layout）
    static func centeredScaleTransform(
        size: CGSize,
        scaleX: CGFloat,
        scaleY: CGFloat,
        tx: CGFloat = 0,
        ty: CGFloat = 0
    ) -> CATransform3D {
        let cx = size.width * 0.5
        let cy = size.height * 0.5
        var t = CATransform3DIdentity
        t = CATransform3DTranslate(t, cx + tx, cy + ty, 0)
        t = CATransform3DScale(t, scaleX, scaleY, 1)
        t = CATransform3DTranslate(t, -cx, -cy, 0)
        return t
    }

    /// 依据 CALayer 真实 anchorPoint 计算 frame 对应的 position（修复 AppKit 默认 (0,0) 错位跳动！）
    static func layerPosition(for frame: NSRect, anchorPoint: CGPoint) -> CGPoint {
        CGPoint(
            x: frame.minX + frame.width * anchorPoint.x,
            y: frame.minY + frame.height * anchorPoint.y
        )
    }

    /// 在指定外观下解析颜色为 sRGB `CGColor`
    static func resolvedCGColor(_ color: NSColor, for appearance: NSAppearance) -> CGColor {
        var cg = color.cgColor
        appearance.performAsCurrentDrawingAppearance {
            cg = (color.usingColorSpace(.sRGB) ?? color).cgColor
        }
        return cg
    }

    /// 在指定外观下解析动态 `NSColor` 为具体 sRGB `NSColor`
    static func resolvedColor(_ color: NSColor, for appearance: NSAppearance) -> NSColor {
        var resolved = color
        appearance.performAsCurrentDrawingAppearance {
            resolved = color.usingColorSpace(.sRGB) ?? color
        }
        return resolved
    }

    /// 计算颜色相对亮度，用于自适应文本前景反白/深墨判断
    static func relativeLuminance(of color: NSColor, appearance: NSAppearance) -> CGFloat {
        let srgb = resolvedColor(color, for: appearance)
        return 0.2126 * srgb.redComponent + 0.7152 * srgb.greenComponent + 0.0722 * srgb.blueComponent
    }

    /// 构建可九宫格拉伸的圆角遮罩图（供 macOS 14–15 `NSVisualEffectView.maskImage` 消除直角灰边）
    static func resizableRoundedMaskImage(cornerRadius: CGFloat) -> NSImage? {
        guard cornerRadius > 0 else { return nil }
        let r = ceil(cornerRadius)
        let side = r * 2 + 4
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: cornerRadius, yRadius: cornerRadius).fill()
            return true
        }
        let inset = r + 1
        image.capInsets = NSEdgeInsets(top: inset, left: inset, bottom: inset, right: inset)
        image.resizingMode = .stretch
        return image
    }

    /// 在 macOS 27.0+ 安全配置 `NSGlassEffectView.effectIsInteractive`（兼容 MacOSX26.5.sdk 编译）
    @available(macOS 26.0, *)
    static func setEffectIsInteractive(_ glass: NSGlassEffectView, interactive: Bool) {
        if #available(macOS 27.0, *) {
            let setter = NSSelectorFromString("setEffectIsInteractive:")
            if glass.responds(to: setter) {
                glass.setValue(interactive, forKey: "effectIsInteractive")
            }
        }
    }

    /// 跨类型转发（供组合包装 `AdaptiveNSGlassEffectView` 安全配置内部原生 `NSGlassEffectView`）
    @available(macOS 26.0, *)
    static func setEffectIsInteractive(_ wrapper: AdaptiveNSGlassEffectView, interactive: Bool) {
        wrapper.setInteractive(interactive)
    }

    /// 跨版本一致化禁用隐式 CALayer 动画
    static func withoutImplicitActions(_ updates: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        updates()
        CATransaction.commit()
    }
}

// MARK: - 3. AppKit 原生玻璃材质底座（ToolboxGlass / Container / View）

/// 液态玻璃材质风格
enum ToolboxGlassStyle: Equatable, Sendable {
    /// 标准磨砂折射玻璃（适合卡片、浮窗、分组栏）
    case regular
    /// 高通透晶莹玻璃（适合按钮、滑块透镜、轻浮层）
    case clear
}

/// macOS 26+ 原生 `NSGlassEffectView` 自适应外观组合包装（继承普通 `NSView`，
/// 避免直接继承弱链接 `NSGlassEffectView` 进入 Mach-O `__objc_classlist` 导致 macOS 14/15 反射风险）
private final class AdaptiveNSGlassEffectView: NSView {

    var canMoveWindowHandler: (() -> Bool)?

    override var mouseDownCanMoveWindow: Bool {
        canMoveWindowHandler?() ?? super.mouseDownCanMoveWindow
    }

    private var nativeGlassStorage: NSView?

    @available(macOS 26.0, *)
    private var nativeGlass: NSGlassEffectView? {
        nativeGlassStorage as? NSGlassEffectView
    }

    @available(macOS 26.0, *)
    var style: NSGlassEffectView.Style {
        get { nativeGlass?.style ?? .regular }
        set { nativeGlass?.style = newValue }
    }

    var cornerRadius: CGFloat {
        get {
            if #available(macOS 26.0, *), let g = nativeGlass { return g.cornerRadius }
            return 0
        }
        set {
            if #available(macOS 26.0, *), let g = nativeGlass { g.cornerRadius = newValue }
        }
    }

    var contentView: NSView? {
        get {
            if #available(macOS 26.0, *), let g = nativeGlass { return g.contentView }
            return nil
        }
        set {
            if #available(macOS 26.0, *), let g = nativeGlass { g.contentView = newValue }
        }
    }

    var tintColor: NSColor? {
        get {
            if #available(macOS 26.0, *), let g = nativeGlass { return g.tintColor }
            return nil
        }
        set {
            if #available(macOS 26.0, *), let g = nativeGlass { g.tintColor = newValue }
        }
    }

    var dynamicTintColor: NSColor? {
        didSet { syncDynamicTint() }
    }

    var isCapsuleRadius: Bool = false {
        didSet {
            if isCapsuleRadius { syncCapsuleCornerRadius() }
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: bounds)
            glass.autoresizingMask = [.width, .height]
            addSubview(glass)
            nativeGlassStorage = glass
        }
    }

    required init?(coder: NSCoder) { return nil }

    func setInteractive(_ interactive: Bool) {
        if #available(macOS 26.0, *), let g = nativeGlass {
            ToolboxLiquidHelper.setEffectIsInteractive(g, interactive: interactive)
        }
    }

    override func layout() {
        super.layout()
        if isCapsuleRadius {
            syncCapsuleCornerRadius()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        syncDynamicTint()
    }

    func syncDynamicTint() {
        guard #available(macOS 26.0, *), let g = nativeGlass else { return }
        guard let dynamicTintColor else {
            g.tintColor = nil
            return
        }
        g.tintColor = ToolboxLiquidHelper.resolvedColor(dynamicTintColor, for: effectiveAppearance)
    }

    private var isSyncingCapsuleRadius = false

    private func syncCapsuleCornerRadius() {
        guard !isSyncingCapsuleRadius,
              bounds.width.isFinite, bounds.height.isFinite,
              bounds.width > 1, bounds.height > 1 else { return }
        let target = min(bounds.width, bounds.height) * 0.5
        if abs(cornerRadius - target) > 0.5 {
            isSyncingCapsuleRadius = true
            cornerRadius = target
            isSyncingCapsuleRadius = false
        }
    }
}

/// 穿透点击的纯装饰兄弟视图（避免直接向 `NSVisualEffectView.layer` 挂子层）
private final class FallbackGlassDecorView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// macOS 14.2–15.x 清透自适应磨砂回退底座（绝不强制 `.darkAqua`，独立兄弟层描边防合成问题）
private final class FallbackGlassBackdropView: NSVisualEffectView {

    var cornerRadiusValue: CGFloat {
        didSet {
            guard abs(oldValue - cornerRadiusValue) > 0.1 else { return }
            updateMask()
            updateLayerAppearance()
            needsLayout = true
        }
    }

    var isCapsuleRadius: Bool = false {
        didSet {
            if oldValue != isCapsuleRadius {
                updateMask()
                needsLayout = true
            }
        }
    }

    var glassStyle: ToolboxGlassStyle {
        didSet {
            if oldValue != glassStyle { updateLayerAppearance() }
        }
    }

    var tintColorValue: NSColor? {
        didSet { updateLayerAppearance() }
    }

    var canMoveWindowHandler: (() -> Bool)?

    override var mouseDownCanMoveWindow: Bool {
        canMoveWindowHandler?() ?? super.mouseDownCanMoveWindow
    }

    private let decorView = FallbackGlassDecorView(frame: .zero)
    private let tintOverlayLayer = CALayer()
    private let specularRimLayer = CAGradientLayer()
    private let specularMaskLayer = CAShapeLayer()
    private let outerBorderLayer = CAShapeLayer()
    private var lastMaskRadius: CGFloat = -1

    init(
        frame: NSRect,
        cornerRadius: CGFloat,
        style: ToolboxGlassStyle,
        tint: NSColor?
    ) {
        self.cornerRadiusValue = cornerRadius
        self.isCapsuleRadius = cornerRadius < 0
        self.glassStyle = style
        self.tintColorValue = tint
        super.init(frame: frame)

        material = .hudWindow
        blendingMode = .behindWindow
        state = .active
        isEmphasized = true
        autoresizingMask = [.width, .height]

        decorView.frame = bounds
        decorView.autoresizingMask = [.width, .height]
        decorView.wantsLayer = true
        addSubview(decorView)

        tintOverlayLayer.frame = bounds
        decorView.layer?.addSublayer(tintOverlayLayer)

        specularRimLayer.startPoint = CGPoint(x: 0, y: 1)
        specularRimLayer.endPoint = CGPoint(x: 1, y: 0)
        specularMaskLayer.fillColor = nil
        specularMaskLayer.strokeColor = NSColor.white.cgColor
        specularMaskLayer.lineWidth = 1.0
        specularRimLayer.mask = specularMaskLayer
        decorView.layer?.addSublayer(specularRimLayer)

        outerBorderLayer.fillColor = nil
        outerBorderLayer.lineWidth = 0.75
        decorView.layer?.addSublayer(outerBorderLayer)

        updateMask()
        updateLayerAppearance()
    }

    required init?(coder: NSCoder) { return nil }

    private var effectiveRadius: CGFloat {
        isCapsuleRadius ? min(bounds.width, bounds.height) * 0.5 : max(0, cornerRadiusValue)
    }

    override func layout() {
        super.layout()
        let r = effectiveRadius
        if isCapsuleRadius {
            updateMask()
        }
        ToolboxLiquidHelper.withoutImplicitActions {
            decorView.frame = bounds
            tintOverlayLayer.frame = bounds
            tintOverlayLayer.cornerRadius = r
            specularRimLayer.frame = bounds
            specularMaskLayer.frame = bounds
            outerBorderLayer.frame = bounds

            let rimRect = bounds.insetBy(dx: 0.75, dy: 0.75)
            let rimR = max(0, r - 0.75)
            if rimRect.width > 0, rimRect.height > 0 {
                specularMaskLayer.path = CGPath(roundedRect: rimRect, cornerWidth: rimR, cornerHeight: rimR, transform: nil)
            } else {
                specularMaskLayer.path = nil
            }

            let borderRect = bounds.insetBy(dx: 0.375, dy: 0.375)
            let borderR = max(0, r - 0.375)
            if borderRect.width > 0, borderRect.height > 0 {
                outerBorderLayer.path = CGPath(roundedRect: borderRect, cornerWidth: borderR, cornerHeight: borderR, transform: nil)
            } else {
                outerBorderLayer.path = nil
            }
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateLayerAppearance()
    }

    private func updateMask() {
        let r = effectiveRadius
        // 仅使用 maskImage 裁切 NSVisualEffectView（避免同时设置 layer.cornerRadius/masksToBounds 在 1x 屏出现灰边锯齿）
        if r > 0, abs(lastMaskRadius - r) > 0.2 {
            let minSide = min(bounds.width, bounds.height)
            let safeRadius = minSide > 2 ? min(r, minSide * 0.5) : r
            lastMaskRadius = r
            maskImage = ToolboxLiquidHelper.resizableRoundedMaskImage(cornerRadius: safeRadius)
        } else if r <= 0, lastMaskRadius != 0 {
            lastMaskRadius = 0
            maskImage = nil
        }
    }

    private func updateLayerAppearance() {
        let app = effectiveAppearance
        let dark = ToolboxGlassTheme.isDark(app)

        ToolboxLiquidHelper.withoutImplicitActions {
            if let tintColorValue {
                // macOS 14/15 的 .hudWindow 本身已是磨砂底：对超高透浅 tint 或过重暗 tint 做适配钳制，避免死黑/过透
                let resolved = ToolboxLiquidHelper.resolvedColor(tintColorValue, for: app)
                let lum = 0.2126 * resolved.redComponent + 0.7152 * resolved.greenComponent + 0.0722 * resolved.blueComponent
                if dark && lum < 0.12 && resolved.alphaComponent > 0.34 {
                    tintOverlayLayer.backgroundColor = resolved.withAlphaComponent(0.24).cgColor
                } else if !dark && lum > 0.85 && resolved.alphaComponent < 0.12 {
                    tintOverlayLayer.backgroundColor = resolved.withAlphaComponent(0.22).cgColor
                } else {
                    tintOverlayLayer.backgroundColor = resolved.cgColor
                }
            } else {
                let defaultFrost: NSColor
                switch glassStyle {
                case .regular:
                    defaultFrost = dark
                        ? NSColor(srgbRed: 0.08, green: 0.09, blue: 0.13, alpha: 0.20)
                        : NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.24)
                case .clear:
                    defaultFrost = dark
                        ? NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.05)
                        : NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.16)
                }
                tintOverlayLayer.backgroundColor = defaultFrost.cgColor
            }

            if dark {
                specularRimLayer.colors = [
                    NSColor.white.withAlphaComponent(0.32).cgColor,
                    NSColor.white.withAlphaComponent(0.08).cgColor,
                    NSColor.white.withAlphaComponent(0.16).cgColor,
                ]
            } else {
                specularRimLayer.colors = [
                    NSColor.white.withAlphaComponent(0.82).cgColor,
                    NSColor.white.withAlphaComponent(0.36).cgColor,
                    NSColor(srgbRed: 17.0 / 255.0, green: 22.0 / 255.0, blue: 32.0 / 255.0, alpha: 0.10).cgColor,
                ]
            }

            outerBorderLayer.strokeColor = ToolboxLiquidHelper.resolvedCGColor(ToolboxGlassTheme.panelBorder, for: app)
        }
    }
}

/// 可配置 `mouseDownCanMoveWindow` 的内容宿主视图
private final class ToolboxGlassContentHostView: NSView {
    var canMoveWindowHandler: (() -> Bool)?

    override var mouseDownCanMoveWindow: Bool {
        canMoveWindowHandler?() ?? super.mouseDownCanMoveWindow
    }
}

/// 液态玻璃安装与增量更新入口
enum ToolboxGlass {

    /// 在指定容器内安装原生液态玻璃（macOS 26+）或自适应清透磨砂（macOS 14.2–15.x）。
    /// - Parameters:
    ///   - container: 宿主容器视图（不会强改 `container.appearance`，保持跟随系统明暗）
    ///   - cornerRadius: 圆角半径；传负数（如 `-1`）表示自动随高度取半高胶囊
    ///   - style: `.regular` 标准玻璃或 `.clear` 高透玻璃
    ///   - tint: 克制的淡 tint（默认 `nil` 清透，不要传入不透死黑）
    ///   - interactive: macOS 27.0+ 是否启用 `effectIsInteractive`
    /// - Returns: `(backdrop, contentHost, isNative)` 元组，调用方应将子控件放入 `contentHost`
    @MainActor
    @discardableResult
    static func installGlass(
        in container: NSView,
        cornerRadius: CGFloat,
        style: ToolboxGlassStyle = .regular,
        tint: NSColor? = nil,
        interactive: Bool = false
    ) -> (backdrop: NSView, contentHost: NSView, isNative: Bool) {
        let host = ToolboxGlassContentHostView(frame: container.bounds)
        host.autoresizingMask = [.width, .height]
        host.wantsLayer = true

        if #available(macOS 26.0, *) {
            let glass = AdaptiveNSGlassEffectView(frame: container.bounds)
            glass.autoresizingMask = [.width, .height]
            glass.style = (style == .regular) ? .regular : .clear
            glass.isCapsuleRadius = cornerRadius < 0
            if cornerRadius >= 0 {
                glass.cornerRadius = cornerRadius
            }
            glass.dynamicTintColor = tint
            ToolboxLiquidHelper.setEffectIsInteractive(glass, interactive: interactive)
            glass.contentView = host
            container.addSubview(glass)
            return (backdrop: glass, contentHost: host, isNative: true)
        } else {
            let fallback = FallbackGlassBackdropView(
                frame: container.bounds,
                cornerRadius: cornerRadius,
                style: style,
                tint: tint
            )
            container.addSubview(fallback)
            container.addSubview(host)
            return (backdrop: fallback, contentHost: host, isNative: false)
        }
    }

    /// 原位轻量更新已安装的玻璃底座属性（零视图重建、零闪烁）
    @MainActor
    fileprivate static func updateGlass(
        backdrop: NSView,
        cornerRadius: CGFloat,
        style: ToolboxGlassStyle,
        tint: NSColor?,
        interactive: Bool
    ) {
        if #available(macOS 26.0, *), let glass = backdrop as? AdaptiveNSGlassEffectView {
            glass.style = (style == .regular) ? .regular : .clear
            glass.isCapsuleRadius = cornerRadius < 0
            if cornerRadius >= 0 {
                glass.cornerRadius = cornerRadius
            }
            glass.dynamicTintColor = tint
            ToolboxLiquidHelper.setEffectIsInteractive(glass, interactive: interactive)
        } else if let fallback = backdrop as? FallbackGlassBackdropView {
            fallback.isCapsuleRadius = cornerRadius < 0
            fallback.cornerRadiusValue = cornerRadius
            fallback.glassStyle = style
            fallback.tintColorValue = tint
        }
    }
}

/// 液态玻璃合批渲染容器（macOS 26+ 封装 `NSGlassEffectContainerView` 单 Pass 合批相邻玻璃）
final class ToolboxGlassContainerView: NSView {

    /// 子玻璃视图放入此宿主视图即可享受邻近自动合批优化
    let contentHost: NSView

    /// 合并距离阈值（单位 pt，默认 8pt）
    var spacing: CGFloat {
        didSet {
            if #available(macOS 26.0, *), let container = nativeContainer as? NSGlassEffectContainerView {
                container.spacing = spacing
            }
        }
    }

    private var nativeContainer: NSView?

    init(spacing: CGFloat = 8) {
        self.spacing = spacing
        self.contentHost = NSView(frame: .zero)
        super.init(frame: .zero)
        setupHierarchy(spacing: spacing)
    }

    init(frame frameRect: NSRect, spacing: CGFloat = 8) {
        self.spacing = spacing
        self.contentHost = NSView(frame: NSRect(origin: .zero, size: frameRect.size))
        super.init(frame: frameRect)
        setupHierarchy(spacing: spacing)
    }

    required init?(coder: NSCoder) { return nil }

    private func setupHierarchy(spacing: CGFloat) {
        wantsLayer = true
        contentHost.frame = bounds
        contentHost.autoresizingMask = [.width, .height]
        contentHost.wantsLayer = true

        if #available(macOS 26.0, *) {
            let container = NSGlassEffectContainerView(frame: bounds)
            container.autoresizingMask = [.width, .height]
            container.spacing = spacing
            container.contentView = contentHost
            addSubview(container)
            nativeContainer = container
        } else {
            addSubview(contentHost)
        }
    }
}

/// 开箱即用的通用液态玻璃背景面板（支持实时更新圆角、风格、淡 tint、交互态与窗口拖拽）
final class ToolboxGlassView: NSView {

    /// 业务内容应放入 `contentHost` 中，确保位于原生玻璃内部安全渲染层
    let contentHost: NSView

    var cornerRadius: CGFloat {
        didSet { syncBackdrop() }
    }

    var style: ToolboxGlassStyle {
        didSet { syncBackdrop() }
    }

    var tint: NSColor? {
        didSet { syncBackdrop() }
    }

    var interactive: Bool {
        didSet { syncBackdrop() }
    }

    private var _mouseDownCanMoveWindow: Bool
    override var mouseDownCanMoveWindow: Bool {
        get { _mouseDownCanMoveWindow }
        set { _mouseDownCanMoveWindow = newValue }
    }

    private let backdropView: NSView

    init(
        frame: NSRect = .zero,
        cornerRadius: CGFloat = 16,
        style: ToolboxGlassStyle = .regular,
        tint: NSColor? = nil,
        interactive: Bool = false,
        mouseDownCanMoveWindow: Bool = false
    ) {
        self.cornerRadius = cornerRadius
        self.style = style
        self.tint = tint
        self.interactive = interactive
        self._mouseDownCanMoveWindow = mouseDownCanMoveWindow

        let tempContainer = NSView(frame: NSRect(origin: .zero, size: frame.size))
        let installed = ToolboxGlass.installGlass(
            in: tempContainer,
            cornerRadius: cornerRadius,
            style: style,
            tint: tint,
            interactive: interactive
        )
        self.backdropView = installed.backdrop
        self.contentHost = installed.contentHost

        super.init(frame: frame)
        wantsLayer = true

        if let host = contentHost as? ToolboxGlassContentHostView {
            host.canMoveWindowHandler = { [weak self] in
                self?.mouseDownCanMoveWindow ?? false
            }
        }
        if #available(macOS 26.0, *), let glass = backdropView as? AdaptiveNSGlassEffectView {
            glass.canMoveWindowHandler = { [weak self] in
                self?.mouseDownCanMoveWindow ?? false
            }
        } else if let fallback = backdropView as? FallbackGlassBackdropView {
            fallback.canMoveWindowHandler = { [weak self] in
                self?.mouseDownCanMoveWindow ?? false
            }
        }
        // 将已创建的视图迁移到自身
        for sub in tempContainer.subviews {
            sub.removeFromSuperview()
            sub.frame = bounds
            addSubview(sub)
        }
    }

    required init?(coder: NSCoder) { return nil }

    private func syncBackdrop() {
        ToolboxGlass.updateGlass(
            backdrop: backdropView,
            cornerRadius: cornerRadius,
            style: style,
            tint: tint,
            interactive: interactive
        )
    }
}

// MARK: - 4. AppKit 液态玻璃按钮（ToolboxGlassButton，对齐 docs/button）

/// 支持悬停跟随光斑、按下微胀 swell(1.07×)、拖拽弹性 pull(阻尼 0.28) 与弹簧回弹的玻璃按钮
final class ToolboxGlassButton: NSButton {

    enum Variant: Equatable {
        case clear
        case tinted(NSColor)
        case groupItem
        case ghost
    }

    private final class InteriorRenderView: NSView {
        weak var owner: ToolboxGlassButton?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func draw(_ dirtyRect: NSRect) {
            owner?.drawButtonInterior(in: bounds)
        }
    }

    /// 按钮视觉变体
    var variant: Variant {
        didSet {
            if oldValue != variant {
                rebuildOrUpdateBackdrop()
                syncDefaultAttributedTitle()
                updateStateLayers(animated: false)
            }
        }
    }

    /// 圆角半径（未显式指定时自动为半高胶囊）
    var cornerRadius: CGFloat {
        get { customCornerRadius ?? (bounds.height * 0.5) }
        set {
            customCornerRadius = max(0, newValue)
            updateRadiusGeometry()
        }
    }

    /// 按住微拖弹性偏移开关（docs/button `pull`）
    var isPullEnabled: Bool = true

    /// 非 `.tinted` 变体是否处于强调激活态
    var isActiveTinted: Bool {
        didSet {
            if oldValue != isActiveTinted {
                syncDefaultAttributedTitle()
                updateStateLayers(animated: true)
            }
        }
    }

    /// 内容内边距（影响 `intrinsicContentSize`）
    var contentInsets = NSEdgeInsets(top: 6, left: 14, bottom: 6, right: 14) {
        didSet { invalidateIntrinsicContentSize() }
    }

    override var mouseDownCanMoveWindow: Bool { false }

    override var title: String {
        get { super.title }
        set {
            hasExplicitAttributedTitle = false
            super.title = newValue
            syncDefaultAttributedTitle()
            renderView.needsDisplay = true
        }
    }

    override var attributedTitle: NSAttributedString {
        get { super.attributedTitle }
        set {
            hasExplicitAttributedTitle = true
            super.attributedTitle = newValue
            renderView.needsDisplay = true
        }
    }

    override var image: NSImage? {
        didSet {
            renderView.needsDisplay = true
            invalidateIntrinsicContentSize()
        }
    }

    override var alternateImage: NSImage? {
        didSet { renderView.needsDisplay = true }
    }

    override var font: NSFont? {
        didSet {
            syncDefaultAttributedTitle()
            renderView.needsDisplay = true
            invalidateIntrinsicContentSize()
        }
    }

    override var imagePosition: NSControl.ImagePosition {
        didSet {
            renderView.needsDisplay = true
            invalidateIntrinsicContentSize()
        }
    }

    override var alignment: NSTextAlignment {
        didSet {
            syncDefaultAttributedTitle()
            renderView.needsDisplay = true
        }
    }

    override var contentTintColor: NSColor? {
        get { super.contentTintColor }
        set {
            explicitContentTintColor = newValue
            super.contentTintColor = newValue ?? resolvedForegroundColor()
            syncDefaultAttributedTitle()
            renderView.needsDisplay = true
        }
    }

    override var state: NSControl.StateValue {
        didSet {
            syncDefaultAttributedTitle()
            updateStateLayers(animated: true)
            renderView.needsDisplay = true
        }
    }

    override var isEnabled: Bool {
        didSet {
            syncDefaultAttributedTitle()
            updateStateLayers(animated: true)
            renderView.needsDisplay = true
        }
    }

    override var needsDisplay: Bool {
        didSet {
            if needsDisplay { renderView.needsDisplay = true }
        }
    }

    private var customCornerRadius: CGFloat?
    private var hasExplicitAttributedTitle = false
    private var explicitContentTintColor: NSColor?

    private var trackingArea: NSTrackingArea?
    private var isHovered = false
    private var isPressedState = false

    private var nativeGlassView: NSView?
    private let glassContentContainer = NSView()
    private let fallbackSurfaceLayer = CALayer()
    private let fallbackGradientLayer = CAGradientLayer()
    private let fallbackBorderLayer = CAShapeLayer()
    private let tintWashLayer = CALayer()
    private let spotlightClipView = NSView()
    private let spotlightLayer = CAGradientLayer()
    private let renderView = InteriorRenderView()

    init(
        title: String = "",
        image: NSImage? = nil,
        variant: Variant = .clear,
        cornerRadius: CGFloat? = nil,
        isPullEnabled: Bool = true,
        isActiveTinted: Bool = false,
        target: AnyObject? = nil,
        action: Selector? = nil
    ) {
        self.variant = variant
        self.customCornerRadius = cornerRadius
        self.isPullEnabled = isPullEnabled
        self.isActiveTinted = isActiveTinted
        super.init(frame: .zero)
        configureCommon()
        if let image { super.image = image }
        super.title = title
        self.target = target
        self.action = action
        syncDefaultAttributedTitle()
        rebuildOrUpdateBackdrop()
        updateStateLayers(animated: false)
    }

    override init(frame frameRect: NSRect) {
        self.variant = .clear
        self.isActiveTinted = false
        super.init(frame: frameRect)
        configureCommon()
        syncDefaultAttributedTitle()
        rebuildOrUpdateBackdrop()
        updateStateLayers(animated: false)
    }

    required init?(coder: NSCoder) { return nil }

    private func configureCommon() {
        isBordered = false
        setButtonType(.momentaryPushIn)
        bezelStyle = .regularSquare
        focusRingType = .none
        font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        wantsLayer = true
        layer?.masksToBounds = false

        glassContentContainer.frame = bounds
        glassContentContainer.autoresizingMask = [.width, .height]
        glassContentContainer.wantsLayer = true
        glassContentContainer.layer?.masksToBounds = false

        fallbackSurfaceLayer.masksToBounds = false
        // AppKit 非翻转坐标系 y=1 为顶部：顶部亮、底部收暗
        fallbackGradientLayer.startPoint = CGPoint(x: 0.5, y: 1.0)
        fallbackGradientLayer.endPoint = CGPoint(x: 0.5, y: 0.0)
        fallbackGradientLayer.masksToBounds = true
        fallbackSurfaceLayer.addSublayer(fallbackGradientLayer)

        fallbackBorderLayer.fillColor = nil
        fallbackBorderLayer.lineWidth = 0.85
        fallbackSurfaceLayer.addSublayer(fallbackBorderLayer)

        tintWashLayer.masksToBounds = true
        glassContentContainer.layer?.addSublayer(tintWashLayer)

        spotlightClipView.frame = bounds
        spotlightClipView.autoresizingMask = [.width, .height]
        spotlightClipView.wantsLayer = true
        spotlightClipView.layer?.masksToBounds = true
        spotlightLayer.type = .radial
        spotlightLayer.opacity = 0
        spotlightClipView.layer?.addSublayer(spotlightLayer)
        glassContentContainer.addSubview(spotlightClipView)

        renderView.owner = self
        renderView.frame = bounds
        renderView.autoresizingMask = [.width, .height]
        glassContentContainer.addSubview(renderView)
    }

    override var intrinsicContentSize: NSSize {
        let base = super.intrinsicContentSize
        let hasText = !title.isEmpty || attributedTitle.length > 0
        let hPad = hasText ? (contentInsets.left + contentInsets.right) : 14
        let vPad = contentInsets.top + contentInsets.bottom
        let width = (base.width == NSView.noIntrinsicMetric) ? NSView.noIntrinsicMetric : ceil(base.width + hPad)
        let height = (base.height == NSView.noIntrinsicMetric) ? 32 : max(26, ceil(base.height + vPad))
        return NSSize(width: width, height: height)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, alphaValue > 0.01 else { return nil }
        let local = convert(point, from: superview)
        return bounds.contains(local) ? self : nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.activeAlways, .mouseEnteredAndExited, .mouseMoved, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func layout() {
        super.layout()
        updateRadiusGeometry()
        ToolboxLiquidHelper.withoutImplicitActions {
            fallbackSurfaceLayer.frame = bounds
            fallbackGradientLayer.frame = bounds
            fallbackBorderLayer.frame = bounds
            tintWashLayer.frame = bounds
            spotlightLayer.frame = bounds

            let r = effectiveRadius
            let bRect = bounds.insetBy(dx: 0.425, dy: 0.425)
            let br = max(0, r - 0.425)
            if bRect.width > 0, bRect.height > 0 {
                fallbackBorderLayer.path = CGPath(roundedRect: bRect, cornerWidth: br, cornerHeight: br, transform: nil)
            } else {
                fallbackBorderLayer.path = nil
            }
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        syncDefaultAttributedTitle()
        rebuildOrUpdateBackdrop()
        updateStateLayers(animated: false)
        renderView.needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        // 内容统一绘制于玻璃顶层 `renderView` 中，避免被原生 NSGlassEffectView 遮挡
    }

    private func drawButtonInterior(in rect: NSRect) {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            super.contentTintColor = explicitContentTintColor ?? resolvedForegroundColor()
            let insetRect: NSRect
            if !title.isEmpty || attributedTitle.length > 0 {
                let dx = min(6, max(0, (rect.width - 12) * 0.25))
                insetRect = rect.insetBy(dx: dx, dy: 0)
            } else {
                insetRect = rect
            }
            cell?.drawInterior(withFrame: insetRect, in: self)
        }
    }

    // MARK: 悬停与拖拽物理交互

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        guard isEnabled else { return }
        isHovered = true
        let pt = convert(event.locationInWindow, from: nil)
        updateSpotlight(at: pt, visible: true)
        updateStateLayers(animated: true)
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        guard isEnabled, isHovered else { return }
        let pt = convert(event.locationInWindow, from: nil)
        updateSpotlight(at: pt, visible: true)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isHovered = false
        if !isPressedState {
            updateSpotlight(at: CGPoint(x: bounds.midX, y: bounds.midY), visible: false)
            updateStateLayers(animated: true)
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else {
            super.mouseDown(with: event)
            return
        }
        guard let window else {
            super.mouseDown(with: event)
            return
        }

        let startPoint = convert(event.locationInWindow, from: nil)
        isPressedState = true
        updateSpotlight(at: startPoint, visible: true)
        applyPressSwell(pressed: true, dx: 0, dy: 0)
        updateStateLayers(animated: true)

        let cancelBounds = bounds.insetBy(dx: -16, dy: -16)
        var finalPoint = startPoint
        var didRelease = false

        window.trackEvents(
            matching: [.leftMouseDragged, .leftMouseUp],
            timeout: .infinity,
            mode: .eventTracking
        ) { [weak self] nextEvent, stop in
            guard let self, let nextEvent else {
                stop.pointee = true
                return
            }
            let pt = self.convert(nextEvent.locationInWindow, from: nil)
            finalPoint = pt
            switch nextEvent.type {
            case .leftMouseDragged:
                let insideCancelZone = cancelBounds.contains(pt)
                self.updateSpotlight(at: pt, visible: insideCancelZone)
                if insideCancelZone {
                    let dx = pt.x - startPoint.x
                    let dy = pt.y - startPoint.y
                    self.applyPressSwell(pressed: true, dx: dx, dy: dy)
                } else {
                    self.applyPressSwell(pressed: false, dx: 0, dy: 0)
                }
            case .leftMouseUp:
                didRelease = true
                stop.pointee = true
            default:
                break
            }
        }

        isPressedState = false
        let insideEnd = bounds.contains(finalPoint)
        let shouldFire = didRelease && cancelBounds.contains(finalPoint)
        isHovered = insideEnd
        updateSpotlight(at: finalPoint, visible: insideEnd)
        releasePressSpring()
        updateStateLayers(animated: true)

        if shouldFire, let action {
            NSApp.sendAction(action, to: target, from: self)
        }
    }

    // MARK: 内部视觉与弹簧计算

    private var effectiveRadius: CGFloat {
        customCornerRadius ?? (bounds.height * 0.5)
    }

    private var usesNativeGlassShell: Bool {
        switch variant {
        case .clear, .tinted:
            return true
        case .groupItem, .ghost:
            return false
        }
    }

    private func rebuildOrUpdateBackdrop() {
        if #available(macOS 26.0, *), usesNativeGlassShell {
            fallbackSurfaceLayer.removeFromSuperlayer()
            if nativeGlassView == nil {
                let glass = AdaptiveNSGlassEffectView(frame: bounds)
                glass.autoresizingMask = [.width, .height]
                glassContentContainer.removeFromSuperview()
                glass.contentView = glassContentContainer
                addSubview(glass)
                nativeGlassView = glass
            }
            if let glass = nativeGlassView as? AdaptiveNSGlassEffectView {
                glass.style = (variant == .clear) ? .clear : .regular
                glass.isCapsuleRadius = (customCornerRadius == nil)
                if let customCornerRadius { glass.cornerRadius = customCornerRadius }
                glass.dynamicTintColor = nativeGlassTintColor()
                ToolboxLiquidHelper.setEffectIsInteractive(glass, interactive: true)
            }
        } else {
            if let nativeGlassView {
                nativeGlassView.removeFromSuperview()
                self.nativeGlassView = nil
            }
            if glassContentContainer.superview !== self {
                glassContentContainer.removeFromSuperview()
                glassContentContainer.frame = bounds
                addSubview(glassContentContainer)
            }
            if fallbackSurfaceLayer.superlayer == nil {
                layer?.insertSublayer(fallbackSurfaceLayer, at: 0)
            }
        }
        updateRadiusGeometry()
    }

    private func nativeGlassTintColor() -> NSColor? {
        switch variant {
        case .tinted(let color):
            return color.withAlphaComponent(isEnabled ? 0.72 : 0.34)
        case .clear:
            return isActiveTinted ? ToolboxGlassTheme.accentBlue.withAlphaComponent(0.28) : nil
        case .groupItem, .ghost:
            return nil
        }
    }

    private func updateRadiusGeometry() {
        let r = effectiveRadius
        ToolboxLiquidHelper.withoutImplicitActions {
            fallbackGradientLayer.cornerRadius = r
            tintWashLayer.cornerRadius = r
            spotlightClipView.layer?.cornerRadius = r
        }
        if #available(macOS 26.0, *), let glass = nativeGlassView as? AdaptiveNSGlassEffectView {
            glass.isCapsuleRadius = (customCornerRadius == nil)
            if let customCornerRadius { glass.cornerRadius = customCornerRadius }
        }
    }

    private func resolvedForegroundColor() -> NSColor {
        let app = effectiveAppearance
        if !isEnabled {
            switch variant {
            case .tinted:
                return NSColor.white.withAlphaComponent(0.55)
            case .clear, .groupItem, .ghost:
                return ToolboxGlassTheme.labelMuted
            }
        }
        switch variant {
        case .tinted(let color):
            let lum = ToolboxLiquidHelper.relativeLuminance(of: color, appearance: app)
            return lum > 0.74
                ? NSColor(srgbRed: 17.0 / 255.0, green: 22.0 / 255.0, blue: 32.0 / 255.0, alpha: 0.92)
                : NSColor.white
        case .clear, .groupItem, .ghost:
            if isActiveTinted || state == .on {
                return ToolboxGlassTheme.accentBlue
            }
            return ToolboxGlassTheme.labelPrimary
        }
    }

    private func syncDefaultAttributedTitle() {
        guard !hasExplicitAttributedTitle else { return }
        let color = explicitContentTintColor ?? resolvedForegroundColor()
        let textFont = font ?? NSFont.systemFont(ofSize: 12.5, weight: .medium)
        let para = NSMutableParagraphStyle()
        para.alignment = alignment
        para.lineBreakMode = .byTruncatingTail
        super.attributedTitle = NSAttributedString(
            string: title,
            attributes: [
                .font: textFont,
                .foregroundColor: color,
                .paragraphStyle: para,
            ]
        )
        super.contentTintColor = color
    }

    private func updateStateLayers(animated: Bool) {
        let app = effectiveAppearance
        let dark = ToolboxGlassTheme.isDark(app)

        let applyColors = {
            if #available(macOS 26.0, *), let glass = self.nativeGlassView as? AdaptiveNSGlassEffectView {
                glass.dynamicTintColor = self.nativeGlassTintColor()
            }

            switch self.variant {
            case .clear:
                let top = ToolboxLiquidHelper.resolvedCGColor(ToolboxGlassTheme.clearControlTop, for: app)
                let bot = ToolboxLiquidHelper.resolvedCGColor(ToolboxGlassTheme.clearControlBottom, for: app)
                self.fallbackGradientLayer.colors = [top, bot]
                self.fallbackGradientLayer.opacity = self.isEnabled ? 1.0 : 0.55
                self.fallbackBorderLayer.strokeColor = ToolboxLiquidHelper.resolvedCGColor(
                    self.isEnabled ? ToolboxGlassTheme.clearControlBorder : ToolboxGlassTheme.labelMuted,
                    for: app
                )
                self.fallbackBorderLayer.opacity = self.isEnabled ? 1.0 : 0.65
                self.tintWashLayer.backgroundColor = self.hoverWashColor(dark: dark, app: app)
                self.fallbackSurfaceLayer.shadowOpacity = 0

            case .tinted(let base):
                let resolvedBase = ToolboxLiquidHelper.resolvedColor(base, for: app)
                let lighter = resolvedBase.blended(withFraction: 0.16, of: .white) ?? resolvedBase
                let topAlpha: CGFloat = self.isEnabled ? (self.isPressedState ? 0.96 : (self.isHovered ? 0.92 : 0.86)) : 0.40
                let botAlpha: CGFloat = self.isEnabled ? (self.isPressedState ? 1.0 : (self.isHovered ? 0.96 : 0.92)) : 0.42
                self.fallbackGradientLayer.colors = [
                    lighter.withAlphaComponent(topAlpha).cgColor,
                    resolvedBase.withAlphaComponent(botAlpha).cgColor,
                ]
                self.fallbackGradientLayer.opacity = 1.0
                self.fallbackBorderLayer.strokeColor = NSColor.white.withAlphaComponent(self.isEnabled ? 0.34 : 0.22).cgColor
                self.fallbackBorderLayer.opacity = 1.0
                self.tintWashLayer.backgroundColor = self.isPressedState
                    ? NSColor.white.withAlphaComponent(0.14).cgColor
                    : (self.isHovered ? NSColor.white.withAlphaComponent(0.08).cgColor : NSColor.clear.cgColor)
                self.fallbackSurfaceLayer.shadowColor = resolvedBase.cgColor
                self.fallbackSurfaceLayer.shadowOpacity = self.isEnabled ? (self.isHovered ? 0.42 : 0.26) : 0
                self.fallbackSurfaceLayer.shadowRadius = self.isHovered ? 8 : 5
                self.fallbackSurfaceLayer.shadowOffset = .zero

            case .groupItem:
                self.fallbackGradientLayer.colors = [NSColor.clear.cgColor, NSColor.clear.cgColor]
                self.fallbackGradientLayer.opacity = 0
                if self.isActiveTinted || self.state == .on {
                    self.fallbackBorderLayer.strokeColor = ToolboxLiquidHelper.resolvedCGColor(
                        ToolboxGlassTheme.accentBlue.withAlphaComponent(0.35),
                        for: app
                    )
                    self.fallbackBorderLayer.opacity = 1.0
                } else {
                    self.fallbackBorderLayer.opacity = 0
                }
                self.tintWashLayer.backgroundColor = self.hoverWashColor(dark: dark, app: app)
                self.fallbackSurfaceLayer.shadowOpacity = 0

            case .ghost:
                self.fallbackGradientLayer.colors = [NSColor.clear.cgColor, NSColor.clear.cgColor]
                self.fallbackGradientLayer.opacity = 0
                if self.isHovered || self.isPressedState || self.isActiveTinted {
                    self.fallbackBorderLayer.strokeColor = ToolboxLiquidHelper.resolvedCGColor(
                        ToolboxGlassTheme.subtleDivider,
                        for: app
                    )
                    self.fallbackBorderLayer.opacity = self.isEnabled ? 1.0 : 0.45
                } else {
                    self.fallbackBorderLayer.opacity = 0
                }
                self.tintWashLayer.backgroundColor = self.hoverWashColor(dark: dark, app: app)
                self.fallbackSurfaceLayer.shadowOpacity = 0
            }
        }

        if animated {
            CATransaction.begin()
            CATransaction.setAnimationDuration(0.16)
            applyColors()
            CATransaction.commit()
        } else {
            ToolboxLiquidHelper.withoutImplicitActions(applyColors)
        }
    }

    private func hoverWashColor(dark: Bool, app: NSAppearance) -> CGColor {
        if !isEnabled {
            return NSColor.clear.cgColor
        }
        if isActiveTinted || state == .on {
            return ToolboxLiquidHelper.resolvedCGColor(
                ToolboxGlassTheme.accentBlue.withAlphaComponent(isPressedState ? 0.26 : (isHovered ? 0.22 : 0.16)),
                for: app
            )
        }
        if isPressedState {
            return (dark ? NSColor.white.withAlphaComponent(0.18) : NSColor.white.withAlphaComponent(0.55)).cgColor
        }
        if isHovered {
            return (dark ? NSColor.white.withAlphaComponent(0.11) : NSColor.white.withAlphaComponent(0.38)).cgColor
        }
        return NSColor.clear.cgColor
    }

    private func updateSpotlight(at point: NSPoint, visible: Bool) {
        guard bounds.width > 1, bounds.height > 1 else { return }
        let dark = ToolboxGlassTheme.isDark(effectiveAppearance)
        let nx = max(0.0, min(1.0, point.x / bounds.width))
        let ny = max(0.0, min(1.0, point.y / bounds.height))

        let coreAlpha: CGFloat = isPressedState ? (dark ? 0.34 : 0.68) : (dark ? 0.24 : 0.52)
        let midAlpha: CGFloat = coreAlpha * 0.32
        spotlightLayer.colors = [
            NSColor.white.withAlphaComponent(coreAlpha).cgColor,
            NSColor.white.withAlphaComponent(midAlpha).cgColor,
            NSColor.white.withAlphaComponent(0.0).cgColor,
        ]

        CATransaction.begin()
        CATransaction.setAnimationDuration(visible ? 0.06 : 0.20)
        spotlightLayer.opacity = visible ? 1.0 : 0.0
        if visible {
            let rx: CGFloat = isPressedState ? 0.48 : 0.60
            let ry: CGFloat = isPressedState ? 0.72 : 0.88
            spotlightLayer.startPoint = CGPoint(x: nx, y: ny)
            spotlightLayer.endPoint = CGPoint(x: nx + rx, y: ny + ry)
        }
        CATransaction.commit()
    }

    private func applyPressSwell(pressed: Bool, dx: CGFloat, dy: CGFloat) {
        guard let layer, bounds.width > 0, bounds.height > 0 else { return }
        if ToolboxLiquidHelper.reduceMotion {
            return
        }

        let baseSwell: CGFloat = {
            switch variant {
            case .groupItem: return pressed ? 1.04 : 1.0
            case .clear, .tinted, .ghost: return pressed ? 1.07 : 1.0
            }
        }()

        let canPull = isPullEnabled && pressed && (variant != .groupItem)
        let tx = canPull ? max(-14.0, min(14.0, dx * 0.28)) : 0
        let ty = canPull ? max(-8.0, min(8.0, dy * 0.28)) : 0

        let stretchX = baseSwell + (abs(tx) / 14.0) * 0.032
        let stretchY = baseSwell - (abs(tx) / 14.0) * 0.012 + (abs(ty) / 8.0) * 0.022

        let target = ToolboxLiquidHelper.centeredScaleTransform(
            size: bounds.size,
            scaleX: stretchX,
            scaleY: stretchY,
            tx: tx,
            ty: ty
        )

        if abs(dx) < 0.5 && abs(dy) < 0.5 {
            let anim = CABasicAnimation(keyPath: "sublayerTransform")
            anim.fromValue = layer.presentation()?.sublayerTransform ?? layer.sublayerTransform
            anim.toValue = target
            anim.duration = 0.08
            anim.timingFunction = CAMediaTimingFunction(name: .easeOut)
            layer.add(anim, forKey: "toolboxGlassPress")
        }
        ToolboxLiquidHelper.withoutImplicitActions {
            layer.sublayerTransform = target
        }
    }

    private func releasePressSpring() {
        guard let layer, bounds.width > 0, bounds.height > 0 else { return }
        let target = CATransform3DIdentity
        if !ToolboxLiquidHelper.reduceMotion {
            let spring = CASpringAnimation(keyPath: "sublayerTransform")
            spring.fromValue = layer.presentation()?.sublayerTransform ?? layer.sublayerTransform
            spring.toValue = target
            spring.mass = 0.80
            spring.stiffness = 360
            spring.damping = 17.5
            spring.duration = spring.settlingDuration
            layer.add(spring, forKey: "toolboxGlassPress")
        }
        ToolboxLiquidHelper.withoutImplicitActions {
            layer.sublayerTransform = target
        }
    }
}

// MARK: - 5. AppKit 一体化按钮组（ToolboxGlassButtonGroup，对齐 GlassButtonGroup）

/// 将多个按钮收进同一枚液态玻璃胶囊（含 1pt 细分隔线，macOS 26+ 使用 `NSGlassEffectContainerView` 单 Pass 合批）
final class ToolboxGlassButtonGroup: NSView {

    var cornerRadius: CGFloat {
        didSet {
            ToolboxGlass.updateGlass(
                backdrop: backdropView,
                cornerRadius: cornerRadius,
                style: .regular,
                tint: nil,
                interactive: true
            )
        }
    }

    override var mouseDownCanMoveWindow: Bool { false }

    private let batchContainer: ToolboxGlassContainerView
    private let backdropView: NSView
    private let contentHost: NSView
    private let stackView = NSStackView()
    private var dividerViews: [NSView] = []
    private var heightConstraint: NSLayoutConstraint?
    private let barHeight: CGFloat
    private let itemSpacing: CGFloat

    init(items: [NSView], spacing: CGFloat = 0, cornerRadius: CGFloat = 16, height: CGFloat = 32) {
        self.cornerRadius = cornerRadius
        self.barHeight = height
        self.itemSpacing = spacing
        self.batchContainer = ToolboxGlassContainerView(spacing: max(4, spacing))
        let installed = ToolboxGlass.installGlass(
            in: batchContainer.contentHost,
            cornerRadius: cornerRadius,
            style: .clear,
            tint: nil,
            interactive: true
        )
        self.backdropView = installed.backdrop
        self.contentHost = installed.contentHost

        super.init(frame: NSRect(x: 0, y: 0, width: 120, height: height))
        wantsLayer = true

        batchContainer.frame = bounds
        batchContainer.autoresizingMask = [.width, .height]
        addSubview(batchContainer)

        stackView.orientation = .horizontal
        stackView.alignment = .centerY
        stackView.distribution = .fill
        stackView.spacing = spacing
        stackView.edgeInsets = NSEdgeInsets(top: 2, left: 3, bottom: 2, right: 3)
        stackView.translatesAutoresizingMaskIntoConstraints = false
        contentHost.addSubview(stackView)

        NSLayoutConstraint.activate([
            stackView.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor),
            stackView.trailingAnchor.constraint(equalTo: contentHost.trailingAnchor),
            stackView.topAnchor.constraint(equalTo: contentHost.topAnchor),
            stackView.bottomAnchor.constraint(equalTo: contentHost.bottomAnchor),
        ])

        if height > 0 {
            let hc = heightAnchor.constraint(equalToConstant: height)
            hc.priority = .defaultHigh
            hc.isActive = true
            heightConstraint = hc
        }

        setItems(items)
    }

    required init?(coder: NSCoder) { return nil }

    /// 更新组内按钮项并重建 1pt 细分隔线
    func setItems(_ items: [NSView]) {
        for sub in stackView.arrangedSubviews {
            stackView.removeArrangedSubview(sub)
            sub.removeFromSuperview()
        }
        dividerViews.removeAll()

        let dividerHeight = max(12, barHeight - 14)
        for (index, item) in items.enumerated() {
            if index > 0 {
                let divider = NSView()
                divider.wantsLayer = true
                divider.translatesAutoresizingMaskIntoConstraints = false
                NSLayoutConstraint.activate([
                    divider.widthAnchor.constraint(equalToConstant: 1),
                    divider.heightAnchor.constraint(equalToConstant: dividerHeight),
                ])
                dividerViews.append(divider)
                stackView.addArrangedSubview(divider)
            }
            item.translatesAutoresizingMaskIntoConstraints = false
            stackView.addArrangedSubview(item)
            item.heightAnchor.constraint(equalTo: stackView.heightAnchor, constant: -4).isActive = true
        }
        syncDividerColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        syncDividerColors()
    }

    private func syncDividerColors() {
        let cg = ToolboxLiquidHelper.resolvedCGColor(ToolboxGlassTheme.subtleDivider, for: effectiveAppearance)
        ToolboxLiquidHelper.withoutImplicitActions {
            for d in dividerViews {
                d.layer?.backgroundColor = cg
            }
        }
    }
}

// MARK: - 6. AppKit 滑动折射分段器（ToolboxGlassSegmentedControl，对齐 GlassTabs）

/// 带过冲弹簧滑动清透折射透镜的分段选择器
final class ToolboxGlassSegmentedControl: NSView {

    var onSelect: ((Int) -> Void)?
    private(set) var selectedIndex: Int
    override var mouseDownCanMoveWindow: Bool { false }

    private var titles: [String]
    private let barHeight: CGFloat
    private let lensInset: CGFloat = 2.5

    private let trackLayer = CALayer()
    private let lensContainer = NSView()
    private var nativeLensView: NSView?
    private let fallbackLensLayer = CAGradientLayer()
    private let lensBorderLayer = CAShapeLayer()
    private let labelStack = NSStackView()
    private var labels: [NSTextField] = []
    private var isDraggingLens = false

    init(titles: [String], selectedIndex: Int = 0, height: CGFloat = 28) {
        self.titles = titles
        self.barHeight = height
        self.selectedIndex = titles.isEmpty ? 0 : max(0, min(titles.count - 1, selectedIndex))
        super.init(frame: NSRect(x: 0, y: 0, width: max(120, CGFloat(titles.count) * 64), height: height))
        setupViews()
    }

    required init?(coder: NSCoder) { return nil }

    private func setupViews() {
        wantsLayer = true
        layer?.masksToBounds = false

        trackLayer.borderWidth = 0.75
        layer?.addSublayer(trackLayer)

        lensContainer.wantsLayer = true
        lensContainer.layer?.masksToBounds = false
        addSubview(lensContainer)

        if #available(macOS 26.0, *) {
            let glass = AdaptiveNSGlassEffectView(frame: lensContainer.bounds)
            glass.autoresizingMask = [.width, .height]
            glass.style = .clear
            glass.isCapsuleRadius = true
            glass.dynamicTintColor = nil
            ToolboxLiquidHelper.setEffectIsInteractive(glass, interactive: true)
            lensContainer.addSubview(glass)
            nativeLensView = glass
        } else {
            fallbackLensLayer.startPoint = CGPoint(x: 0.5, y: 1.0)
            fallbackLensLayer.endPoint = CGPoint(x: 0.5, y: 0.0)
            fallbackLensLayer.masksToBounds = true
            lensContainer.layer?.addSublayer(fallbackLensLayer)
        }

        lensBorderLayer.fillColor = nil
        lensBorderLayer.lineWidth = 0.85
        lensContainer.layer?.addSublayer(lensBorderLayer)

        labelStack.orientation = .horizontal
        labelStack.distribution = .fillEqually
        labelStack.spacing = 0
        labelStack.frame = bounds
        labelStack.autoresizingMask = [.width, .height]
        addSubview(labelStack)

        let hc = heightAnchor.constraint(equalToConstant: barHeight)
        hc.priority = .defaultHigh
        hc.isActive = true

        rebuildLabels()
        updateColors()
        layoutLens(animated: false)
    }

    override var intrinsicContentSize: NSSize {
        let maxTitleW = labels.map { $0.intrinsicContentSize.width }.max() ?? 42
        let segW = max(56, ceil(maxTitleW + 24))
        return NSSize(width: segW * CGFloat(max(1, titles.count)) + lensInset * 2, height: barHeight)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, alphaValue > 0.01 else { return nil }
        return bounds.contains(convert(point, from: superview)) ? self : nil
    }

    func setTitles(_ newTitles: [String]) {
        titles = newTitles
        selectedIndex = newTitles.isEmpty ? 0 : max(0, min(newTitles.count - 1, selectedIndex))
        rebuildLabels()
        updateColors()
        invalidateIntrinsicContentSize()
        layoutLens(animated: false)
    }

    func setSelectedIndex(_ index: Int, animated: Bool) {
        guard !titles.isEmpty else { return }
        let clamped = max(0, min(titles.count - 1, index))
        selectedIndex = clamped
        updateColors()
        layoutLens(animated: animated)
    }

    private func rebuildLabels() {
        for sub in labelStack.arrangedSubviews {
            labelStack.removeArrangedSubview(sub)
            sub.removeFromSuperview()
        }
        labels.removeAll()
        let fontSize: CGFloat = barHeight < 26 ? 11 : 12
        for title in titles {
            let tf = NSTextField(labelWithString: title)
            tf.alignment = .center
            tf.lineBreakMode = .byTruncatingTail
            tf.font = NSFont.systemFont(ofSize: fontSize, weight: .medium)
            tf.isSelectable = false
            labels.append(tf)
            labelStack.addArrangedSubview(tf)
        }
    }

    override func layout() {
        super.layout()
        let trackR = bounds.height * 0.5
        ToolboxLiquidHelper.withoutImplicitActions {
            trackLayer.frame = bounds
            trackLayer.cornerRadius = trackR
        }
        if !isDraggingLens {
            layoutLens(animated: false)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func frameForSegment(at index: Int) -> NSRect {
        let count = max(1, titles.count)
        let innerW = max(0, bounds.width - lensInset * 2)
        let segW = innerW / CGFloat(count)
        let lensH = max(0, bounds.height - lensInset * 2)
        return NSRect(
            x: lensInset + CGFloat(index) * segW,
            y: lensInset,
            width: segW,
            height: lensH
        )
    }

    private func layoutLens(animated: Bool) {
        guard !titles.isEmpty, bounds.width > lensInset * 2 else { return }
        let targetFrame = frameForSegment(at: selectedIndex)
        let r = targetFrame.height * 0.5

        let anchor = lensContainer.layer?.anchorPoint ?? .zero
        let oldPos = lensContainer.layer?.presentation()?.position
            ?? ToolboxLiquidHelper.layerPosition(for: lensContainer.frame, anchorPoint: anchor)

        ToolboxLiquidHelper.withoutImplicitActions {
            lensContainer.frame = targetFrame
            fallbackLensLayer.frame = lensContainer.bounds
            fallbackLensLayer.cornerRadius = r
            lensBorderLayer.frame = lensContainer.bounds
            let bRect = lensContainer.bounds.insetBy(dx: 0.425, dy: 0.425)
            let br = max(0, r - 0.425)
            lensBorderLayer.path = (bRect.width > 0 && bRect.height > 0)
                ? CGPath(roundedRect: bRect, cornerWidth: br, cornerHeight: br, transform: nil)
                : nil
        }

        if animated && !ToolboxLiquidHelper.reduceMotion, let layer = lensContainer.layer {
            let newPos = ToolboxLiquidHelper.layerPosition(for: targetFrame, anchorPoint: anchor)
            if abs(oldPos.x - newPos.x) > 0.5 {
                let posSpring = CASpringAnimation(keyPath: "position")
                posSpring.fromValue = oldPos
                posSpring.toValue = newPos
                posSpring.mass = 0.85
                posSpring.stiffness = 340
                posSpring.damping = 17.5
                posSpring.duration = posSpring.settlingDuration
                layer.add(posSpring, forKey: "lensSlide")

                let pulse = CASpringAnimation(keyPath: "sublayerTransform")
                pulse.fromValue = ToolboxLiquidHelper.centeredScaleTransform(size: targetFrame.size, scaleX: 1.07, scaleY: 1.07)
                pulse.toValue = CATransform3DIdentity
                pulse.mass = 0.75
                pulse.stiffness = 320
                pulse.damping = 16
                pulse.duration = pulse.settlingDuration
                layer.add(pulse, forKey: "lensSwell")
            }
        }
    }

    private func updateColors() {
        let app = effectiveAppearance
        let dark = ToolboxGlassTheme.isDark(app)
        let fontSize: CGFloat = barHeight < 26 ? 11 : 12

        ToolboxLiquidHelper.withoutImplicitActions {
            trackLayer.backgroundColor = ToolboxLiquidHelper.resolvedCGColor(ToolboxGlassTheme.plainWellFill, for: app)
            trackLayer.borderColor = ToolboxLiquidHelper.resolvedCGColor(ToolboxGlassTheme.subtleDivider, for: app)

            fallbackLensLayer.colors = [
                ToolboxLiquidHelper.resolvedCGColor(ToolboxGlassTheme.clearControlTop, for: app),
                ToolboxLiquidHelper.resolvedCGColor(ToolboxGlassTheme.clearControlBottom, for: app),
            ]

            lensBorderLayer.strokeColor = dark
                ? NSColor.white.withAlphaComponent(0.28).cgColor
                : NSColor.white.withAlphaComponent(0.80).cgColor

            if let l = lensContainer.layer {
                l.shadowColor = NSColor.black.cgColor
                l.shadowOpacity = dark ? 0.30 : 0.12
                l.shadowRadius = 4
                l.shadowOffset = CGSize(width: 0, height: -1)
            }
        }

        for (idx, tf) in labels.enumerated() {
            let active = (idx == selectedIndex)
            tf.font = NSFont.systemFont(ofSize: fontSize, weight: active ? .semibold : .medium)
            tf.textColor = active ? ToolboxGlassTheme.labelPrimary : ToolboxGlassTheme.labelSecondary
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard !titles.isEmpty, let window else { return }
        let startPt = convert(event.locationInWindow, from: nil)
        let count = titles.count
        let innerW = max(1, bounds.width - lensInset * 2)
        let segW = innerW / CGFloat(count)

        func indexFor(x: CGFloat) -> Int {
            let rel = max(0, min(innerW - 0.01, x - lensInset))
            return max(0, min(count - 1, Int(rel / segW)))
        }

        isDraggingLens = true
        if !ToolboxLiquidHelper.reduceMotion {
            ToolboxLiquidHelper.withoutImplicitActions {
                lensContainer.layer?.sublayerTransform = ToolboxLiquidHelper.centeredScaleTransform(
                    size: lensContainer.bounds.size,
                    scaleX: 1.05,
                    scaleY: 1.05
                )
            }
        }

        var latestPt = startPt
        var didDrag = false

        window.trackEvents(
            matching: [.leftMouseDragged, .leftMouseUp],
            timeout: .infinity,
            mode: .eventTracking
        ) { [weak self] nextEvent, stop in
            guard let self, let nextEvent else {
                stop.pointee = true
                return
            }
            let pt = self.convert(nextEvent.locationInWindow, from: nil)
            latestPt = pt
            switch nextEvent.type {
            case .leftMouseDragged:
                if abs(pt.x - startPt.x) > 3 { didDrag = true }
                if didDrag {
                    let minX = self.lensInset
                    let maxX = max(minX, self.bounds.width - self.lensInset - segW)
                    let clampedX = max(minX, min(maxX, pt.x - segW * 0.5))
                    ToolboxLiquidHelper.withoutImplicitActions {
                        self.lensContainer.frame.origin.x = clampedX
                    }
                }
            case .leftMouseUp:
                stop.pointee = true
            default:
                break
            }
        }

        isDraggingLens = false
        let verticalBand = bounds.insetBy(dx: -16, dy: -20)
        if verticalBand.contains(latestPt) || !didDrag {
            let chosen = indexFor(x: latestPt.x)
            let changed = (chosen != selectedIndex)
            setSelectedIndex(chosen, animated: true)
            if changed {
                onSelect?(chosen)
            }
        } else {
            layoutLens(animated: true)
        }

        if let layer = lensContainer.layer {
            let settle = CASpringAnimation(keyPath: "sublayerTransform")
            settle.fromValue = layer.presentation()?.sublayerTransform ?? layer.sublayerTransform
            settle.toValue = CATransform3DIdentity
            settle.mass = 0.75
            settle.stiffness = 340
            settle.damping = 17
            settle.duration = settle.settlingDuration
            if !ToolboxLiquidHelper.reduceMotion {
                layer.add(settle, forKey: "lensSwell")
            }
            ToolboxLiquidHelper.withoutImplicitActions {
                layer.sublayerTransform = CATransform3DIdentity
            }
        }
    }
}

// MARK: - 7. AppKit 液态玻璃开关（ToolboxGlassSwitch，对齐 docs/switch）

/// 静止时纯白实体旋钮，按住/拖动/跨越瞬间膨胀 1.55× 为清透折射玻璃透镜，松手带 0.3 物理过冲回弹
final class ToolboxGlassSwitch: NSView {

    enum Size: Equatable, Sendable {
        case regular
        case compact
        case mini

        var dimensions: NSSize {
            switch self {
            case .regular: return NSSize(width: 56, height: 30)
            case .compact: return NSSize(width: 44, height: 24)
            case .mini: return NSSize(width: 38, height: 20)
            }
        }

        fileprivate var knobSize: NSSize {
            switch self {
            case .regular: return NSSize(width: 34, height: 24)
            case .compact: return NSSize(width: 26, height: 19)
            case .mini: return NSSize(width: 22, height: 16)
            }
        }

        fileprivate var padding: CGFloat {
            switch self {
            case .regular: return 3.0
            case .compact: return 2.5
            case .mini: return 2.0
            }
        }
    }

    var isOn: Bool {
        didSet {
            if oldValue != isOn {
                syncVisuals(progress: isOn ? 1 : 0, lensActive: false, animated: !isSuppressingDidSetAnimation)
            }
        }
    }

    var tintColor: NSColor {
        didSet {
            syncVisuals(progress: isOn ? 1 : 0, lensActive: false, animated: false)
        }
    }

    var isEnabled: Bool = true {
        didSet {
            alphaValue = isEnabled ? 1.0 : 0.45
        }
    }

    var onToggle: ((Bool) -> Void)?
    override var mouseDownCanMoveWindow: Bool { false }

    private let sizePreset: Size
    private var isSuppressingDidSetAnimation = false

    private let trackView = NSView()
    private let trackBorderLayer = CAShapeLayer()
    private let knobContainer = NSView()
    private let solidKnobLayer = CALayer()
    private var nativeGlassKnob: NSView?
    private let fallbackLensLayer = CAGradientLayer()
    private let lensRimLayer = CAShapeLayer()

    init(
        isOn: Bool = false,
        tintColor: NSColor = ToolboxGlassTheme.switchGreen,
        size: Size = .compact
    ) {
        self.isOn = isOn
        self.tintColor = tintColor
        self.sizePreset = size
        super.init(frame: NSRect(origin: .zero, size: size.dimensions))
        setupViews()
    }

    override init(frame frameRect: NSRect) {
        self.isOn = false
        self.tintColor = ToolboxGlassTheme.switchGreen
        self.sizePreset = .compact
        super.init(frame: frameRect.size == .zero ? NSRect(origin: .zero, size: Size.compact.dimensions) : frameRect)
        setupViews()
    }

    required init?(coder: NSCoder) { return nil }

    func setOn(_ on: Bool, animated: Bool) {
        isSuppressingDidSetAnimation = true
        isOn = on
        isSuppressingDidSetAnimation = false
        syncVisuals(progress: on ? 1 : 0, lensActive: false, animated: animated)
    }

    override var intrinsicContentSize: NSSize {
        sizePreset.dimensions
    }

    private func setupViews() {
        wantsLayer = true
        layer?.masksToBounds = false

        setContentHuggingPriority(.required, for: .horizontal)
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .vertical)

        let dims = sizePreset.dimensions
        let knobSz = sizePreset.knobSize

        trackView.frame = NSRect(origin: .zero, size: dims)
        trackView.wantsLayer = true
        trackView.layer?.cornerRadius = dims.height * 0.5
        trackView.layer?.masksToBounds = true
        trackBorderLayer.fillColor = nil
        trackBorderLayer.lineWidth = 0.65
        trackView.layer?.addSublayer(trackBorderLayer)
        addSubview(trackView)

        knobContainer.frame = knobFrame(forProgress: isOn ? 1 : 0)
        knobContainer.wantsLayer = true
        knobContainer.layer?.masksToBounds = false
        addSubview(knobContainer)

        solidKnobLayer.frame = NSRect(origin: .zero, size: knobSz)
        solidKnobLayer.cornerRadius = knobSz.height * 0.5
        solidKnobLayer.backgroundColor = NSColor.white.cgColor
        solidKnobLayer.shadowColor = NSColor.black.cgColor
        solidKnobLayer.shadowOpacity = 0.20
        solidKnobLayer.shadowRadius = 2.8
        solidKnobLayer.shadowOffset = CGSize(width: 0, height: -1)
        knobContainer.layer?.addSublayer(solidKnobLayer)

        if #available(macOS 26.0, *) {
            let glass = AdaptiveNSGlassEffectView(frame: NSRect(origin: .zero, size: knobSz))
            glass.style = .clear
            glass.cornerRadius = knobSz.height * 0.5
            glass.tintColor = nil
            ToolboxLiquidHelper.setEffectIsInteractive(glass, interactive: true)
            glass.alphaValue = 0
            knobContainer.addSubview(glass)
            nativeGlassKnob = glass
        } else {
            fallbackLensLayer.frame = NSRect(origin: .zero, size: knobSz)
            fallbackLensLayer.cornerRadius = knobSz.height * 0.5
            fallbackLensLayer.startPoint = CGPoint(x: 0.5, y: 1.0)
            fallbackLensLayer.endPoint = CGPoint(x: 0.5, y: 0.0)
            fallbackLensLayer.colors = [
                NSColor.white.withAlphaComponent(0.45).cgColor,
                NSColor.white.withAlphaComponent(0.18).cgColor,
                NSColor.white.withAlphaComponent(0.32).cgColor,
            ]
            fallbackLensLayer.opacity = 0
            knobContainer.layer?.addSublayer(fallbackLensLayer)
        }

        lensRimLayer.frame = NSRect(origin: .zero, size: knobSz)
        lensRimLayer.fillColor = nil
        lensRimLayer.strokeColor = NSColor.white.withAlphaComponent(0.85).cgColor
        lensRimLayer.lineWidth = 1.0
        let rimRect = NSRect(origin: .zero, size: knobSz).insetBy(dx: 0.5, dy: 0.5)
        let rimR = max(0, knobSz.height * 0.5 - 0.5)
        lensRimLayer.path = CGPath(roundedRect: rimRect, cornerWidth: rimR, cornerHeight: rimR, transform: nil)
        lensRimLayer.opacity = 0
        knobContainer.layer?.addSublayer(lensRimLayer)

        syncVisuals(progress: isOn ? 1 : 0, lensActive: false, animated: false)
    }

    override func layout() {
        super.layout()
        let dims = sizePreset.dimensions
        let originX = (bounds.width - dims.width) * 0.5
        let originY = (bounds.height - dims.height) * 0.5
        trackView.frame = NSRect(origin: CGPoint(x: originX, y: originY), size: dims)
        trackBorderLayer.frame = trackView.bounds
        let bRect = trackView.bounds.insetBy(dx: 0.325, dy: 0.325)
        let br = max(0, dims.height * 0.5 - 0.325)
        trackBorderLayer.path = CGPath(roundedRect: bRect, cornerWidth: br, cornerHeight: br, transform: nil)
        if !isTrackingDrag {
            knobContainer.frame = knobFrame(forProgress: isOn ? 1 : 0)
        }
    }

    private var isTrackingDrag = false

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        syncVisuals(progress: isOn ? 1 : 0, lensActive: false, animated: false)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, alphaValue > 0.01 else { return nil }
        return bounds.contains(convert(point, from: superview)) ? self : nil
    }

    private func knobFrame(forProgress progress: CGFloat) -> NSRect {
        let p = max(0, min(1, progress))
        let dims = sizePreset.dimensions
        let knobSz = sizePreset.knobSize
        let pad = sizePreset.padding
        let travel = max(0, dims.width - knobSz.width - pad * 2)
        let originX = (bounds.width - dims.width) * 0.5 + pad + travel * p
        let originY = (bounds.height - dims.height) * 0.5 + (dims.height - knobSz.height) * 0.5
        return NSRect(origin: CGPoint(x: originX, y: originY), size: knobSz)
    }

    private func blendedTrackColor(progress: CGFloat) -> CGColor {
        let p = max(0, min(1, progress))
        let app = effectiveAppearance
        let off = ToolboxLiquidHelper.resolvedColor(ToolboxGlassTheme.trackOffFill, for: app)
        let on = ToolboxLiquidHelper.resolvedColor(tintColor, for: app)
        if p <= 0.001 { return off.cgColor }
        if p >= 0.999 { return on.cgColor }
        return (off.blended(withFraction: p, of: on) ?? on).cgColor
    }

    private func syncVisuals(progress: CGFloat, lensActive: Bool, animated: Bool, overshootRelease: Bool = false) {
        let app = effectiveAppearance
        let targetFrame = knobFrame(forProgress: progress)
        let anchor = knobContainer.layer?.anchorPoint ?? .zero
        let targetPos = ToolboxLiquidHelper.layerPosition(for: targetFrame, anchorPoint: anchor)
        let prevPos = knobContainer.layer?.presentation()?.position
            ?? ToolboxLiquidHelper.layerPosition(for: knobContainer.frame, anchorPoint: anchor)

        let reduce = ToolboxLiquidHelper.reduceMotion
        let targetScale: CGFloat = lensActive ? (reduce ? 1.06 : 1.55) : 1.0
        let targetTransform = ToolboxLiquidHelper.centeredScaleTransform(
            size: sizePreset.knobSize,
            scaleX: targetScale,
            scaleY: targetScale
        )

        if animated && !reduce, let knobLayer = knobContainer.layer {
            if abs(prevPos.x - targetPos.x) > 0.5 {
                let posSpring = CASpringAnimation(keyPath: "position")
                posSpring.fromValue = prevPos
                posSpring.toValue = targetPos
                posSpring.mass = 0.80
                posSpring.stiffness = overshootRelease ? 300 : 380
                posSpring.damping = overshootRelease ? 13.5 : 22
                posSpring.duration = posSpring.settlingDuration
                knobLayer.add(posSpring, forKey: "knobMove")
            }

            let scaleSpring = CASpringAnimation(keyPath: "sublayerTransform")
            scaleSpring.fromValue = knobLayer.presentation()?.sublayerTransform ?? knobLayer.sublayerTransform
            scaleSpring.toValue = targetTransform
            scaleSpring.mass = 0.80
            scaleSpring.stiffness = overshootRelease ? 310 : 420
            scaleSpring.damping = overshootRelease ? 13.2 : 22
            scaleSpring.duration = scaleSpring.settlingDuration
            knobLayer.add(scaleSpring, forKey: "knobLensScale")
        }

        ToolboxLiquidHelper.withoutImplicitActions {
            knobContainer.frame = targetFrame
            knobContainer.layer?.sublayerTransform = targetTransform
        }

        let applyColors = {
            self.trackView.layer?.backgroundColor = self.blendedTrackColor(progress: progress)
            self.trackBorderLayer.strokeColor = ToolboxLiquidHelper.resolvedCGColor(
                ToolboxGlassTheme.subtleDivider,
                for: app
            )
            self.solidKnobLayer.opacity = lensActive ? 0.14 : 1.0
            self.nativeGlassKnob?.alphaValue = lensActive ? 1.0 : 0.0
            self.fallbackLensLayer.opacity = lensActive ? 1.0 : 0.0
            self.lensRimLayer.opacity = lensActive ? 1.0 : 0.0
        }

        if animated {
            CATransaction.begin()
            CATransaction.setAnimationDuration(lensActive ? 0.12 : 0.20)
            applyColors()
            CATransaction.commit()
        } else {
            ToolboxLiquidHelper.withoutImplicitActions(applyColors)
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled, let window else { return }
        let startPt = convert(event.locationInWindow, from: nil)
        let dims = sizePreset.dimensions
        let knobSz = sizePreset.knobSize
        let travel = max(1, dims.width - knobSz.width - sizePreset.padding * 2)
        let initialProgress: CGFloat = isOn ? 1.0 : 0.0

        var currentProgress = initialProgress
        var didDrag = false
        isTrackingDrag = true
        defer { isTrackingDrag = false }

        syncVisuals(progress: currentProgress, lensActive: true, animated: true)

        window.trackEvents(
            matching: [.leftMouseDragged, .leftMouseUp],
            timeout: .infinity,
            mode: .eventTracking
        ) { [weak self] nextEvent, stop in
            guard let self, let nextEvent else {
                stop.pointee = true
                return
            }
            let pt = self.convert(nextEvent.locationInWindow, from: nil)
            let dx = pt.x - startPt.x
            switch nextEvent.type {
            case .leftMouseDragged:
                if abs(dx) > 2.5 { didDrag = true }
                if didDrag {
                    currentProgress = max(0, min(1, initialProgress + dx / travel))
                    self.syncVisuals(progress: currentProgress, lensActive: true, animated: false)
                }
            case .leftMouseUp:
                stop.pointee = true
            default:
                break
            }
        }

        let targetOn = didDrag ? (currentProgress >= 0.5) : !isOn
        let changed = (targetOn != isOn)
        isSuppressingDidSetAnimation = true
        isOn = targetOn
        isSuppressingDidSetAnimation = false

        syncVisuals(progress: targetOn ? 1 : 0, lensActive: false, animated: true, overshootRelease: true)
        if changed {
            onToggle?(targetOn)
        }
    }

    // MARK: 无障碍支持

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .checkBox }
    override func accessibilitySubrole() -> NSAccessibility.Subrole? { .switch }
    override func accessibilityValue() -> Any? { isOn ? 1 : 0 }

    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        let next = !isOn
        setOn(next, animated: true)
        onToggle?(next)
        return true
    }
}

// MARK: - 8. SwiftUI 液态玻璃背景与内衬容器

/// SwiftUI 通用原生液态玻璃背景桥接（幂等轻量 `updateNSView`，自适应系统外观）
struct ToolboxGlassBackdrop: NSViewRepresentable {

    var cornerRadius: CGFloat
    var style: ToolboxGlassStyle
    var tint: NSColor?
    var interactive: Bool

    init(
        cornerRadius: CGFloat = 16,
        style: ToolboxGlassStyle = .regular,
        tint: NSColor? = nil,
        interactive: Bool = false
    ) {
        self.cornerRadius = cornerRadius
        self.style = style
        self.tint = tint
        self.interactive = interactive
    }

    final class Coordinator {
        var backdropView: NSView?
        var lastCornerRadius: CGFloat = -999
        var lastStyle: ToolboxGlassStyle?
        var lastTint: NSColor?
        var lastInteractive: Bool = false
        var lastColorScheme: ColorScheme?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        container.wantsLayer = true
        let installed = ToolboxGlass.installGlass(
            in: container,
            cornerRadius: cornerRadius,
            style: style,
            tint: tint,
            interactive: interactive
        )
        let coord = context.coordinator
        coord.backdropView = installed.backdrop
        coord.lastCornerRadius = cornerRadius
        coord.lastStyle = style
        coord.lastTint = tint
        coord.lastInteractive = interactive
        coord.lastColorScheme = context.environment.colorScheme
        return container
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        let coord = context.coordinator
        let currentScheme = context.environment.colorScheme
        let schemeChanged = (coord.lastColorScheme != currentScheme)
        let tintChanged = !(coord.lastTint === tint || coord.lastTint == tint)
        let propChanged = abs(coord.lastCornerRadius - cornerRadius) > 0.1
            || coord.lastStyle != style
            || tintChanged
            || coord.lastInteractive != interactive

        guard propChanged || schemeChanged, let backdrop = coord.backdropView else {
            return
        }

        ToolboxGlass.updateGlass(
            backdrop: backdrop,
            cornerRadius: cornerRadius,
            style: style,
            tint: tint,
            interactive: interactive
        )
        coord.lastCornerRadius = cornerRadius
        coord.lastStyle = style
        coord.lastTint = tint
        coord.lastInteractive = interactive
        coord.lastColorScheme = currentScheme
    }
}

extension View {
    /// 为任意 SwiftUI 视图附加全明暗自适应 Apple Liquid Glass 背景
    func toolboxGlassBackground(
        cornerRadius: CGFloat = 16,
        style: ToolboxGlassStyle = .regular,
        tint: NSColor? = nil,
        interactive: Bool = false
    ) -> some View {
        background(
            ToolboxGlassBackdrop(
                cornerRadius: cornerRadius,
                style: style,
                tint: tint,
                interactive: interactive
            )
        )
    }
}

/// 对应 `layout.md` 的「plain panels」安静内衬容器（`plainWellFill` + `0.75pt subtleDivider` 圆角边框）
struct ToolboxPlainWell<Content: View>: View {
    private let cornerRadius: CGFloat
    private let content: Content
    @Environment(\.colorScheme) private var colorScheme

    init(cornerRadius: CGFloat = 12, @ViewBuilder content: () -> Content) {
        self.cornerRadius = cornerRadius
        self.content = content()
    }

    var body: some View {
        let topEdge = colorScheme == .dark ? Color.white.opacity(0.14) : Color.white.opacity(0.68)
        let bottomEdge = colorScheme == .dark ? Color.white.opacity(0.03) : Color.white.opacity(0.18)
        content
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(ToolboxGlassTheme.swiftUIPlainWellFill)
                    .overlay(
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .strokeBorder(
                                LinearGradient(
                                    colors: [
                                        topEdge,
                                        ToolboxGlassTheme.swiftUISubtleDivider,
                                        bottomEdge,
                                    ],
                                    startPoint: .top,
                                    endPoint: .bottom
                                ),
                                lineWidth: 0.75
                            )
                    )
            )
    }
}

// MARK: - 9. SwiftUI 液态玻璃开关（ToolboxGlassToggle，对齐 docs/switch）

/// 按住/拖动期间呈现的纯光学水滴折射透镜层（零嵌套 NSGlassEffectView，避免 macOS 27 DesignLibrary 栈溢出）
private struct ToolboxGlassLensOpticalOverlay: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Capsule(style: .continuous)
            .fill(
                LinearGradient(
                    colors: colorScheme == .dark
                        ? [Color.white.opacity(0.42), Color.white.opacity(0.14), Color.white.opacity(0.24)]
                        : [Color.white.opacity(0.76), Color.white.opacity(0.22), Color.white.opacity(0.46)],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
            .overlay(
                Capsule(style: .continuous)
                    .fill(
                        RadialGradient(
                            colors: [Color.white.opacity(colorScheme == .dark ? 0.34 : 0.48), Color.white.opacity(0.0)],
                            center: .top,
                            startRadius: 0.5,
                            endRadius: 20
                        )
                    )
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: colorScheme == .dark
                                ? [Color.white.opacity(0.52), Color.white.opacity(0.20), Color.black.opacity(0.22)]
                                : [Color.white.opacity(0.95), Color.white.opacity(0.42), Color.black.opacity(0.08)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 1.0
                    )
            )
            .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.34 : 0.16), radius: 5, x: 0, y: 2)
    }
}

/// SwiftUI 版液态玻璃开关：支持轻点翻转 + 旋钮横滑拖动 + 按住膨胀 1.55× 折射透镜 + 物理过冲回弹
struct ToolboxGlassToggle: View {

    enum Size: Equatable, Sendable {
        case regular
        case compact
        case mini

        fileprivate var trackWidth: CGFloat {
            switch self {
            case .regular: return 56
            case .compact: return 44
            case .mini: return 38
            }
        }

        fileprivate var trackHeight: CGFloat {
            switch self {
            case .regular: return 30
            case .compact: return 24
            case .mini: return 20
            }
        }

        fileprivate var knobWidth: CGFloat {
            switch self {
            case .regular: return 34
            case .compact: return 26
            case .mini: return 22
            }
        }

        fileprivate var knobHeight: CGFloat {
            switch self {
            case .regular: return 24
            case .compact: return 19
            case .mini: return 16
            }
        }

        fileprivate var padding: CGFloat {
            switch self {
            case .regular: return 3.0
            case .compact: return 2.5
            case .mini: return 2.0
            }
        }
    }

    @Binding var isOn: Bool
    var tint: Color
    var size: Size

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled

    @State private var isPressed = false
    @State private var isDragging = false
    @State private var dragProgress: CGFloat?

    init(
        isOn: Binding<Bool>,
        tint: Color = ToolboxGlassTheme.swiftUISwitchGreen,
        size: Size = .compact
    ) {
        self._isOn = isOn
        self.tint = tint
        self.size = size
    }

    var body: some View {
        let trackW = size.trackWidth
        let trackH = size.trackHeight
        let knobW = size.knobWidth
        let knobH = size.knobHeight
        let travel = max(1, trackW - knobW - size.padding * 2)
        let progress = dragProgress ?? (isOn ? 1.0 : 0.0)
        let lensActive = isPressed || isDragging
        let knobScale: CGFloat = lensActive ? (reduceMotion ? 1.06 : 1.55) : 1.0
        let knobOffsetX = -travel * 0.5 + progress * travel

        ZStack {
            // 轨道底色：off 态与激活色调实时平滑交叉渐变
            ZStack {
                Capsule(style: .continuous)
                    .fill(ToolboxGlassTheme.swiftUITrackOffFill)
                Capsule(style: .continuous)
                    .fill(tint)
                    .opacity(progress)
                Capsule(style: .continuous)
                    .strokeBorder(ToolboxGlassTheme.swiftUISubtleDivider, lineWidth: 0.65)
            }
            .frame(width: trackW, height: trackH)

            // 旋钮与按压/滑动期间 1.55× 折射玻璃透镜
            ZStack {
                Capsule(style: .continuous)
                    .fill(Color.white)
                    .opacity(lensActive ? 0.16 : 1.0)
                    .shadow(color: Color.black.opacity(0.18), radius: 2.5, x: 0, y: 1)

                if lensActive {
                    ToolboxGlassLensOpticalOverlay()
                        .allowsHitTesting(false)
                }
            }
            .frame(width: knobW, height: knobH)
            .scaleEffect(knobScale)
            .offset(x: knobOffsetX)
            .animation(
                reduceMotion ? .easeOut(duration: 0.12) : .spring(response: 0.22, dampingFraction: 0.72),
                value: isPressed
            )
            .animation(
                reduceMotion ? .easeOut(duration: 0.14) : .spring(response: 0.34, dampingFraction: 0.62),
                value: isOn
            )
        }
        .frame(width: trackW, height: trackH)
        .contentShape(Capsule(style: .continuous))
        .opacity(isEnabled ? 1.0 : 0.45)
        .gesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .local)
                .onChanged { value in
                    guard isEnabled else { return }
                    if !isPressed { isPressed = true }
                    if abs(value.translation.width) > 2.5 {
                        isDragging = true
                    }
                    if isDragging {
                        let base: CGFloat = isOn ? 1.0 : 0.0
                        dragProgress = min(1.0, max(0.0, base + value.translation.width / travel))
                    }
                }
                .onEnded { _ in
                    guard isEnabled else { return }
                    let finalProgress = dragProgress ?? (isOn ? 1.0 : 0.0)
                    let target = isDragging ? (finalProgress >= 0.5) : !isOn
                    let spring: Animation = reduceMotion
                        ? .easeOut(duration: 0.14)
                        : .spring(response: 0.34, dampingFraction: 0.62)
                    withAnimation(spring) {
                        isPressed = false
                        isDragging = false
                        dragProgress = nil
                        if isOn != target {
                            isOn = target
                        }
                    }
                }
        )
        .accessibilityElement(children: .ignore)
        .accessibilityValue(isOn ? "已开启" : "已关闭")
        .accessibilityAddTraits(.isToggle)
        .accessibilityAction {
            guard isEnabled else { return }
            let spring: Animation = reduceMotion
                ? .easeOut(duration: 0.14)
                : .spring(response: 0.34, dampingFraction: 0.62)
            withAnimation(spring) {
                isOn.toggle()
            }
        }
    }
}

// MARK: - 10. SwiftUI 液态玻璃按钮样式（ToolboxGlassButtonStyle，对齐 docs/button）

/// SwiftUI 液态玻璃按钮样式：支持按压 swell(1.06×) + 拖拽 pull，并区分标准玻璃与超轻量 `.subtle`（长列表零 GPU 负担）
struct ToolboxGlassButtonStyle: ButtonStyle {

    enum Role: Equatable {
        case clear
        case tinted(Color)
        case groupItem
        case subtle
    }

    var role: Role
    var cornerRadius: CGFloat?
    var pullEnabled: Bool
    var isActive: Bool

    init(
        role: Role = .clear,
        cornerRadius: CGFloat? = nil,
        pullEnabled: Bool = true,
        isActive: Bool = false
    ) {
        self.role = role
        self.cornerRadius = cornerRadius
        self.pullEnabled = pullEnabled
        self.isActive = isActive
    }

    func makeBody(configuration: Configuration) -> some View {
        ButtonBodyView(
            configuration: configuration,
            role: role,
            cornerRadius: cornerRadius,
            pullEnabled: pullEnabled,
            isActive: isActive
        )
    }

    private struct ButtonBodyView: View {
        let configuration: Configuration
        let role: Role
        let cornerRadius: CGFloat?
        let pullEnabled: Bool
        let isActive: Bool

        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.colorScheme) private var colorScheme

        @State private var isHovered = false
        @State private var pullOffset: CGSize = .zero

        var body: some View {
            let pressed = configuration.isPressed && isEnabled
            let canPull = pullEnabled && !reduceMotion && (role == .clear || isTintedRole)
            let targetScale: CGFloat = {
                guard pressed, !reduceMotion else { return 1.0 }
                switch role {
                case .clear, .tinted: return 1.06
                case .groupItem: return 1.04
                case .subtle: return 1.03
                }
            }()

            let baseContent = configuration.label
                .foregroundColor(defaultForeground)
                .background(backgroundLayer(pressed: pressed))
                .overlay(hoverWashLayer(pressed: pressed))
                .scaleEffect(targetScale)
                .offset(canPull ? pullOffset : .zero)
                .opacity(isEnabled ? 1.0 : 0.48)
                .onHover { hovering in
                    isHovered = hovering
                }
                .animation(
                    reduceMotion ? .easeOut(duration: 0.1) : .spring(response: 0.26, dampingFraction: 0.68),
                    value: pressed
                )
                .animation(.easeOut(duration: 0.14), value: isHovered)

            if canPull {
                baseContent.simultaneousGesture(
                    DragGesture(minimumDistance: 4)
                        .onChanged { value in
                            let tx = max(-10, min(10, value.translation.width * 0.25))
                            let ty = max(-6, min(6, value.translation.height * 0.25))
                            pullOffset = CGSize(width: tx, height: ty)
                        }
                        .onEnded { _ in
                            withAnimation(.spring(response: 0.32, dampingFraction: 0.58)) {
                                pullOffset = .zero
                            }
                        }
                )
            } else {
                baseContent
            }
        }

        private var isTintedRole: Bool {
            if case .tinted = role { return true }
            return false
        }

        private var defaultForeground: Color {
            switch role {
            case .tinted:
                return .white
            case .clear, .groupItem, .subtle:
                return isActive ? ToolboxGlassTheme.swiftUIAccentBlue : ToolboxGlassTheme.swiftUILabelPrimary
            }
        }

        @ViewBuilder
        private func backgroundLayer(pressed: Bool) -> some View {
            switch role {
            case .clear:
                shapeFill(
                    isActive
                        ? ToolboxGlassTheme.swiftUIAccentBlue.opacity(colorScheme == .dark ? 0.30 : 0.22)
                        : Color.clear
                )
                .background(
                    shapeFill(
                        LinearGradient(
                            colors: colorScheme == .dark
                                ? [Color.white.opacity(pressed ? 0.24 : 0.16), Color.white.opacity(pressed ? 0.10 : 0.06)]
                                : [Color.white.opacity(pressed ? 0.72 : 0.58), Color.white.opacity(pressed ? 0.32 : 0.20)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                )
                .overlay(
                    shapeBorder(
                        LinearGradient(
                            colors: colorScheme == .dark
                                ? [Color.white.opacity(0.42), ToolboxGlassTheme.swiftUIClearControlBorder, Color.white.opacity(0.12)]
                                : [Color.white.opacity(0.92), ToolboxGlassTheme.swiftUIClearControlBorder, Color.black.opacity(0.08)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.85
                    )
                )
                .shadow(
                    color: Color.black.opacity(colorScheme == .dark ? 0.26 : 0.08),
                    radius: pressed ? 1.5 : 3,
                    x: 0,
                    y: pressed ? 0.5 : 1.2
                )

            case .tinted(let color):
                shapeFill(
                    LinearGradient(
                        colors: [
                            color.opacity(pressed ? 0.90 : 0.80),
                            color.opacity(pressed ? 0.98 : 0.92),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .overlay(
                    shapeFill(
                        LinearGradient(
                            colors: [Color.white.opacity(0.16), Color.white.opacity(0.0)],
                            startPoint: .top,
                            endPoint: .center
                        )
                    )
                )
                .overlay(
                    shapeBorder(
                        LinearGradient(
                            colors: [Color.white.opacity(0.55), Color.white.opacity(0.18)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.85
                    )
                )
                .shadow(
                    color: color.opacity(colorScheme == .dark ? 0.38 : 0.28),
                    radius: pressed ? 2 : 4,
                    x: 0,
                    y: pressed ? 0.5 : 1.5
                )

            case .groupItem:
                shapeFill(
                    isActive
                        ? ToolboxGlassTheme.swiftUIAccentBlue.opacity(0.18)
                        : (isHovered ? hoverFillColor : Color.clear)
                )

            case .subtle:
                shapeFill(
                    isActive
                        ? ToolboxGlassTheme.swiftUIAccentBlue.opacity(0.16)
                        : (pressed ? pressedFillColor : (isHovered ? hoverFillColor : Color.clear))
                )
                .overlay(
                    shapeBorder(
                        isActive
                            ? ToolboxGlassTheme.swiftUIAccentBlue.opacity(0.36)
                            : (isHovered ? ToolboxGlassTheme.swiftUISubtleDivider : Color.clear),
                        lineWidth: 0.75
                    )
                )
            }
        }

        @ViewBuilder
        private func hoverWashLayer(pressed: Bool) -> some View {
            if role == .clear || isTintedRole {
                shapeFill(
                    pressed
                        ? Color.white.opacity(colorScheme == .dark ? 0.16 : 0.34)
                        : (isHovered ? Color.white.opacity(colorScheme == .dark ? 0.08 : 0.20) : Color.clear)
                )
                .allowsHitTesting(false)
            }
        }

        private var hoverFillColor: Color {
            colorScheme == .dark ? Color.white.opacity(0.10) : Color(red: 17 / 255, green: 22 / 255, blue: 32 / 255).opacity(0.06)
        }

        private var pressedFillColor: Color {
            colorScheme == .dark ? Color.white.opacity(0.16) : Color(red: 17 / 255, green: 22 / 255, blue: 32 / 255).opacity(0.10)
        }

        @ViewBuilder
        private func shapeFill<S: ShapeStyle>(_ fill: S) -> some View {
            if let cornerRadius {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).fill(fill)
            } else {
                Capsule(style: .continuous).fill(fill)
            }
        }

        @ViewBuilder
        private func shapeBorder<S: ShapeStyle>(_ stroke: S, lineWidth: CGFloat) -> some View {
            if let cornerRadius {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).strokeBorder(stroke, lineWidth: lineWidth)
            } else {
                Capsule(style: .continuous).strokeBorder(stroke, lineWidth: lineWidth)
            }
        }
    }
}

extension ButtonStyle where Self == ToolboxGlassButtonStyle {
    /// 快捷调用液态玻璃按钮样式
    static func toolboxGlass(
        _ role: ToolboxGlassButtonStyle.Role = .clear,
        cornerRadius: CGFloat? = nil,
        pullEnabled: Bool = true,
        isActive: Bool = false
    ) -> ToolboxGlassButtonStyle {
        ToolboxGlassButtonStyle(
            role: role,
            cornerRadius: cornerRadius,
            pullEnabled: pullEnabled,
            isActive: isActive
        )
    }
}

// MARK: - 11. SwiftUI 滑动折射页签（ToolboxGlassTabs，对齐 GlassTabs）

/// SwiftUI 版滑动折射玻璃透镜页签：仅透镜使用 `@Namespace` + `matchedGeometryEffect` 物理平滑过渡
struct ToolboxGlassTabs<T: Hashable>: View {

    private let items: [(T, String)]
    @Binding private var selection: T
    private let height: CGFloat
    private let animated: Bool

    @Namespace private var lensNamespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    init(items: [(T, String)], selection: Binding<T>, height: CGFloat = 30, animated: Bool = true) {
        self.items = items
        self._selection = selection
        self.height = height
        self.animated = animated
    }

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Array(items.enumerated()), id: \.element.0) { _, item in
                let isSelected = (item.0 == selection)
                Button {
                    if animated {
                        selection = item.0
                    } else {
                        var txn = Transaction()
                        txn.disablesAnimations = true
                        txn.animation = nil
                        withTransaction(txn) {
                            selection = item.0
                        }
                    }
                } label: {
                    Text(item.1)
                        .font(.system(size: height < 26 ? 11 : 12, weight: isSelected ? .semibold : .medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .foregroundColor(isSelected ? ToolboxGlassTheme.swiftUILabelPrimary : ToolboxGlassTheme.swiftUILabelSecondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .contentShape(Capsule(style: .continuous))
                        .background {
                            if isSelected {
                                if animated {
                                    lensPill()
                                        .matchedGeometryEffect(id: "toolboxGlassTabLens", in: lensNamespace)
                                } else {
                                    lensPill()
                                }
                            }
                        }
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2.5)
        .frame(height: height)
        .background(
            Capsule(style: .continuous)
                .fill(ToolboxGlassTheme.swiftUIPlainWellFill)
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(ToolboxGlassTheme.swiftUISubtleDivider, lineWidth: 0.75)
                )
        )
        .animation(
            (animated && !reduceMotion) ? .spring(response: 0.34, dampingFraction: 0.72) : nil,
            value: selection
        )
        .transaction { txn in
            if !animated {
                txn.animation = nil
                txn.disablesAnimations = true
            }
        }
    }

    private func lensPill() -> some View {
        Capsule(style: .continuous)
            .fill(
                LinearGradient(
                    colors: colorScheme == .dark
                        ? [Color.white.opacity(0.22), Color.white.opacity(0.10)]
                        : [Color.white.opacity(0.88), Color.white.opacity(0.56)],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: colorScheme == .dark
                                ? [Color.white.opacity(0.48), Color.white.opacity(0.14)]
                                : [Color.white.opacity(0.95), Color.black.opacity(0.08)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.85
                    )
            )
            .shadow(
                color: Color.black.opacity(colorScheme == .dark ? 0.30 : 0.12),
                radius: 4,
                x: 0,
                y: 1.5
            )
    }
}
