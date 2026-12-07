import Foundation
import CoreGraphics
import AppKit

/// 注释气泡（callout）共享几何（F4-9；2026-08-29 方案④小尾巴+内容自适应重做）。
/// 渲染器（原始像素）、行内编辑器与命中测试共用同一套尺寸/内边距/定位公式——
/// 所见即所得由「同一函数」保证，而非两处实现互相对齐。
///
/// 数据约定（Annotation）：points[0]=锚点红点，points[1]=框视觉左上角（归一化，y 向下）。
/// 气泡=内容自适应对象：宽度随单行文字生长，达侧向可用宽度自动换行转纵向生长；
/// 贴锚点一侧焊死不动，前缘（水平侧=顶边 / 垂直侧=左边）保持稳定不跳，整体钳在选区内。
/// 尾巴=固定形状的 iMessage 迷你圆头小尾（方案④），只整体转向红点，不随内容变化。
/// ⚠ 焊接/选边函数按「y 向下」契约运算；尾巴函数为纯相对几何，坐标空间无关。
public enum CalloutLayout {

    // MARK: - 尺寸基元

    /// 字号公式与文字标注同源（width*3.6），保证滚轮缩放行为一致
    public static func fontSize(strokeWidth: CGFloat) -> CGFloat { max(9, strokeWidth * 3.6) }

    /// 锚点红点半径：默认即一个小点，随字号微增、封顶约一个句号大小（2026-08-29 用户规格）
    public static func dotRadius(fontSize: CGFloat) -> CGFloat { min(3.5, max(2.2, fontSize * 0.12)) }

    /// 内边距（随字号缩放；2026-08-29 收紧——框要贴合文字，只留呼吸距离）
    public static func hPadding(fontSize: CGFloat) -> CGFloat { max(8, fontSize * 0.38) }
    public static func vPadding(fontSize: CGFloat) -> CGFloat { max(6, fontSize * 0.26) }

    /// 框圆角（固定 10，不随字号跳动）
    public static let boxCornerRadius: CGFloat = 10
    public static func cornerRadius(fontSize: CGFloat) -> CGFloat { boxCornerRadius }

    /// 气泡玻璃染色底色（与工具栏 / 二级面板同源深空灰 #16161D，叠于磨砂底层上呈一致液态玻璃质感）
    public static var bubbleFillCGColor: CGColor {
        CGColor(srgbRed: 0.086, green: 0.086, blue: 0.114, alpha: 0.68)
    }

    /// 无背景底层（如孤立透明层渲染测试）时的回退气泡底色，维持工具栏同色号且具备高对比度
    public static var bubbleFallbackFillCGColor: CGColor {
        CGColor(srgbRed: 0.086, green: 0.086, blue: 0.114, alpha: 0.84)
    }

    /// 气泡外缘玻璃发丝高光描边（与工具栏 / 尺寸胶囊同源纯白高光边）
    public static var bubbleRimCGColor: CGColor {
        CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.25)
    }

    /// 框内文字颜色（跟色板打通；黑色在深框上不可读 → 回落纯净亮白）。
    /// 越界索引（≥colors.count，本质是被钳到"黑"）同样回落白色，杜绝"黑字黑框"隐形。
    public static func textColor(paletteIndex: Int) -> NSColor {
        if paletteIndex < 0 || paletteIndex >= Palette.colors.count { return NSColor.white }
        let c = Palette.colors[paletteIndex].rgb
        // 深色（与深框相近）→ 白字；亮色 → 色板色
        if c.0 < 0.35 && c.1 < 0.35 && c.2 < 0.35 { return NSColor.white }
        return NSColor(cgColor: Palette.cgColor(paletteIndex)) ?? .white
    }

    // MARK: - 方案④ 迷你圆头尾参数（视图点；渲染器按 scale 放大）

    /// 尾巴底半宽（底宽 10）
    public static let tailBaseHalf: CGFloat = 5
    /// 尾巴可见伸出长度（路径尖端超出框边）
    public static let tailProtrude: CGFloat = 5
    /// 尖端圆角（渲染用同色圆角描边实现，底边塞进框内遮缝）
    public static let tailRounding: CGFloat = 1.5
    /// 尾巴底边塞进框内的深度（被框体盖住，保证无拼接缝）
    public static let tailBaseTuck: CGFloat = 2
    /// 红点边缘与尾巴尖端之间的呼吸间隙
    public static let tailGap: CGFloat = 3
    /// 锚点间隙：红点中心 → 框边（tailGap + 可见尾长 6.5）
    public static var anchorGap: CGFloat { tailGap + tailProtrude + tailRounding }

    /// 气泡最小宽度（空内容也保证可抓取）
    public static let minBoxWidth: CGFloat = 64
    /// 气泡与选区边缘的最小距离（延伸区域不能超出截图）
    public static let boundsInset: CGFloat = 6

    // MARK: - 测量（视图点）

    /// 多行文本测量：CTFramesetter 按限宽排版，返回排版实际尺寸
    public static func textSize(text: String, fontSize: CGFloat, maxWidth: CGFloat) -> CGSize {
        let font = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.white]
        let setter = CTFramesetterCreateWithAttributedString(
            NSAttributedString(string: text, attributes: attrs))
        let limit = CGSize(width: max(24, maxWidth), height: .greatestFiniteMagnitude)
        let fit = CTFramesetterSuggestFrameSizeWithConstraints(
            setter, CFRange(location: 0, length: (text as NSString).length),
            nil, limit, nil)
        return CGSize(width: ceil(fit.width), height: ceil(fit.height))
    }

    /// 框外尺寸 = 文本 + 内边距；宽度钳在 [min(最小宽,可用宽), 可用宽]，高度不限
    public static func boxSize(text: String, fontSize: CGFloat, maxWidth: CGFloat) -> CGSize {
        let cap = max(24, maxWidth)
        let t = textSize(text: text.isEmpty ? " " : text, fontSize: fontSize, maxWidth: cap)
        let w = min(max(t.width + hPadding(fontSize: fontSize) * 2, min(minBoxWidth, cap)), cap)
        let h = t.height + vPadding(fontSize: fontSize) * 2
        return CGSize(width: w, height: h)
    }

    /// 高度自愈（2026-08-29 用户实测三问题根治）：
    /// 给定冻结框宽（保留用户看到的换行版式），按当前字号实时重测文字高度。
    /// 编辑器(TextKit)与渲染器(Core Text)行高存在亚像素差，CT 判定"一行放不进内框"时会丢弃
    /// 整行 → 文字隐形；字号被滚轮改过而框高未跟 → 文字溢出框外。此函数保证渲染侧框高
    /// 永远装得下 CT 排版结果（+1pt 余量吸收两套引擎行高差）。
    public static func fitHeight(text: String, fontSize: CGFloat, boxWidth: CGFloat) -> CGFloat {
        let hPad = hPadding(fontSize: fontSize), vPad = vPadding(fontSize: fontSize)
        let innerW = max(20, boxWidth - hPad * 2)
        let t = textSize(text: text.isEmpty ? " " : text, fontSize: fontSize, maxWidth: innerW)
        // 高度自愈余量（2026-08-29 修复后在部分 CJK 大字号下仍会复发"框在字无"）：
        // CTFramesetterSuggestFrameSizeWithConstraints 返回的是字形包围盒高度，而 CTFrameDraw
        // 判定"一行放不放得进内框"用的是整行行盒（ascender−descender+leading）。两者在 57.6pt
        // 字号下相差可达 ~7pt；若内框高落在这两条线之间，CT 会把整行全丢（行数 0）→ 文字隐形。
        // 旧实现只 +1pt 余量不够。改为按行数累加行盒冗余，保证内框高永远清过 CT 的丢弃阈值。
        // 行数判定（2026-09-08 用户实锤修复"单字符提交后框自动延伸"）：
        // CT 包围盒高度 ≈ 1.25×fontSize（含行距），旧式 ceil(t.height / fontSize) 把一行
        // 判成两行（18/14.4=1.25→ceil=2）→ 单行框被渲染端撑到近两倍高。
        // 改为除以真实行盒（≈1.14×fontSize，即下方 lineBox）后四舍五入：
        // 单行 1.25→1、两行 2.1→2，判定不丢行；行盒冗余机制（防"框在字无"）原样保留。
        let lineBox = max(1.02 * fontSize, fontSize + max(fontSize * 0.14, 1))
        let lines = max(1, Int((t.height / lineBox).rounded()))
        let requiredInner = CGFloat(lines) * lineBox
        let paddedInner = max(t.height, requiredInner)
        return paddedInner + vPad * 2 + 1
    }

    // MARK: - 方位与焊接定位（y 向下契约）

    /// 气泡方位：right=框在锚点右侧（尾朝左），以此类推
    public enum Side: Equatable, Sendable {
        case right, left, top, bottom
    }

    /// 放置瞬间智能选边：右优先；右侧空间不足依次尝试左→上→下；全部不足则选剩余空间最大侧。
    /// side 一旦选定，编辑/输入过程不再自动换边。
    public static func smartSide(anchorView: CGPoint, boxSize: CGSize,
                                 selectionBounds: CGRect) -> Side {
        let minW: CGFloat = 96
        let minH: CGFloat = 52
        let right = selectionBounds.maxX - (anchorView.x + anchorGap) - 3
        let left  = (anchorView.x - anchorGap - 3) - selectionBounds.minX
        let top    = (anchorView.y - anchorGap - 3) - selectionBounds.minY
        let bottom = selectionBounds.maxY - (anchorView.y + anchorGap) - 3
        if right >= minW { return .right }
        if left  >= minW { return .left }
        if top   >= minH { return .top }
        if bottom >= minH { return .bottom }
        let spaces: [(Side, CGFloat)] = [(.right, right), (.left, left), (.top, top), (.bottom, bottom)]
        return spaces.max(by: { $0.1 < $1.1 })?.0 ?? .right
    }

    /// 侧向可用宽度：限制框宽 → 文字换行，而不是把框往反方向钳位。
    /// x 轴语义与坐标空间无关（y 翻转不影响），可直接用于视图/像素空间。
    public static func availableWidth(for side: Side, anchorView: CGPoint,
                                      selectionBounds: CGRect) -> CGFloat {
        switch side {
        case .right:
            return max(24, selectionBounds.maxX - (anchorView.x + anchorGap) - boundsInset)
        case .left:
            return max(24, (anchorView.x - anchorGap - boundsInset) - selectionBounds.minX)
        case .top, .bottom:
            let leftSpace  = anchorView.x - selectionBounds.minX - boundsInset
            let rightSpace = selectionBounds.maxX - anchorView.x - boundsInset
            return max(24, min(leftSpace, rightSpace) * 2)
        }
    }

    /// 焊接定位（y 向下契约）：贴锚侧焊死；前缘 lead（水平侧=顶边 y / 垂直侧=左边 x）
    /// 保持稳定（越界才钳位），生长轴永远向远离锚点方向伸展 → 输入/换行/缩放零跳位。
    /// - Parameters:
    ///   - lead: 前缘坐标（水平侧传框顶 y，垂直侧传框左 x）；首次放置由调用方按居中算出
    public static func weldOrigin(size: CGSize, side: Side, anchorView: CGPoint,
                                  lead: CGFloat, selectionBounds: CGRect) -> CGPoint {
        let b = selectionBounds.insetBy(dx: boundsInset, dy: boundsInset)
        let clampLead: CGFloat
        switch side {
        case .right, .left:
            clampLead = min(max(lead, b.minY), max(b.minY, b.maxY - size.height))
        case .top, .bottom:
            clampLead = min(max(lead, b.minX), max(b.minX, b.maxX - size.width))
        }
        switch side {
        case .right:
            return CGPoint(x: anchorView.x + anchorGap, y: clampLead)
        case .left:
            return CGPoint(x: anchorView.x - anchorGap - size.width, y: clampLead)
        case .top:
            return CGPoint(x: clampLead, y: anchorView.y - anchorGap - size.height)
        case .bottom:
            return CGPoint(x: clampLead, y: anchorView.y + anchorGap)
        }
    }

    /// 红点中心化定位（2026-09-08 用户规格，docs/引用标注缩放锚定-模拟.html 定稿）：
    /// 生长轴上以红点为中心对称伸缩；上方空间不足 → 只向下延伸（顶边焊死）；
    /// 下方空间不足 → 只向上延伸（底边焊死）；两侧都放不下 → 钳到边界。
    /// 该降级恰为 weldOrigin 的 clamp 行为（lead 传居中值即得）。
    /// 横向不在此处理：仍由 weldOrigin 按侧向焊死、背向红点生长。
    public static func dotCenteredOrigin(size: CGSize, side: Side, anchorView: CGPoint,
                                         selectionBounds: CGRect) -> CGPoint {
        let lead: CGFloat
        switch side {
        case .right, .left: lead = anchorView.y - size.height / 2
        case .top, .bottom: lead = anchorView.x - size.width / 2
        }
        return weldOrigin(size: size, side: side, anchorView: anchorView, lead: lead,
                          selectionBounds: selectionBounds)
    }

    /// 由存量几何推导气泡相对锚点的方位（框中心相对锚点）。
    /// - Parameter isYUp: true 表示传入的 `anchor` 与 `boxRect` 处于 y 向上坐标系（NSView / CGContext）；
    ///                    false 表示 y 向下坐标系。
    public static func derivedSide(anchor: CGPoint, boxRect: CGRect, isYUp: Bool = true) -> Side {
        let dx = boxRect.midX - anchor.x
        let dy = boxRect.midY - anchor.y
        if abs(dx) >= abs(dy) {
            return dx >= 0 ? .right : .left
        }
        return isYUp ? (dy >= 0 ? .top : .bottom) : (dy >= 0 ? .bottom : .top)
    }

    // MARK: - 方案④ 迷你圆头尾（纯相对几何，坐标空间无关）

    /// 尾巴吸附点：框边上离红点最近的点（沿边避开圆角区）
    public static func tailAttach(dot: CGPoint, boxRect: CGRect) -> CGPoint {
        let inset = boxCornerRadius + 2
        let cx = min(max(dot.x, boxRect.minX + inset), boxRect.maxX - inset)
        let cy = min(max(dot.y, boxRect.minY + inset), boxRect.maxY - inset)
        if dot.x < boxRect.minX { return CGPoint(x: boxRect.minX, y: cy) }
        if dot.x > boxRect.maxX { return CGPoint(x: boxRect.maxX, y: cy) }
        if dot.y < boxRect.minY { return CGPoint(x: cx, y: boxRect.minY) }
        if dot.y > boxRect.maxY { return CGPoint(x: cx, y: boxRect.maxY) }
        // 红点在框内（罕见）：贴最近边
        let dl = dot.x - boxRect.minX, dr = boxRect.maxX - dot.x
        let dt = dot.y - boxRect.minY, db = boxRect.maxY - dot.y
        let m = min(dl, dr, dt, db)
        if m == dl { return CGPoint(x: boxRect.minX, y: cy) }
        if m == dr { return CGPoint(x: boxRect.maxX, y: cy) }
        if m == dt { return CGPoint(x: cx, y: boxRect.minY) }
        return CGPoint(x: cx, y: boxRect.maxY)
    }

    /// 迷你圆头尾控制点：局部 +x 指向红点。
    /// 返回 (base1, ctrl1, tip, ctrl2, base2)：两条二次贝塞尔构成的固定小尾，
    /// 底边塞进框内 tailBaseTuck（被框体盖住遮缝），尖端经圆角描边后可见长度 = tailProtrude + tailRounding。
    public static func tailSwoosh(attach: CGPoint, dot: CGPoint)
        -> (base1: CGPoint, ctrl1: CGPoint, tip: CGPoint, ctrl2: CGPoint, base2: CGPoint) {
        var ux = dot.x - attach.x, uy = dot.y - attach.y
        let len = max(hypot(ux, uy), 0.001)
        ux /= len; uy /= len
        let px = -uy, py = ux                       // 沿框边方向
        func pt(_ along: CGFloat, _ outward: CGFloat) -> CGPoint {
            CGPoint(x: attach.x + px * along + ux * outward,
                    y: attach.y + py * along + uy * outward)
        }
        let b1 = pt(-tailBaseHalf, -tailBaseTuck)
        let c1 = pt(-tailBaseHalf * 0.5, -tailBaseTuck)
        let tip = pt(0, tailProtrude)
        let c2 = pt(tailBaseHalf * 0.5, -tailBaseTuck)
        let b2 = pt(tailBaseHalf, -tailBaseTuck)
        return (b1, c1, tip, c2, b2)
    }
}
