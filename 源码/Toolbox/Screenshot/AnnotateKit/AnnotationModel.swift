import Foundation
import CoreGraphics

/// M1 标注数据模型（设计文档 §5.2）。
/// 坐标约定：points 为相对选区的归一化坐标（0...1，y 向下与视图一致），换分辨率/缩放不变形。

public enum ToolKind: String, CaseIterable, Sendable {
    case arrow, rectangle, text, mosaic, eraser, counter, callout

    /// 工具栏显示名（本地化在 App 层处理，Kit 保持纯值）
    public var displayName: String {
        switch self {
        case .arrow: return "箭头"
        case .rectangle: return "矩形"
        case .text: return "文字"
        case .mosaic: return "马赛克"
        case .eraser: return "橡皮擦"
        case .counter: return "数字"
        case .callout: return "注释"
        }
    }
}

/// 马赛克打码视觉样式（2026-12-07 升级）
public enum MosaicStyle: Int, CaseIterable, Sendable, Equatable {
    case pixel = 0     // 精致微晶格像素（默认）
    case blur = 1      // 毛玻璃平滑模糊
    case crystal = 2   // 琉璃几何晶体

    public var displayName: String {
        switch self {
        case .pixel:   return "像素格"
        case .blur:    return "毛玻璃"
        case .crystal: return "晶格体"
        }
    }
}

/// 调色板（索引制；CleanShot 风格高饱和色，深浅背景皆清晰）
public enum Palette {
    public static let colors: [(name: String, rgb: (CGFloat, CGFloat, CGFloat))] = [
        ("红", (1.00, 0.27, 0.23)),   // FF453A
        ("蓝", (0.04, 0.52, 1.00)),   // 0A84FF
        ("绿", (0.20, 0.84, 0.29)),   // 32D74B
        ("黄", (1.00, 0.84, 0.04)),   // FFD60A
        ("白", (1.00, 1.00, 1.00)),
        ("黑", (0.15, 0.15, 0.16)),   // 262629
    ]
    public static func cgColor(_ index: Int) -> CGColor {
        let c = colors[max(0, min(index, colors.count - 1))].rgb
        return CGColor(srgbRed: c.0, green: c.1, blue: c.2, alpha: 1)
    }
}

public struct Annotation: Identifiable, Equatable, Sendable {
    public var id = UUID()
    public var kind: ToolKind
    /// 归一化点集：箭头[起,止] / 矩形[角1,角2] / 文字[位置] / 马赛克[折线...] /
    /// 数字[圆心] / 橡皮擦[折线...] 或框选[角1,角2] / 注释[锚点, 框左上角]
    public var points: [CGPoint]
    public var colorIndex: Int
    public var width: CGFloat
    public var mosaicRect: Bool = false
    public var mosaicStyle: MosaicStyle = .pixel
    /// 橡皮擦子模式：false=画笔（points 为擦除轨迹折线），true=框选（points 为对角）
    public var eraserRect: Bool = false
    /// 箭头专用（F4-12）：true = 直线（无三角头），points 仍为[起,止]
    public var arrowAsLine: Bool = false
    /// 矩形族专用（F4-12）：true = 内切椭圆，points 仍为对角两点（几何不变，仅绘制/命中分叉）
    public var rectAsEllipse: Bool = false
    /// 注释气泡的编辑期实际框尺寸（视图点，方案 A 提交后固定复用）：
    /// 解决「编辑时按可用宽度换行、提交后选中/导出却按全局宽度重排」导致的二次偏移。
    public var calloutBoxSize: CGSize?
    public var text: String?
    public var counterValue: Int?

    public init(kind: ToolKind,
                points: [CGPoint],
                colorIndex: Int,
                width: CGFloat = 5,
                mosaicRect: Bool = false,
                mosaicStyle: MosaicStyle = .pixel,
                eraserRect: Bool = false,
                arrowAsLine: Bool = false,
                rectAsEllipse: Bool = false,
                calloutBoxSize: CGSize? = nil,
                text: String? = nil,
                counterValue: Int? = nil) {
        self.kind = kind
        self.points = points
        self.colorIndex = colorIndex
        self.width = width
        self.mosaicRect = mosaicRect
        self.mosaicStyle = mosaicStyle
        self.eraserRect = eraserRect
        self.arrowAsLine = arrowAsLine
        self.rectAsEllipse = rectAsEllipse
        self.calloutBoxSize = calloutBoxSize
        self.text = text
        self.counterValue = counterValue
    }
}
