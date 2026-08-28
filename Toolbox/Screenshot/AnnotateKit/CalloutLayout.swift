import Foundation
import CoreGraphics
import AppKit

/// 注释气泡（callout）共享几何（F4-9）。
/// 渲染器（原始像素，y 向上）、行内编辑器与命中测试（视图点，y 向下）三方共用同一套
/// 尺寸/内边距/定位公式——所见即所得由「同一函数」保证，而非两处实现互相对齐。
///
/// 数据约定（Annotation）：points[0]=锚点（被注释内容处），points[1]=框视觉左上角
/// （归一化，y 向下）。尾巴方向不单独存字段：框在锚点右侧=尾朝左，在左侧=尾朝右
/// （上下方位时取最近边），翻转=把框平移到锚点另一侧，拖动/缩放天然一致。
public enum CalloutLayout {

    /// 字号公式与文字标注同源（width*3.6），保证滚轮缩放行为一致
    public static func fontSize(strokeWidth: CGFloat) -> CGFloat { max(9, strokeWidth * 3.6) }

    /// 框最大宽度（视图点）：选区宽的 45%，超限自动换行
    public static func maxWidth(selectionWidth: CGFloat) -> CGFloat { max(120, selectionWidth * 0.45) }

    /// 内边距（随字号缩放）
    public static func hPadding(fontSize: CGFloat) -> CGFloat { max(10, fontSize * 0.55) }
    public static func vPadding(fontSize: CGFloat) -> CGFloat { max(7, fontSize * 0.38) }
    /// 框圆角（方案②：固定 10，不随字号跳动；保留签名兼容既有调用）
    public static func cornerRadius(fontSize: CGFloat) -> CGFloat { boxCornerRadius }

    /// 框内文字颜色（F4-9 反馈②：跟色板打通；黑色在深框上不可读 → 回落白色）
    public static func textColor(paletteIndex: Int) -> NSColor {
        paletteIndex == 5 ? NSColor.white
            : NSColor(cgColor: Palette.cgColor(paletteIndex)) ?? .white
    }

    /// 尾巴长度（锚点色点外缘 → 框边缘）
    public static let tailLength: CGFloat = 14
    /// 锚点色点半径（方案②：缩小弱化）
    public static let dotRadius: CGFloat = 4
    /// 框圆角常量（方案②）
    public static let boxCornerRadius: CGFloat = 10
    /// 框与锚点色点的总间距（定位用）
    public static var anchorGap: CGFloat { tailLength + dotRadius * 2 }

    /// 多行文本测量（视图点）：CTFramesetter 按限宽排版，返回排版实际尺寸
    public static func textSize(text: String, fontSize: CGFloat, maxWidth: CGFloat) -> CGSize {
        let font = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.white]
        let setter = CTFramesetterCreateWithAttributedString(
            NSAttributedString(string: text, attributes: attrs))
        let limit = CGSize(width: maxWidth, height: .greatestFiniteMagnitude)
        let fit = CTFramesetterSuggestFrameSizeWithConstraints(
            setter, CFRange(location: 0, length: (text as NSString).length),
            nil, limit, nil)
        return CGSize(width: ceil(fit.width), height: ceil(fit.height))
    }

    /// 框外尺寸（视图点）= 文本 + 内边距
    public static func boxSize(text: String, fontSize: CGFloat, maxWidth: CGFloat) -> CGSize {
        let t = textSize(text: text, fontSize: fontSize, maxWidth: maxWidth)
        return CGSize(width: t.width + hPadding(fontSize: fontSize) * 2,
                      height: t.height + vPadding(fontSize: fontSize) * 2)
    }

    /// 气泡方位（方案 A：放置瞬间智能选边一次定死，之后不再自动重算钳位）
    public enum Side: Equatable, Sendable {
        case right   // 框在锚点右侧，尾朝左（默认优先）
        case left    // 框在锚点左侧，尾朝右
        case top     // 框在锚点上方，尾朝下
        case bottom  // 框在锚点下方，尾朝上
    }

    /// 放置瞬间智能选边：右优先；右侧空间不足依次尝试左→上→下；全部不足则选剩余空间最大侧。
    /// side 一旦选定，编辑/输入过程不再自动换边（消除“自己跑位”）。
    public static func smartSide(anchorView: CGPoint, boxSize: CGSize,
                                 selectionBounds: CGRect) -> Side {
        let minW: CGFloat = 96
        let minH: CGFloat = 52
        let right = selectionBounds.maxX - (anchorView.x + anchorGap) - 3
        let left  = (anchorView.x - anchorGap - 3) - selectionBounds.minX
        let top    = (anchorView.y - anchorGap - 3) - selectionBounds.minY   // 框在上方所需高度
        let bottom = selectionBounds.maxY - (anchorView.y + anchorGap) - 3   // 框在下方所需高度
        if right >= minW { return .right }
        if left  >= minW { return .left }
        if top   >= minH { return .top }
        if bottom >= minH { return .bottom }
        // 兜底：选剩余空间最大的一侧
        let spaces: [(Side, CGFloat)] = [(.right, right), (.left, left), (.top, top), (.bottom, bottom)]
        return spaces.max(by: { $0.1 < $1.1 })?.0 ?? .right
    }

    /// 侧向可用宽度（视图点）：用于限制框宽→文字换行，而不是把框往反方向钳位。
    public static func availableWidth(for side: Side, anchorView: CGPoint,
                                      selectionBounds: CGRect) -> CGFloat {
        switch side {
        case .right:
            return max(96, selectionBounds.maxX - (anchorView.x + anchorGap) - 3)
        case .left:
            return max(96, (anchorView.x - anchorGap - 3) - selectionBounds.minX)
        case .top, .bottom:
            // 上下方位：框水平居中，可用宽度=两侧到边缘的较小者×2
            let leftSpace  = anchorView.x - selectionBounds.minX - 3
            let rightSpace = selectionBounds.maxX - anchorView.x - 3
            return max(96, min(leftSpace, rightSpace) * 2 - 6)
        }
    }

    /// 框定位（视图点，y 向下；方案 A 侧向锁定版）：
    /// 水平侧（right/left）只钳垂直；垂直侧（top/bottom）只钳水平——生长轴不钳位，
    /// 宽度由 availableWidth 限制保证仍在选区内，从而不产生“边打字边跑位”。
    public static func boxOrigin(side: Side, anchorView: CGPoint, boxSize: CGSize,
                                 selectionBounds: CGRect) -> CGPoint {
        var x: CGFloat, y: CGFloat
        switch side {
        case .right:
            x = anchorView.x + anchorGap
            y = anchorView.y - boxSize.height / 2
            y = min(max(y, selectionBounds.minY + 3), selectionBounds.maxY - boxSize.height - 3)
        case .left:
            x = anchorView.x - anchorGap - boxSize.width
            y = anchorView.y - boxSize.height / 2
            y = min(max(y, selectionBounds.minY + 3), selectionBounds.maxY - boxSize.height - 3)
        case .top:
            x = anchorView.x - boxSize.width / 2
            y = anchorView.y - anchorGap - boxSize.height
            x = min(max(x, selectionBounds.minX + 3), selectionBounds.maxX - boxSize.width - 3)
        case .bottom:
            x = anchorView.x - boxSize.width / 2
            y = anchorView.y + anchorGap
            x = min(max(x, selectionBounds.minX + 3), selectionBounds.maxX - boxSize.width - 3)
        }
        return CGPoint(x: x, y: y)
    }

    /// 旧版左右翻转定位（保留兼容；新代码一律走 side 版，方案 A）
    public static func boxOrigin(anchorView: CGPoint, boxSize: CGSize,
                                 flipped: Bool, selectionBounds: CGRect) -> CGPoint {
        boxOrigin(side: flipped ? .left : .right, anchorView: anchorView,
                  boxSize: boxSize, selectionBounds: selectionBounds)
    }

    /// 短直三角尾巴（方案②：替换帆形曲线；视图点，y 向下）。
    /// 附着框最近边中段，底边短、直线尖角指向锚点色点外缘。
    /// dotRadius/baseHalf 由调用方传入（渲染器在放大像素空间调用时传 dotRadius*scale、baseHalf*scale）。
    /// 返回 nil = 锚点在框内（无需尾巴）。
    public static func tailTriangle(anchorView: CGPoint, boxRect: CGRect,
                                    dotRadius: CGFloat, baseHalf: CGFloat)
        -> (base1: CGPoint, apex: CGPoint, base2: CGPoint)? {
        let a = anchorView
        let attach: CGPoint
        if a.x < boxRect.minX {
            attach = CGPoint(x: boxRect.minX, y: min(max(a.y, boxRect.minY + boxCornerRadius),
                                                     boxRect.maxY - boxCornerRadius))
        } else if a.x > boxRect.maxX {
            attach = CGPoint(x: boxRect.maxX, y: min(max(a.y, boxRect.minY + boxCornerRadius),
                                                     boxRect.maxY - boxCornerRadius))
        } else if a.y < boxRect.minY {
            attach = CGPoint(x: min(max(a.x, boxRect.minX + boxCornerRadius),
                                    boxRect.maxX - boxCornerRadius), y: boxRect.minY)
        } else if a.y > boxRect.maxY {
            attach = CGPoint(x: min(max(a.x, boxRect.minX + boxCornerRadius),
                                    boxRect.maxX - boxCornerRadius), y: boxRect.maxY)
        } else {
            return nil
        }
        let dx = a.x - attach.x, dy = a.y - attach.y
        let len = max(hypot(dx, dy), 0.001)
        let ux = dx / len, uy = dy / len            // 框 → 锚点单位向量
        let nx = -uy, ny = ux                        // 垂直方向
        let base1 = CGPoint(x: attach.x + nx * baseHalf, y: attach.y + ny * baseHalf)
        let base2 = CGPoint(x: attach.x - nx * baseHalf, y: attach.y - ny * baseHalf)
        let apexDistance = min(len - dotRadius * 1.2, len * 0.85)
        guard apexDistance > 2 else { return nil }
        let apex = CGPoint(x: attach.x + ux * apexDistance, y: attach.y + uy * apexDistance)
        return (base1, apex, base2)
    }
}
