import AppKit

/// 工具栏矢量图标：代码绘制（2026-09-02 重构，方案二「面性醒目」）。
/// 统一规格：18pt 画布、内容域 12pt；实心剪影 + 镂空细节（evenOdd 孔洞）——
/// 18px 小尺寸下面性剪影辨识度显著高于细线，橡皮擦/马赛克一眼可读。
/// 颜色沿用 labelColor（浅色外观=黑，深色外观=白）自动适配；
/// 不依赖 SF Symbols 可用性、不依赖字体内特殊字形——永不缺字，七工具 + 子模式态同一语言。
enum ToolbarIcons {

    /// 默认描边线宽（面性方案的描边多为实心填充，线宽仅用于地面擦痕/波纹等点缀）
    private static let stroke: CGFloat = 2.0

    /// 生成 18pt 图标
    private static func draw(_ body: @escaping (NSRect) -> Void) -> NSImage {
        let img = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
            // F4-10b：图标色用标签色（浅色外观=黑，深色外观=白）——
            // 玻璃底随系统外观明暗变化，写死白色在浅色底上不可见（2026-08-26 用户反馈）
            NSColor.labelColor.setFill()
            NSColor.labelColor.setStroke()
            // 2026-09-08：图标整体放大约 25%（12pt 内容域 → 视觉 15pt），
            // 用中心缩放变换实现，绘制坐标（3..15 体系）与描边宽度等比放大，无需逐个调整
            let scale: CGFloat = 1.25
            let t = NSAffineTransform()
            t.translateX(by: rect.midX, yBy: rect.midY)
            t.scale(by: scale)
            t.translateX(by: -rect.midX, yBy: -rect.midY)
            t.concat()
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

    // MARK: - 几何小工具
    // 坐标以「18 画布、SVG 式 y 向下」为基准书写（便于与设计稿对照），
    // 此处换算到 NSImage（flipped:false，y 向上）的内容域 r 内。
    private static func pt(_ x: CGFloat, _ sy: CGFloat, _ r: NSRect) -> NSPoint {
        NSPoint(x: r.minX + x - 3, y: r.minY + 15 - sy)
    }
    private static func rct(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: NSRect) -> NSRect {
        NSRect(x: r.minX + x - 3, y: r.minY + 15 - y - h, width: w, height: h)
    }
    /// 实心填充（无孔）
    private static func fillSolid(_ path: NSBezierPath) {
        path.windingRule = .nonZero
        path.fill()
    }
    /// 实心 + 镂空填充（evenOdd 孔洞）
    private static func fillKnockout(_ path: NSBezierPath) {
        path.windingRule = .evenOdd
        path.fill()
    }
    /// 绕中心点逆时针旋转 +45°（面性方案所有斜置元素统一此角度，y 向上坐标系）。
    /// 直接构造旋转矩阵（平移-旋转-平移合并），返回新路径。
    /// CGAffineTransform 语义：x' = m11·x + m21·y + tX，y' = m12·x + m22·y + tY
    /// （m12 是 y 方程的 x 系数——2026-09-03 修复：此前 m12/m21 写反，旋转中心不守恒，
    ///  所有斜置图形被平移出画布而"消失"）。
    private static func rotated(_ path: NSBezierPath, around c: NSPoint) -> NSBezierPath {
        let k: CGFloat = 0.7071067811865476   // cos/sin 45°
        let cx = c.x
        let cy = c.y
        let tx = cx - cx * k + cy * k
        let ty = cy - cx * k - cy * k
        let t = AffineTransform(m11: k, m12: k, m21: -k, m22: k, tX: tx, tY: ty)
        let copy = path.copy() as! NSBezierPath
        copy.transform(using: t)
        return copy
    }

    // MARK: - 七工具主图标

    static func icon(for kind: ToolKind) -> NSImage {
        draw { r in
            switch kind {
            case .arrow:     drawArrow(r)
            case .rectangle: drawRect(r)
            case .text:      drawText(r)
            case .mosaic:    drawMosaic(r, brush: false)
            case .eraser:    drawEraserMain(r)
            case .counter:   drawCounter(r)
            case .callout:   drawCallout(r)
            }
        }
    }

    /// 子模式态（工具激活时的两态）：马赛克/橡皮的画笔·框选，与主图标同一面性语言
    static func stateIcon(kind: ToolKind, rect: Bool) -> NSImage {
        draw { r in
            switch (kind, rect) {
            case (.mosaic, true):  drawMosaic(r, brush: false)   // 方框遮盖
            case (.mosaic, false): drawMosaic(r, brush: true)    // 画笔涂抹
            case (.eraser, true):  drawEraserRect(r)             // 框选擦除
            case (.eraser, false): drawEraserBrush(r)            // 画笔擦除
            default: break
            }
        }
    }

    // MARK: - 各图标绘制（方案二：实心剪影 + 镂空）

    /// 箭头：实心锥形剪影（细杆渐宽 + 三角头连成一体）
    private static func drawArrow(_ r: NSRect) {
        let a = NSBezierPath()
        a.move(to: pt(3.9, 14.1, r))
        a.line(to: pt(4.64, 14.84, r))
        a.line(to: pt(11.90, 8.22, r))
        a.line(to: pt(12.89, 9.21, r))
        a.line(to: pt(14.3, 3.7, r))
        a.line(to: pt(8.79, 5.11, r))
        a.line(to: pt(9.78, 6.10, r))
        a.line(to: pt(3.16, 13.36, r))
        a.close()
        fillSolid(a)
    }

    /// 矩形：粗边框（外实心 + 内镂空成环）
    private static func drawRect(_ r: NSRect) {
        let p = NSBezierPath(roundedRect: rct(3, 3, 12, 12, r), xRadius: 3.2, yRadius: 3.2)
        p.append(NSBezierPath(roundedRect: rct(5.4, 5.4, 7.2, 7.2, r), xRadius: 1.6, yRadius: 1.6))
        fillKnockout(p)
    }

    /// 文字 T：横梁 + 竖干合成单条路径一次填充
    /// （避免两次独立填充在重叠区产生二次合成痕迹——2026-09-03 修复）
    private static func drawText(_ r: NSRect) {
        let t = NSBezierPath(roundedRect: rct(3.6, 3.8, 10.8, 2.7, r), xRadius: 1.2, yRadius: 1.2)
        t.append(NSBezierPath(roundedRect: rct(7.7, 3.8, 2.6, 11.0, r), xRadius: 1.2, yRadius: 1.2))
        fillSolid(t)
    }

    /// 马赛克：方框态=描边圆角框 + 内部棋盘格纹理（参照用户提供的参考图标，2026-09-08 更换）；
    /// 画笔态=棋盘格方框缩小置左上 + 右下角斜置小画笔（2026-09-08 更换）
    private static func drawMosaic(_ r: NSRect, brush: Bool) {
        if brush {
            // 主方框（缩小到左上）
            let ring = NSBezierPath(roundedRect: rct(3, 3, 8.6, 8.6, r), xRadius: 2.0, yRadius: 2.0)
            ring.append(NSBezierPath(roundedRect: rct(4.2, 4.2, 6.2, 6.2, r), xRadius: 0.7, yRadius: 0.7))
            fillKnockout(ring)
            let origin: CGFloat = 4.6
            let pitch: CGFloat = 1.35
            for row in 0..<4 {
                for col in 0..<4 where (row + col) % 2 == 0 {
                    fillSolid(NSBezierPath(rect: rct(
                        origin + CGFloat(col) * pitch,
                        origin + CGFloat(row) * pitch,
                        pitch, pitch, r)))
                }
            }
            // 右下角小画笔：实心笔头 + 尖锋，斜置 45°
            let pen = NSBezierPath()
            pen.move(to: pt(10.0, 11.6, r))
            pen.line(to: pt(11.4, 10.7, r))
            pen.line(to: pt(15.0, 10.7, r))
            pen.line(to: pt(15.0, 12.5, r))
            pen.line(to: pt(11.4, 12.5, r))
            pen.close()
            fillSolid(rotated(pen, around: pt(12.5, 11.6, r)))
        } else {
            // 外框：描边环（外圆角方 + 内圆角孔），边框 1.5pt 贴近参考图的细框比例
            let ring = NSBezierPath(roundedRect: rct(3, 3, 12, 12, r), xRadius: 2.6, yRadius: 2.6)
            ring.append(NSBezierPath(roundedRect: rct(4.5, 4.5, 9, 9, r), xRadius: 1.1, yRadius: 1.1))
            fillKnockout(ring)
            // 内部棋盘格：5×5 网格、(行+列) 为偶数的格子实心，格子角对角相接成菱形交织纹理
            let origin: CGFloat = 5.25
            let pitch: CGFloat = 1.5
            for row in 0..<5 {
                for col in 0..<5 where (row + col) % 2 == 0 {
                    fillSolid(NSBezierPath(rect: rct(
                        origin + CGFloat(col) * pitch,
                        origin + CGFloat(row) * pitch,
                        pitch, pitch, r)))
                }
            }
        }
    }

    /// 橡皮擦主图标：描边圆角方框 + 框内斜置橡皮块（捆带镂空，2026-09-08 更换，外框与马赛克同规格）
    private static func drawEraserMain(_ r: NSRect) {
        let ring = NSBezierPath(roundedRect: rct(3, 3, 12, 12, r), xRadius: 2.6, yRadius: 2.6)
        ring.append(NSBezierPath(roundedRect: rct(4.5, 4.5, 9, 9, r), xRadius: 1.1, yRadius: 1.1))
        fillKnockout(ring)
        let block = NSBezierPath(roundedRect: rct(5.2, 6.9, 7.6, 3.2, r), xRadius: 1.1, yRadius: 1.1)
        block.append(NSBezierPath(rect: rct(7.2, 6.9, 0.7, 3.2, r)))   // 捆带（镂空）
        fillKnockout(rotated(block, around: pt(9.0, 8.5, r)))
    }

    /// 橡皮擦·框选态：与主图标同款「描边方框 + 框内橡皮块」（2026-09-08 更换，替换旧款角置迷你橡皮）
    private static func drawEraserRect(_ r: NSRect) {
        let ring = NSBezierPath(roundedRect: rct(3, 3, 12, 12, r), xRadius: 2.6, yRadius: 2.6)
        ring.append(NSBezierPath(roundedRect: rct(4.5, 4.5, 9, 9, r), xRadius: 1.1, yRadius: 1.1))
        fillKnockout(ring)
        let block = NSBezierPath(roundedRect: rct(5.2, 6.9, 7.6, 3.2, r), xRadius: 1.1, yRadius: 1.1)
        block.append(NSBezierPath(rect: rct(7.2, 6.9, 0.7, 3.2, r)))   // 捆带（镂空）
        fillKnockout(rotated(block, around: pt(9.0, 8.5, r)))
    }

    /// 橡皮擦·画笔态：实心橡皮块 + 捆带镂空 + 手涂波纹（自由擦除轨迹）
    private static func drawEraserBrush(_ r: NSRect) {
        let block = NSBezierPath(roundedRect: rct(5.2, 5.45, 9.6, 3.9, r), xRadius: 1.4, yRadius: 1.4)
        block.append(NSBezierPath(rect: rct(7.75, 5.45, 0.8, 3.9, r)))
        fillKnockout(rotated(block, around: pt(10.0, 7.4, r)))
        // 手涂波纹（自由擦除轨迹）
        let sq = NSBezierPath()
        sq.move(to: pt(2.9, 13.5, r))
        sq.curve(to: pt(5.3, 13.5, r), controlPoint1: pt(3.7, 12.7, r), controlPoint2: pt(4.5, 12.7, r))
        sq.curve(to: pt(7.7, 13.5, r), controlPoint1: pt(6.1, 14.3, r), controlPoint2: pt(6.9, 14.3, r))
        stroke(sq, width: 2)
    }

    /// 序号：实心圆环 + 镂空数字"1"
    private static func drawCounter(_ r: NSRect) {
        let p = NSBezierPath(ovalIn: rct(2.8, 2.8, 12.4, 12.4, r))   // 圆 r6.2
        p.append(NSBezierPath(rect: rct(8.5, 6.3, 1.1, 5.4, r)))     // 竖
        let flag = NSBezierPath()
        flag.move(to: pt(7.1, 8.2, r))
        flag.line(to: pt(8.5, 6.8, r))
        flag.line(to: pt(8.5, 8.6, r))
        flag.line(to: pt(7.1, 10.0, r))
        flag.close()
        p.append(flag)                                               // "1" 的斜角小旗
        fillKnockout(p)
    }

    /// 注释气泡：实心圆角气泡 + 左下尾巴（共用底边成一体）+ 内部文字线镂空
    private static func drawCallout(_ r: NSRect) {
        let p = NSBezierPath(roundedRect: rct(3.2, 3.4, 11.6, 8, r), xRadius: 2.8, yRadius: 2.8)
        let tail = NSBezierPath()
        tail.move(to: pt(5.2, 11.4, r))
        tail.line(to: pt(8.6, 11.4, r))
        tail.line(to: pt(3.9, 15.0, r))
        tail.close()
        p.append(tail)
        p.append(NSBezierPath(rect: rct(6.0, 6.95, 5.8, 0.9, r)))    // 文字线（镂空）
        fillKnockout(p)
    }

    // MARK: - F4-12 二级面板形态图标（与主图标同一面性语言）

    /// 直线 ╱：粗实心斜线（箭头的无头形态）
    static func lineIcon() -> NSImage {
        draw { r in
            let p = NSBezierPath()
            p.move(to: pt(4.0, 14.0, r))
            p.line(to: pt(14.0, 4.0, r))
            stroke(p, width: 3)
        }
    }

    /// 椭圆 ◯：粗边框（内切椭圆镂空成环，矩形的圆形态）
    static func ellipseIcon() -> NSImage {
        draw { r in
            let p = NSBezierPath(ovalIn: rct(2.5, 3.7, 13, 10.6, r))
            p.append(NSBezierPath(ovalIn: rct(4.8, 6.0, 8.4, 6.0, r)))
            fillKnockout(p)
        }
    }

    /// 箭头形态图标（面板形状段复用主图标）
    static func arrowIcon() -> NSImage { icon(for: .arrow) }

    /// 方框形态图标（面板形状段复用主图标）
    static func rectIcon() -> NSImage { icon(for: .rectangle) }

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
