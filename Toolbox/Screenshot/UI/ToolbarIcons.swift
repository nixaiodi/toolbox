import AppKit

/// 工具栏矢量图标：代码绘制（白色描线/填充，透明底），
/// 不依赖 SF Symbols 可用性、不依赖字体内特殊字形——永不缺字。
enum ToolbarIcons {

    /// 生成 18pt 图标（内部按 2x 绘制保证 Retina 锐利）
    static func icon(for kind: ToolKind) -> NSImage {
        let px: CGFloat = 36
        let img = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
            NSColor.white.setFill()
            NSColor.white.setStroke()
            let r = rect.insetBy(dx: 3, dy: 3)
            switch kind {
            case .arrow:
                drawArrow(rect)
            case .rectangle:
                let path = NSBezierPath(roundedRect: r, xRadius: 2.5, yRadius: 2.5)
                path.lineWidth = 1.8
                path.stroke()
            case .text:
                drawLetterT(rect)
            case .mosaic:
                drawMosaicGrid(r)
            case .eraser:
                drawEraser(rect)
            case .counter:
                drawCounter(rect)
            case .callout:
                drawCallout(rect)
            }
            return true
        }
        _ = px
        return img
    }

    // MARK: - 各图标绘制

    /// 斜向实心箭头（与画布上的一体成型箭头同语言）
    private static func drawArrow(_ rect: NSRect) {
        // 从左下指向右上；杆渐细 + 三角头一体
        let tail = NSPoint(x: rect.minX + 4, y: rect.minY + 4)
        let tip = NSPoint(x: rect.maxX - 3, y: rect.maxY - 3)
        let dx = tip.x - tail.x, dy = tip.y - tail.y
        let len = hypot(dx, dy)
        let ux = dx / len, uy = dy / len
        let nx = -uy, ny = ux
        let headLen: CGFloat = 7.5
        let headHalf: CGFloat = 3.6
        let shaftHalf: CGFloat = 1.35
        let bx = tip.x - ux * headLen, by = tip.y - uy * headLen

        let path = NSBezierPath()
        path.move(to: NSPoint(x: tail.x + nx * shaftHalf, y: tail.y + ny * shaftHalf))
        path.line(to: NSPoint(x: bx + nx * headHalf, y: by + ny * headHalf))
        path.line(to: tip)
        path.line(to: NSPoint(x: bx - nx * headHalf, y: by - ny * headHalf))
        path.line(to: NSPoint(x: tail.x - nx * shaftHalf, y: tail.y - ny * shaftHalf))
        path.close()
        path.fill()
        // 尾部圆帽
        NSBezierPath(ovalIn: NSRect(x: tail.x - shaftHalf, y: tail.y - shaftHalf,
                                    width: shaftHalf * 2, height: shaftHalf * 2)).fill()
    }

    /// 字母 T（系统字体粗体，无字形缺失风险）
    private static func drawLetterT(_ rect: NSRect) {
        let attr: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 15, weight: .bold),
            .foregroundColor: NSColor.white,
        ]
        let str = NSAttributedString(string: "T", attributes: attr)
        let size = str.size()
        str.draw(at: NSPoint(x: rect.midX - size.width / 2,
                             y: rect.midY - size.height / 2))
    }

    /// 注释气泡（F4-9）：圆角框 + 左侧尾巴 + 框内两条文字线（与画布气泡同语言）
    private static func drawCallout(_ rect: NSRect) {
        let box = NSRect(x: rect.minX + 5, y: rect.minY + 4, width: 10, height: 8.5)
        let path = NSBezierPath(roundedRect: box, xRadius: 2, yRadius: 2)
        // 尾巴：左边缘中部伸向左下（锚点方位）
        path.move(to: NSPoint(x: box.minX + 0.5, y: rect.midY + 1.4))
        path.line(to: NSPoint(x: rect.minX + 1.5, y: rect.minY + 2.5))
        path.line(to: NSPoint(x: box.minX + 0.5, y: rect.midY - 1.6))
        path.close()
        path.lineWidth = 1.6
        path.stroke()
        // 框内两条文字线
        let line = NSBezierPath()
        line.move(to: NSPoint(x: box.minX + 2, y: box.maxY - 2.6))
        line.line(to: NSPoint(x: box.maxX - 2, y: box.maxY - 2.6))
        line.move(to: NSPoint(x: box.minX + 2, y: box.minY + 2.6))
        line.line(to: NSPoint(x: box.maxX - 4.5, y: box.minY + 2.6))
        line.lineWidth = 1.3
        line.lineCapStyle = .round
        line.stroke()
    }

    /// 马赛克：3×3 圆角小方块阵
    private static func drawMosaicGrid(_ area: NSRect) {
        let n = 3
        let gap: CGFloat = 1.6
        let cell = (area.width - gap * CGFloat(n - 1)) / CGFloat(n)
        for row in 0..<n {
            for col in 0..<n {
                let x = area.minX + CGFloat(col) * (cell + gap)
                let y = area.minY + CGFloat(row) * (cell + gap)
                NSBezierPath(roundedRect: NSRect(x: x, y: y, width: cell, height: cell),
                             xRadius: 1.2, yRadius: 1.2).fill()
            }
        }
    }

    /// 橡皮擦：斜置圆角块 + 底部擦痕线
    private static func drawEraser(_ rect: NSRect) {
        let block = NSRect(x: rect.minX + 3.5, y: rect.minY + 7, width: 11, height: 7)
        let path = NSBezierPath(roundedRect: block, xRadius: 2, yRadius: 2)
        let tf = NSAffineTransform()
        tf.translateX(by: rect.midX, yBy: rect.midY + 1)
        tf.rotate(byDegrees: -20)
        tf.translateX(by: -rect.midX, yBy: -(rect.midY + 1))
        path.transform(using: tf as AffineTransform)
        path.fill()
        let line = NSBezierPath()
        line.move(to: NSPoint(x: rect.minX + 3, y: rect.minY + 3.5))
        line.line(to: NSPoint(x: rect.maxX - 3, y: rect.minY + 3.5))
        line.lineWidth = 1.6
        line.lineCapStyle = .round
        line.stroke()
    }

    /// 序号：实心圆 + 数字"1"
    private static func drawCounter(_ rect: NSRect) {
        let inset: CGFloat = 1.5
        let circle = rect.insetBy(dx: inset, dy: inset)
        NSBezierPath(ovalIn: circle).fill()
        let attr: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12.5, weight: .heavy),
            .foregroundColor: NSColor.black,
        ]
        let str = NSAttributedString(string: "1", attributes: attr)
        let s = str.size()
        str.draw(at: NSPoint(x: circle.midX - s.width / 2,
                             y: circle.midY - s.height / 2 + 0.5))
    }
}

/// 四态图标：SF Symbols 长青符号组合（专业质感，永不缺字）
func toolIcon(_ kind: ToolKind, rect: Bool) -> NSImage {
    let size = NSSize(width: 36, height: 36)
    func compose(_ primary: String, _ secondary: String?, _ corner: Bool) -> NSImage {
        let img = NSImage(size: size); img.lockFocus()
        let cfg = NSImage.SymbolConfiguration(pointSize: 17, weight: .medium)
        if let p = NSImage(systemSymbolName: primary, accessibilityDescription: nil)?
            .withSymbolConfiguration(cfg) {
            let r = NSRect(x: corner ? 0 : 4, y: corner ? 10 : 4,
                           width: corner ? 24 : 28, height: corner ? 24 : 28)
            p.draw(in: r, from: .zero, operation: .sourceOver, fraction: 1)
        }
        if let sec = secondary, let s = NSImage(systemSymbolName: sec, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12, weight: .regular)) {
            s.draw(in: NSRect(x: 18, y: 0, width: 18, height: 18),
                   from: .zero, operation: .sourceOver, fraction: 1)
        }
        img.unlockFocus(); img.isTemplate = true
        img.size = NSSize(width: 18, height: 18); return img
    }
    switch (kind, rect) {
    case (.mosaic, false): return compose("pencil", "squareshape.split.2x2", false)   // 像素画笔
    case (.mosaic, true):  return compose("checkerboard.rectangle", nil, false)       // 像素方框
    case (.eraser, false): return compose("eraser", nil, false)                        // 橡皮擦画笔
    default:               return compose("eraser", "square.dashed", true)             // 橡皮+虚线框
    }
}
