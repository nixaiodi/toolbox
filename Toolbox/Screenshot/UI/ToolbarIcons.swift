import AppKit

/// 工具栏矢量图标：代码绘制（2026-08-26 UI 统一：细线描边语言）。
/// 统一规格：线宽 1.7pt 圆头圆角、内容域 12pt（18pt 画布内缩 3）、描边为主 + 小面积实心点缀；
/// 不依赖 SF Symbols 可用性、不依赖字体内特殊字形——永不缺字，七工具 + 四个子模式态同一语言。
enum ToolbarIcons {

    /// 统一线宽
    private static let stroke: CGFloat = 1.7

    /// 生成 18pt 图标
    private static func draw(_ body: @escaping (NSRect) -> Void) -> NSImage {
        let img = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
            // F4-10b：图标色用标签色（浅色外观=黑，深色外观=白）——
            // 玻璃底随系统外观明暗变化，写死白色在浅色底上不可见（2026-08-26 用户反馈）
            NSColor.labelColor.setFill()
            NSColor.labelColor.setStroke()
            body(rect.insetBy(dx: 3, dy: 3))
            return true
        }
        return img
    }

    /// 统一描边（圆头 + 圆角连接）
    private static func stroke(_ path: NSBezierPath, width: CGFloat = ToolbarIcons.stroke) {
        path.lineWidth = width
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        path.stroke()
    }

    static func icon(for kind: ToolKind) -> NSImage {
        draw { r in
            switch kind {
            case .arrow:     drawArrow(r)
            case .rectangle: drawRect(r)
            case .text:      drawText(r)
            case .mosaic:    drawMosaic(r, brush: false)
            case .eraser:    drawEraser(r, rectMode: false)
            case .counter:   drawCounter(r)
            case .callout:   drawCallout(r)
            }
        }
    }

    /// 子模式态（工具激活时）：马赛克/橡皮的画笔·方框两态，与静息图标同一描边语言
    static func stateIcon(kind: ToolKind, rect: Bool) -> NSImage {
        draw { r in
            switch (kind, rect) {
            case (.mosaic, true):  drawMosaic(r, brush: false)   // 方框打码
            case (.mosaic, false): drawMosaic(r, brush: true)    // 画笔涂抹
            case (.eraser, false): drawEraser(r, rectMode: false)
            default:               drawEraser(r, rectMode: true) // 框选擦除
            }
        }
    }

    // MARK: - 各图标绘制（统一 1.7 圆头描边）

    /// 箭头 ↗：细杆描边 + 紧凑实心箭头
    private static func drawArrow(_ r: NSRect) {
        let tail = NSPoint(x: r.minX + 0.8, y: r.minY + 0.8)
        let tip = NSPoint(x: r.maxX - 1.2, y: r.maxY - 1.2)
        let dx = tip.x - tail.x, dy = tip.y - tail.y
        let len = hypot(dx, dy)
        let ux = dx / len, uy = dy / len
        let nx = -uy, ny = ux
        let shaft = NSBezierPath()
        shaft.move(to: tail)
        shaft.line(to: NSPoint(x: tip.x - ux * 4.6, y: tip.y - uy * 4.6))
        stroke(shaft)
        // 实心箭头头部（小而紧凑，与线宽视觉等重）
        let base = NSPoint(x: tip.x - ux * 5.2, y: tip.y - uy * 5.2)
        let head = NSBezierPath()
        head.move(to: tip)
        head.line(to: NSPoint(x: base.x + nx * 3.1, y: base.y + ny * 3.1))
        head.line(to: NSPoint(x: base.x - nx * 3.1, y: base.y - ny * 3.1))
        head.close()
        head.fill()
    }

    /// 矩形 □：圆角描边
    private static func drawRect(_ r: NSRect) {
        stroke(NSBezierPath(roundedRect: r, xRadius: 2.5, yRadius: 2.5))
    }

    /// 文字 T：笔画绘制（非字体字形，线宽与其他图标严格一致）
    private static func drawText(_ r: NSRect) {
        let t = NSBezierPath()
        t.move(to: NSPoint(x: r.minX + 0.2, y: r.maxY - 0.9))
        t.line(to: NSPoint(x: r.maxX - 0.2, y: r.maxY - 0.9))
        t.move(to: NSPoint(x: r.midX, y: r.maxY - 0.9))
        t.line(to: NSPoint(x: r.midX, y: r.minY + 0.9))
        stroke(t)
    }

    /// 马赛克 ▦：方框态=圆角描边 + 2×2 像素点；画笔态=3×3 像素点阵（涂抹语义）
    private static func drawMosaic(_ r: NSRect, brush: Bool) {
        func dot(_ cx: CGFloat, _ cy: CGFloat, _ radius: CGFloat) {
            NSBezierPath(ovalIn: NSRect(x: cx - radius, y: cy - radius,
                                        width: radius * 2, height: radius * 2)).fill()
        }
        if brush {
            let step = r.width / 3
            for row in 0..<3 {
                for col in 0..<3 {
                    dot(r.minX + step * (CGFloat(col) + 0.5),
                        r.minY + step * (CGFloat(row) + 0.5), 1.35)
                }
            }
        } else {
            stroke(NSBezierPath(roundedRect: r, xRadius: 2.5, yRadius: 2.5))
            dot(r.midX - 2.7, r.midY - 2.7, 1.35)
            dot(r.midX + 2.7, r.midY - 2.7, 1.35)
            dot(r.midX - 2.7, r.midY + 2.7, 1.35)
            dot(r.midX + 2.7, r.midY + 2.7, 1.35)
        }
    }

    /// 橡皮擦：画笔态=斜置圆角块描边 + 底部擦痕线；方框态=虚线圆角框（框选语义）
    private static func drawEraser(_ r: NSRect, rectMode: Bool) {
        if rectMode {
            let dash = NSBezierPath(roundedRect: r, xRadius: 2.5, yRadius: 2.5)
            dash.lineWidth = stroke
            dash.lineCapStyle = .round
            dash.setLineDash([3, 2.6], count: 2, phase: 0)
            dash.stroke()
            return
        }
        let block = NSRect(x: r.minX + 1.2, y: r.minY + 5.2, width: 9.6, height: 6)
        let path = NSBezierPath(roundedRect: block, xRadius: 1.8, yRadius: 1.8)
        let tf = NSAffineTransform()
        tf.translateX(by: r.midX, yBy: r.midY + 1.5)
        tf.rotate(byDegrees: -20)
        tf.translateX(by: -r.midX, yBy: -(r.midY + 1.5))
        path.transform(using: tf as AffineTransform)
        stroke(path)
        let line = NSBezierPath()
        line.move(to: NSPoint(x: r.minX + 1.5, y: r.minY + 1))
        line.line(to: NSPoint(x: r.maxX - 1.5, y: r.minY + 1))
        stroke(line, width: 1.5)
    }

    /// 序号 ◯¹：圆圈描边 + 笔画"1"（保持数字语义且不破坏描边语言）
    private static func drawCounter(_ r: NSRect) {
        stroke(NSBezierPath(ovalIn: r.insetBy(dx: 0.6, dy: 0.6)))
        let one = NSBezierPath()
        one.move(to: NSPoint(x: r.midX - 1.3, y: r.midY + 2.1))
        one.line(to: NSPoint(x: r.midX, y: r.midY + 2.9))
        one.line(to: NSPoint(x: r.midX, y: r.midY - 2.9))
        stroke(one, width: 1.5)
    }

    /// 注释气泡 🏷：圆角气泡描边 + 左下尾巴 + 框内一条文字线
    private static func drawCallout(_ r: NSRect) {
        let box = NSRect(x: r.minX + 2.6, y: r.minY + 2.6, width: 9.4, height: 8)
        let bubble = NSBezierPath(roundedRect: box, xRadius: 2.6, yRadius: 2.6)
        stroke(bubble)
        let tail = NSBezierPath()
        tail.move(to: NSPoint(x: box.minX + 0.4, y: r.midY + 1.5))
        tail.line(to: NSPoint(x: r.minX + 0.6, y: r.minY + 1.4))
        tail.line(to: NSPoint(x: box.minX + 0.4, y: r.midY - 1.5))
        stroke(tail)
        let line = NSBezierPath()
        line.move(to: NSPoint(x: box.minX + 2, y: r.midY))
        line.line(to: NSPoint(x: box.maxX - 2, y: r.midY))
        stroke(line, width: 1.4)
    }

    // MARK: - F4-12 二级面板形态图标（与主图标同一描边语言）

    /// 直线 ╱：对角直线（箭头的无头形态）
    static func lineIcon() -> NSImage {
        draw { r in
            let p = NSBezierPath()
            p.move(to: NSPoint(x: r.minX + 0.6, y: r.minY + 0.6))
            p.line(to: NSPoint(x: r.maxX - 0.6, y: r.maxY - 0.6))
            stroke(p)
        }
    }

    /// 椭圆 ◯：内切椭圆描边（矩形的圆形态）
    static func ellipseIcon() -> NSImage {
        draw { r in
            stroke(NSBezierPath(ovalIn: r.insetBy(dx: 0.6, dy: 0.6)))
        }
    }

    /// 箭头形态图标（面板形状段复用主图标）
    static func arrowIcon() -> NSImage { icon(for: .arrow) }

    /// 方框形态图标（面板形状段复用主图标）
    static func rectIcon() -> NSImage { icon(for: .rectangle) }
}

/// 四态图标（工具激活时的子模式态）：统一自绘描边语言（2026-08-26 UI 统一，弃 SF Symbols 混搭）
func toolIcon(_ kind: ToolKind, rect: Bool) -> NSImage {
    ToolbarIcons.stateIcon(kind: kind, rect: rect)
}
