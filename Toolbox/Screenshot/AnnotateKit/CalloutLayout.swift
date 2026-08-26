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
    /// 框圆角（聊天气泡比例，2026-08-26 用户反馈「圆润一些」）
    public static func cornerRadius(fontSize: CGFloat) -> CGFloat { min(max(8, fontSize * 0.55), 16) }

    /// 框内文字颜色（F4-9 反馈②：跟色板打通；黑色在深框上不可读 → 回落白色）
    public static func textColor(paletteIndex: Int) -> NSColor {
        paletteIndex == 5 ? NSColor.white
            : NSColor(cgColor: Palette.cgColor(paletteIndex)) ?? .white
    }

    /// 尾巴长度（锚点色点外缘 → 框边缘）
    public static let tailLength: CGFloat = 14
    /// 锚点色点半径
    public static let dotRadius: CGFloat = 5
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

    /// 框定位（视图点，y 向下）：默认尾朝左（框在锚点右侧）；flipped=尾朝右（框在左侧）。
    /// 框垂直居中于锚点，整体钳进选区内边 3pt。
    /// 返回 (框视觉左上角, 是否被钳位修正过)。
    public static func boxOrigin(anchorView: CGPoint, boxSize: CGSize,
                                 flipped: Bool, selectionBounds: CGRect) -> CGPoint {
        var x = flipped ? anchorView.x - anchorGap - boxSize.width
                        : anchorView.x + anchorGap
        let y = anchorView.y - boxSize.height / 2
        x = min(max(x, selectionBounds.minX + 3), selectionBounds.maxX - boxSize.width - 3)
        let yClamped = min(max(y, selectionBounds.minY + 3),
                           selectionBounds.maxY - boxSize.height - 3)
        return CGPoint(x: x, y: yClamped)
    }

    /// 曲线尾巴（聊天气泡「帆形」，2026-08-26 用户反馈③；视图点，y 向下）。
    /// 附着框最近边中段，两侧控制点向外撑出弧面，尖端止于色点外缘留呼吸间隙。
    /// dotRadius 由调用方传入（渲染器在放大像素空间调用时传 dotRadius*scale）。
    /// 路径语义：move(p0) → curve(c1,c1 → p2 尖端) → curve(c3,c3 → p3) → close。
    /// 返回 nil = 锚点在框内（无需尾巴）。
    public static func tailCurve(anchorView: CGPoint, boxRect: CGRect,
                                 fontSize: CGFloat, dotRadius: CGFloat)
        -> (p0: CGPoint, c1: CGPoint, p2: CGPoint, c3: CGPoint, p3: CGPoint)? {
        let a = anchorView
        let attach: CGPoint
        if a.x < boxRect.minX {
            attach = CGPoint(x: boxRect.minX, y: min(max(a.y, boxRect.minY + cornerRadius(fontSize: fontSize)),
                                                     boxRect.maxY - cornerRadius(fontSize: fontSize)))
        } else if a.x > boxRect.maxX {
            attach = CGPoint(x: boxRect.maxX, y: min(max(a.y, boxRect.minY + cornerRadius(fontSize: fontSize)),
                                                     boxRect.maxY - cornerRadius(fontSize: fontSize)))
        } else if a.y < boxRect.minY {
            attach = CGPoint(x: min(max(a.x, boxRect.minX + cornerRadius(fontSize: fontSize)),
                                    boxRect.maxX - cornerRadius(fontSize: fontSize)), y: boxRect.minY)
        } else if a.y > boxRect.maxY {
            attach = CGPoint(x: min(max(a.x, boxRect.minX + cornerRadius(fontSize: fontSize)),
                                    boxRect.maxX - cornerRadius(fontSize: fontSize)), y: boxRect.maxY)
        } else {
            return nil
        }
        let dx = a.x - attach.x, dy = a.y - attach.y
        let len = max(hypot(dx, dy), 0.001)
        let ux = dx / len, uy = dy / len            // 框 → 锚点单位向量
        let nx = -uy, ny = ux                        // 垂直方向
        let hw = max(3.2, fontSize * 0.17)          // 底边半宽随字号（细长弯角）
        let base1 = CGPoint(x: attach.x + nx * hw, y: attach.y + ny * hw)
        let base2 = CGPoint(x: attach.x - nx * hw, y: attach.y - ny * hw)
        let apexDistance = min(len - dotRadius * 1.4, len * 0.78)
        guard apexDistance > 2 else { return nil }
        let apex = CGPoint(x: attach.x + ux * apexDistance, y: attach.y + uy * apexDistance)
        // 两侧控制点向外撑 hw*0.65 → 帆形弧面
        let c1 = CGPoint(x: (base1.x + apex.x) / 2 + nx * hw * 0.55,
                         y: (base1.y + apex.y) / 2 + ny * hw * 0.55)
        let c3 = CGPoint(x: (apex.x + base2.x) / 2 - nx * hw * 0.55,
                         y: (apex.y + base2.y) / 2 - ny * hw * 0.55)
        return (base1, c1, apex, c3, base2)
    }
}
