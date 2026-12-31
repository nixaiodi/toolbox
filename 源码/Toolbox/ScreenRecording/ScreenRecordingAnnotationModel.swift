// Copyright 2026 Toolbox. All rights reserved.
//
// ScreenRecordingAnnotationModel.swift
// 录屏期批注纯逻辑数据模型与画布状态机（仅依赖 Foundation / CoreGraphics，无 AppKit 依赖）。
// 覆盖：工具模式、预设颜色/线宽、最小采样距离节流（<2pt 丢弃）、退化几何拦截（<3pt）、
//       中点二次贝塞尔平滑路径构造、撤销/清空与 100 笔 FIFO 上限淘汰。

import CoreGraphics
import Foundation

/// 录屏批注工具模式
enum AnnotationToolMode: String, CaseIterable, Identifiable, Sendable {
    case pen
    case rect
    case ellipse

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .pen: return "画笔"
        case .rect: return "方框"
        case .ellipse: return "圆框"
        }
    }

    var symbolName: String {
        switch self {
        case .pen: return "pencil.tip"
        case .rect: return "rectangle"
        case .ellipse: return "circle"
        }
    }
}

/// 录屏批注预设颜色（高对比度标注色板）
enum AnnotationColorPreset: String, CaseIterable, Identifiable, Sendable {
    case red
    case yellow
    case blue
    case green
    case white

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .red: return "红色"
        case .yellow: return "黄色"
        case .blue: return "蓝色"
        case .green: return "绿色"
        case .white: return "白色"
        }
    }

    /// sRGB 分量（供 CoreGraphics 与 AppKit 共同读取）
    var rgba: (r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat) {
        switch self {
        case .red:    return (1.00, 0.27, 0.27, 1.0)
        case .yellow: return (1.00, 0.80, 0.16, 1.0)
        case .blue:   return (0.25, 0.62, 1.00, 1.0)
        case .green:  return (0.24, 0.84, 0.45, 1.0)
        case .white:  return (1.00, 1.00, 1.00, 1.0)
        }
    }

    func makeCGColor() -> CGColor {
        let c = rgba
        return CGColor(srgbRed: c.r, green: c.g, blue: c.b, alpha: c.a)
    }
}

/// 录屏批注预设线宽（逻辑 pt）
enum AnnotationLineWidthPreset: CGFloat, CaseIterable, Identifiable, Sendable {
    case thin = 2.5
    case medium = 4.5
    case thick = 7.5

    var id: CGFloat { rawValue }

    var displayName: String {
        switch self {
        case .thin: return "细"
        case .medium: return "中"
        case .thick: return "粗"
        }
    }
}

/// 中点二次贝塞尔分段（用于纯逻辑验证平滑曲线生成）
struct AnnotationQuadSegment: Equatable, Sendable {
    let start: CGPoint
    let control: CGPoint
    let end: CGPoint
}

/// 单条批注笔迹（不可变值类型）
struct AnnotationStroke: Equatable, Identifiable, Sendable {
    let id: UUID
    let tool: AnnotationToolMode
    let color: AnnotationColorPreset
    let lineWidth: CGFloat
    let points: [CGPoint]
    let rect: CGRect

    init(
        id: UUID = UUID(),
        tool: AnnotationToolMode,
        color: AnnotationColorPreset,
        lineWidth: CGFloat,
        points: [CGPoint],
        rect: CGRect? = nil
    ) {
        self.id = id
        self.tool = tool
        self.color = color
        self.lineWidth = max(1.0, lineWidth)
        self.points = points
        if let rect {
            self.rect = rect.standardized
        } else {
            self.rect = Self.boundingRect(for: points)
        }
    }

    /// 由起止两点构造规范化正宽高矩形
    static func normalizedRect(from start: CGPoint, to end: CGPoint) -> CGRect {
        CGRect(
            x: min(start.x, end.x),
            y: min(start.y, end.y),
            width: abs(end.x - start.x),
            height: abs(end.y - start.y)
        )
    }

    /// 计算点集外接包围盒
    static func boundingRect(for points: [CGPoint]) -> CGRect {
        guard let first = points.first else { return .zero }
        var minX = first.x
        var maxX = first.x
        var minY = first.y
        var maxY = first.y
        for p in points.dropFirst() {
            if p.x < minX { minX = p.x }
            if p.x > maxX { maxX = p.x }
            if p.y < minY { minY = p.y }
            if p.y > maxY { maxY = p.y }
        }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    /// 为多点画笔生成中点平滑二次贝塞尔控制分段
    static func midpointQuadSegments(for points: [CGPoint]) -> [AnnotationQuadSegment] {
        guard points.count >= 3 else { return [] }
        var segments: [AnnotationQuadSegment] = []
        segments.reserveCapacity(points.count - 2)
        var currentStart = midpoint(points[0], points[1])
        for i in 1..<(points.count - 1) {
            let ctrl = points[i]
            let nextMid = midpoint(points[i], points[i + 1])
            segments.append(AnnotationQuadSegment(start: currentStart, control: ctrl, end: nextMid))
            currentStart = nextMid
        }
        return segments
    }

    /// 构造供 CAShapeLayer 使用的矢量路径（零隐式动画、笔停 0% CPU）
    static func makeCGPath(tool: AnnotationToolMode, points: [CGPoint], rect: CGRect?) -> CGPath {
        let path = CGMutablePath()
        switch tool {
        case .pen:
            guard let first = points.first else { return path }
            if points.count == 1 {
                // 单击落点绘制微小圆点确保可见
                let r = 0.5
                path.addEllipse(in: CGRect(x: first.x - r, y: first.y - r, width: r * 2, height: r * 2))
                return path
            }
            path.move(to: first)
            if points.count == 2 {
                path.addLine(to: points[1])
                return path
            }
            let firstMid = midpoint(first, points[1])
            path.addLine(to: firstMid)
            for seg in midpointQuadSegments(for: points) {
                path.addQuadCurve(to: seg.end, control: seg.control)
            }
            if let last = points.last {
                path.addLine(to: last)
            }
        case .rect:
            let r = (rect ?? boundingRect(for: points)).standardized
            if !r.isEmpty {
                path.addRect(r)
            }
        case .ellipse:
            let r = (rect ?? boundingRect(for: points)).standardized
            if !r.isEmpty {
                path.addEllipse(in: r)
            }
        }
        return path
    }

    func makeCGPath() -> CGPath {
        Self.makeCGPath(tool: tool, points: points, rect: rect)
    }

    private static func midpoint(_ a: CGPoint, _ b: CGPoint) -> CGPoint {
        CGPoint(x: (a.x + b.x) * 0.5, y: (a.y + b.y) * 0.5)
    }
}

/// 批注画布状态机（含采样节流、退化几何拦截、撤销与 100 笔 FIFO 上限淘汰）
struct AnnotationCanvasState: Sendable {
    /// 最大保留笔迹数（超出后按 FIFO 淘汰最旧笔迹，防止无限增层）
    static let maxStrokes: Int = 100
    /// 画笔采样最小移动距离（小于此值丢弃，降低冗余点与锯齿）
    static let minSampleDistance: CGFloat = 2.0
    /// 方框 / 圆框最小有效边长（任一边小于此值视为误触退化形状，不入栈）
    static let minShapeExtent: CGFloat = 3.0

    var activeTool: AnnotationToolMode = .pen
    var activeColor: AnnotationColorPreset = .red
    var activeWidth: AnnotationLineWidthPreset = .medium

    private(set) var strokes: [AnnotationStroke] = []
    private(set) var activeDraftTool: AnnotationToolMode?
    private(set) var activeDraftPoints: [CGPoint] = []
    private(set) var activeDraftRect: CGRect?

    var isEmpty: Bool { strokes.isEmpty }
    var count: Int { strokes.count }

    /// 过滤高密度采样点，保留间距 >= minDistance 的点（始终保留首点）
    static func filterPenPoints(_ rawPoints: [CGPoint], minDistance: CGFloat = minSampleDistance) -> [CGPoint] {
        guard let first = rawPoints.first else { return [] }
        let thresholdSq = max(0, minDistance) * max(0, minDistance)
        var filtered: [CGPoint] = [first]
        filtered.reserveCapacity(rawPoints.count)
        for p in rawPoints.dropFirst() {
            guard let last = filtered.last else { continue }
            if squaredDistance(last, p) >= thresholdSq {
                filtered.append(p)
            }
        }
        return filtered
    }

    /// 判定矩形/椭圆是否属于非退化有效图形
    static func isValidShapeRect(_ rect: CGRect, minExtent: CGFloat = minShapeExtent) -> Bool {
        let std = rect.standardized
        return std.width >= minExtent && std.height >= minExtent
    }

    /// 开始一笔交互草稿
    mutating func beginStroke(at point: CGPoint) {
        activeDraftTool = activeTool
        activeDraftPoints = [point]
        activeDraftRect = (activeTool == .pen) ? nil : CGRect(origin: point, size: .zero)
    }

    /// 追加拖拽采样点；画笔模式距离不足 `2pt` 返回 `false` 并丢弃
    @discardableResult
    mutating func appendPoint(_ point: CGPoint) -> Bool {
        guard let tool = activeDraftTool else { return false }
        switch tool {
        case .pen:
            guard let last = activeDraftPoints.last else {
                activeDraftPoints = [point]
                return true
            }
            let thresholdSq = Self.minSampleDistance * Self.minSampleDistance
            guard Self.squaredDistance(last, point) >= thresholdSq else {
                return false
            }
            activeDraftPoints.append(point)
            return true
        case .rect, .ellipse:
            guard let origin = activeDraftPoints.first else { return false }
            if activeDraftPoints.count == 1 {
                activeDraftPoints.append(point)
            } else {
                activeDraftPoints[1] = point
            }
            activeDraftRect = AnnotationStroke.normalizedRect(from: origin, to: point)
            return true
        }
    }

    /// 构造当前进行中草稿的矢量路径（供预览层无动画渲染）
    func currentDraftCGPath() -> CGPath? {
        guard let tool = activeDraftTool else { return nil }
        switch tool {
        case .pen:
            guard !activeDraftPoints.isEmpty else { return nil }
            return AnnotationStroke.makeCGPath(tool: .pen, points: activeDraftPoints, rect: nil)
        case .rect, .ellipse:
            guard let rect = activeDraftRect, rect.width >= 1 || rect.height >= 1 else { return nil }
            return AnnotationStroke.makeCGPath(tool: tool, points: activeDraftPoints, rect: rect)
        }
    }

    /// 结束并提交当前草稿；退化图形将被拦截丢弃，超出 100 笔时 FIFO 淘汰最旧一笔并返回被淘汰 ID
    @discardableResult
    mutating func finishStroke() -> (added: AnnotationStroke?, evictedID: UUID?) {
        defer { cancelDraft() }
        guard let tool = activeDraftTool else { return (nil, nil) }
        switch tool {
        case .pen:
            guard !activeDraftPoints.isEmpty else { return (nil, nil) }
            let stroke = AnnotationStroke(
                tool: .pen,
                color: activeColor,
                lineWidth: activeWidth.rawValue,
                points: activeDraftPoints
            )
            return appendCommittedStroke(stroke)
        case .rect, .ellipse:
            guard let rect = activeDraftRect, Self.isValidShapeRect(rect) else {
                return (nil, nil)
            }
            let stroke = AnnotationStroke(
                tool: tool,
                color: activeColor,
                lineWidth: activeWidth.rawValue,
                points: activeDraftPoints,
                rect: rect
            )
            return appendCommittedStroke(stroke)
        }
    }

    /// 取消当前未提交草稿
    mutating func cancelDraft() {
        activeDraftTool = nil
        activeDraftPoints.removeAll(keepingCapacity: false)
        activeDraftRect = nil
    }

    /// 直接提交一条画笔笔迹（内建 <2pt 采样节流与 100 笔 FIFO 上限）
    @discardableResult
    mutating func commitPenStroke(
        points rawPoints: [CGPoint],
        color: AnnotationColorPreset? = nil,
        lineWidth: CGFloat? = nil
    ) -> (added: AnnotationStroke?, evictedID: UUID?) {
        let filtered = Self.filterPenPoints(rawPoints)
        guard !filtered.isEmpty else { return (nil, nil) }
        let stroke = AnnotationStroke(
            tool: .pen,
            color: color ?? activeColor,
            lineWidth: lineWidth ?? activeWidth.rawValue,
            points: filtered
        )
        return appendCommittedStroke(stroke)
    }

    /// 直接提交一条矩形/椭圆笔迹（内建 <3pt 退化拦截与 100 笔 FIFO 上限）
    @discardableResult
    mutating func commitShapeStroke(
        tool: AnnotationToolMode,
        start: CGPoint,
        end: CGPoint,
        color: AnnotationColorPreset? = nil,
        lineWidth: CGFloat? = nil
    ) -> (added: AnnotationStroke?, evictedID: UUID?) {
        guard tool == .rect || tool == .ellipse else { return (nil, nil) }
        let rect = AnnotationStroke.normalizedRect(from: start, to: end)
        guard Self.isValidShapeRect(rect) else { return (nil, nil) }
        let stroke = AnnotationStroke(
            tool: tool,
            color: color ?? activeColor,
            lineWidth: lineWidth ?? activeWidth.rawValue,
            points: [start, end],
            rect: rect
        )
        return appendCommittedStroke(stroke)
    }

    /// 撤销最近一笔，返回被移除的笔迹
    @discardableResult
    mutating func undo() -> AnnotationStroke? {
        guard !strokes.isEmpty else { return nil }
        return strokes.removeLast()
    }

    /// 清空全部笔迹与草稿，返回被清空列表
    @discardableResult
    mutating func clearAll() -> [AnnotationStroke] {
        cancelDraft()
        let removed = strokes
        strokes.removeAll(keepingCapacity: false)
        return removed
    }

    private mutating func appendCommittedStroke(_ stroke: AnnotationStroke) -> (added: AnnotationStroke?, evictedID: UUID?) {
        strokes.append(stroke)
        var evictedID: UUID?
        if strokes.count > Self.maxStrokes {
            evictedID = strokes.removeFirst().id
        }
        return (stroke, evictedID)
    }

    private static func squaredDistance(_ a: CGPoint, _ b: CGPoint) -> CGFloat {
        let dx = b.x - a.x
        let dy = b.y - a.y
        return dx * dx + dy * dy
    }
}
