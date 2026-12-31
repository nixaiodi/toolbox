import AppKit

/// 工具栏矢量图标：统一采用 macOS 原生线性 SF Symbols（14pt / regular），
/// 与 OCR / 翻译 / 长截图 / 录屏 / 贴图 / 保存 / 复制 等动作按钮保持 100% 同一视觉语言；
/// 缺失时自动回退至同线宽（1.25pt）线性矢量模板图标，零缺字、零私有 API。
enum ToolbarIcons {

    /// 全工具栏统一 SF Symbol 配置（线条粗细与视觉大小一致）
    static let symbolConfig = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular)

    /// 矢量兜底默认线宽（对齐 SF Symbols 14pt regular 视觉笔触）
    private static let stroke: CGFloat = 1.25

    /// 优先生成统一样式的 SF Symbol 模板图标；缺失时回退至同规格线性矢量绘制
    static func symbol(_ name: String, accessibility: String = "", fallback: @escaping (NSRect) -> Void) -> NSImage {
        if let base = NSImage(systemSymbolName: name, accessibilityDescription: accessibility.isEmpty ? nil : accessibility) {
            let configured = base.withSymbolConfiguration(symbolConfig) ?? base
            configured.isTemplate = true
            return configured
        }
        return draw(fallback)
    }

    /// 生成 18pt 线性矢量模板图标（仅兜底与复合子模式图标使用）
    private static func draw(_ body: @escaping (NSRect) -> Void) -> NSImage {
        let img = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
            NSColor.labelColor.setFill()
            NSColor.labelColor.setStroke()
            body(rect.insetBy(dx: 2.5, dy: 2.5))
            return true
        }
        img.isTemplate = true
        return img
    }

    /// 统一描边（圆头 + 圆角连接）
    private static func stroke(_ path: NSBezierPath, width: CGFloat = ToolbarIcons.stroke) {
        path.lineWidth = width
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        path.stroke()
    }

    // MARK: - 几何小工具
    // 坐标以「18 画布、SVG 式 y 向下」为基准书写，换算至 NSImage（flipped:false，y 向上）内容域 r 内。
    private static func pt(_ x: CGFloat, _ sy: CGFloat, _ r: NSRect) -> NSPoint {
        let sx = (x - 2.5) / 13.0 * r.width + r.minX
        let y = (15.5 - sy) / 13.0 * r.height + r.minY
        return NSPoint(x: sx, y: y)
    }
    private static func rct(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: NSRect) -> NSRect {
        let rx = (x - 2.5) / 13.0 * r.width + r.minX
        let ry = (15.5 - y - h) / 13.0 * r.height + r.minY
        let rw = w / 13.0 * r.width
        let rh = h / 13.0 * r.height
        return NSRect(x: rx, y: ry, width: rw, height: rh)
    }

    // MARK: - 七工具主图标（统一 SF Symbols 线性风格）

    static func icon(for kind: ToolKind) -> NSImage {
        switch kind {
        case .arrow:
            return arrowIcon()
        case .rectangle:
            return rectIcon()
        case .text:
            // 纯几何线性「T」图标：避免 SF Symbol "textformat" 在 zh-Hans App 中被系统渲染为汉字「格式」
            return draw { r in
                let p = NSBezierPath()
                // 横梁与两侧轻盈下垂短衬线
                p.move(to: pt(4.3, 5.2, r))
                p.line(to: pt(4.3, 3.8, r))
                p.line(to: pt(13.7, 3.8, r))
                p.line(to: pt(13.7, 5.2, r))
                // 竖干
                p.move(to: pt(9.0, 3.8, r))
                p.line(to: pt(9.0, 14.2, r))
                // 底部轻盈衬线
                p.move(to: pt(7.0, 14.2, r))
                p.line(to: pt(11.0, 14.2, r))
                stroke(p, width: 1.35)
            }
        case .mosaic:
            return stateIcon(kind: .mosaic, rect: true)
        case .eraser:
            return stateIcon(kind: .eraser, rect: true)
        case .counter:
            return symbol("1.circle", accessibility: "序号") { r in
                stroke(NSBezierPath(ovalIn: rct(2.8, 2.8, 12.4, 12.4, r)))
                let one = NSBezierPath()
                one.move(to: pt(7.6, 7.6, r))
                one.line(to: pt(9.3, 6.0, r))
                one.line(to: pt(9.3, 12.2, r))
                stroke(one)
            }
        case .callout:
            return symbol("text.bubble", accessibility: "注释") { r in
                let p = NSBezierPath()
                p.move(to: pt(5.5, 3.6, r))
                p.line(to: pt(12.5, 3.6, r))
                p.curve(to: pt(14.8, 5.9, r), controlPoint1: pt(13.8, 3.6, r), controlPoint2: pt(14.8, 4.6, r))
                p.line(to: pt(14.8, 9.8, r))
                p.curve(to: pt(12.5, 12.1, r), controlPoint1: pt(14.8, 11.1, r), controlPoint2: pt(13.8, 12.1, r))
                p.line(to: pt(7.8, 12.1, r))
                p.line(to: pt(4.6, 14.6, r))
                p.line(to: pt(5.1, 12.0, r))
                p.curve(to: pt(3.2, 9.8, r), controlPoint1: pt(3.9, 11.7, r), controlPoint2: pt(3.2, 10.9, r))
                p.line(to: pt(3.2, 5.9, r))
                p.curve(to: pt(5.5, 3.6, r), controlPoint1: pt(3.2, 4.6, r), controlPoint2: pt(4.2, 3.6, r))
                p.close()
                stroke(p)
                let line = NSBezierPath()
                line.move(to: pt(6.2, 7.9, r))
                line.line(to: pt(11.8, 7.9, r))
                stroke(line, width: 1.15)
            }
        }
    }

    /// 子模式态（工具激活时的两态）：马赛克/橡皮的画笔·框选，统一线性 SF Symbols 风格
    static func stateIcon(kind: ToolKind, rect: Bool) -> NSImage {
        switch (kind, rect) {
        case (.mosaic, true):
            return symbol("checkerboard.rectangle", accessibility: "方框马赛克") { r in
                stroke(NSBezierPath(roundedRect: rct(2.8, 3.8, 12.4, 10.4, r), xRadius: 2.0, yRadius: 2.0))
                let pitch: CGFloat = 2.0
                for row in 0..<4 {
                    for col in 0..<5 where (row + col) % 2 == 0 {
                        NSBezierPath(rect: rct(4.0 + CGFloat(col) * pitch,
                                               5.0 + CGFloat(row) * pitch,
                                               pitch, pitch, r)).fill()
                    }
                }
            }
        case (.mosaic, false):
            return draw { r in
                // 细线左上小棋盘格 + 右下细线画笔，与 SF Symbols 14pt regular 同笔触
                stroke(NSBezierPath(roundedRect: rct(2.6, 2.8, 8.6, 8.6, r), xRadius: 1.6, yRadius: 1.6), width: 1.15)
                let pitch: CGFloat = 1.65
                for row in 0..<4 {
                    for col in 0..<4 where (row + col) % 2 == 0 {
                        NSBezierPath(rect: rct(3.6 + CGFloat(col) * pitch,
                                               3.8 + CGFloat(row) * pitch,
                                               pitch, pitch, r)).fill()
                    }
                }
                let pen = NSBezierPath()
                pen.move(to: pt(10.6, 10.6, r))
                pen.line(to: pt(14.9, 14.9, r))
                stroke(pen, width: 1.6)
                let tip = NSBezierPath()
                tip.move(to: pt(9.8, 9.8, r))
                tip.line(to: pt(11.3, 10.2, r))
                tip.line(to: pt(10.2, 11.3, r))
                tip.close()
                tip.fill()
            }
        case (.eraser, true):
            return symbol("eraser.line.dashed", accessibility: "框选橡皮擦") { r in
                drawEraserOutline(r)
                let dash = NSBezierPath()
                dash.move(to: pt(3.2, 14.2, r))
                dash.line(to: pt(14.8, 14.2, r))
                dash.setLineDash([2.0, 1.6], count: 2, phase: 0)
                stroke(dash, width: 1.15)
            }
        case (.eraser, false):
            return symbol("eraser", accessibility: "画笔橡皮擦") { r in
                drawEraserOutline(r)
            }
        default:
            return rectIcon()
        }
    }

    private static func drawEraserOutline(_ r: NSRect) {
        let p = NSBezierPath()
        p.move(to: pt(4.6, 10.8, r))
        p.line(to: pt(9.8, 4.8, r))
        p.curve(to: pt(12.2, 4.8, r), controlPoint1: pt(10.5, 4.0, r), controlPoint2: pt(11.5, 4.0, r))
        p.line(to: pt(13.8, 6.4, r))
        p.curve(to: pt(13.8, 8.8, r), controlPoint1: pt(14.5, 7.1, r), controlPoint2: pt(14.5, 8.1, r))
        p.line(to: pt(9.0, 13.8, r))
        p.line(to: pt(5.8, 13.8, r))
        p.line(to: pt(4.6, 12.6, r))
        p.curve(to: pt(4.6, 10.8, r), controlPoint1: pt(4.0, 12.0, r), controlPoint2: pt(4.0, 11.4, r))
        p.close()
        stroke(p)
        let band = NSBezierPath()
        band.move(to: pt(7.2, 7.8, r))
        band.line(to: pt(11.2, 11.6, r))
        stroke(band, width: 1.1)
    }

    // MARK: - F4-12 二级面板形态图标（与主工具栏同一线性 SF Symbols 语言）

    /// 直线 ╱：与箭头同角度的细线斜线
    static func lineIcon() -> NSImage {
        symbol("line.diagonal", accessibility: "直线") { r in
            let p = NSBezierPath()
            p.move(to: pt(3.8, 14.2, r))
            p.line(to: pt(14.2, 3.8, r))
            stroke(p)
        }
    }

    /// 椭圆 ◯：清透线性椭圆
    static func ellipseIcon() -> NSImage {
        symbol("oval", accessibility: "圆形") { r in
            stroke(NSBezierPath(ovalIn: rct(2.5, 4.0, 13.0, 10.0, r)))
        }
    }

    /// 箭头形态图标（右上线性箭头）
    static func arrowIcon() -> NSImage {
        symbol("arrow.up.right", accessibility: "箭头") { r in
            let p = NSBezierPath()
            p.move(to: pt(4.0, 14.0, r))
            p.line(to: pt(13.8, 4.2, r))
            p.move(to: pt(7.8, 4.2, r))
            p.line(to: pt(13.8, 4.2, r))
            p.line(to: pt(13.8, 10.2, r))
            stroke(p)
        }
    }

    /// 方框形态图标（清透线性圆角矩形）
    static func rectIcon() -> NSImage {
        symbol("rectangle", accessibility: "方框") { r in
            stroke(NSBezierPath(roundedRect: rct(2.6, 3.8, 12.8, 10.4, r), xRadius: 2.0, yRadius: 2.0))
        }
    }

    /// 翻译图标（文 / A + 对角拐角）：作为 SF Symbol "translate" 缺失时的矢量模板兜底
    static func translateIcon() -> NSImage {
        let img = draw { r in
            // 左上「文」字（点、横、撇、捺）
            let wen = NSBezierPath()
            wen.move(to: pt(5.9, 3.2, r))
            wen.line(to: pt(6.1, 4.1, r))
            wen.move(to: pt(3.2, 4.7, r))
            wen.line(to: pt(8.8, 4.7, r))
            wen.move(to: pt(7.6, 4.8, r))
            wen.curve(to: pt(3.6, 8.9, r), controlPoint1: pt(6.9, 6.7, r), controlPoint2: pt(5.3, 8.1, r))
            wen.move(to: pt(4.6, 5.6, r))
            wen.curve(to: pt(8.5, 8.8, r), controlPoint1: pt(5.5, 6.9, r), controlPoint2: pt(6.8, 8.1, r))
            stroke(wen, width: 1.15)

            // 右下「A」字
            let letterA = NSBezierPath()
            letterA.move(to: pt(9.5, 14.3, r))
            letterA.line(to: pt(11.8, 8.5, r))
            letterA.line(to: pt(14.1, 14.3, r))
            letterA.move(to: pt(10.2, 12.6, r))
            letterA.line(to: pt(13.4, 12.6, r))
            stroke(letterA, width: 1.2)

            // 右上折角 ┐ 与 左下折角 └
            let corners = NSBezierPath()
            corners.move(to: pt(10.6, 3.6, r))
            corners.line(to: pt(13.2, 3.6, r))
            corners.curve(to: pt(14.2, 4.6, r), controlPoint1: pt(13.8, 3.6, r), controlPoint2: pt(14.2, 4.0, r))
            corners.line(to: pt(14.2, 6.4, r))

            corners.move(to: pt(3.8, 10.8, r))
            corners.line(to: pt(3.8, 13.0, r))
            corners.curve(to: pt(4.8, 14.0, r), controlPoint1: pt(3.8, 13.6, r), controlPoint2: pt(4.2, 14.0, r))
            corners.line(to: pt(7.2, 14.0, r))
            stroke(corners, width: 1.2)
        }
        img.isTemplate = true
        return img
    }

    /// 长截图图标（竖长画幅 + 上下滚动箭头）：作为 SF Symbol 缺失时的矢量模板兜底
    static func longScreenshotIcon() -> NSImage {
        let img = draw { r in
            // 外侧竖长取景框
            let frame = NSBezierPath(roundedRect: rct(4.4, 3.0, 9.2, 12.0, r), xRadius: 2.0, yRadius: 2.0)
            stroke(frame, width: 1.3)
            // 框内上下双向滚动箭头
            let shaft = NSBezierPath()
            shaft.move(to: pt(9.0, 5.6, r))
            shaft.line(to: pt(9.0, 12.4, r))
            stroke(shaft, width: 1.25)

            let up = NSBezierPath()
            up.move(to: pt(7.2, 7.2, r))
            up.line(to: pt(9.0, 5.3, r))
            up.line(to: pt(10.8, 7.2, r))
            stroke(up, width: 1.2)

            let down = NSBezierPath()
            down.move(to: pt(7.2, 10.8, r))
            down.line(to: pt(9.0, 12.7, r))
            down.line(to: pt(10.8, 10.8, r))
            stroke(down, width: 1.2)
        }
        img.isTemplate = true
        return img
    }
}

/// 四态图标（工具激活时的子模式态）：统一自绘面性语言（2026-09-02 重构，弃 SF Symbols 混搭）
func toolIcon(_ kind: ToolKind, rect: Bool) -> NSImage {
    ToolbarIcons.stateIcon(kind: kind, rect: rect)
}
