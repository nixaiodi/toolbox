import Foundation
import CoreGraphics

/// 屏幕几何描述（纯值类型，可单测）
public struct ScreenGeometry: Equatable, Sendable {
    /// NSScreen.frame（点坐标，屏幕全局坐标系）
    public var frame: CGRect
    /// backing scale factor（2 = Retina）
    public var scaleFactor: CGFloat

    public init(frame: CGRect, scaleFactor: CGFloat) {
        self.frame = frame
        self.scaleFactor = scaleFactor
    }
}

/// 三套坐标系换算的唯一入口（设计文档 §4.3：多屏/Retina 坐标是 bug 重灾区，必须收敛+单测）。
/// 坐标系约定：
///  - 全局点坐标：NSScreen 全局坐标系（主屏左下角为原点，y 向上）
///  - 屏内点坐标：相对某块屏幕 frame.origin 的点坐标（y 向上）
///  - 像素坐标：冻结帧图像坐标系（左下角原点，y 向上，与 CGImage 一致）
public enum CoordinateMapper {

    /// 全局点 rect → 某屏的像素 rect（用于裁剪冻结帧）。rect 与 screen 无交集时返回 nil。
    public static func pixelRect(fromGlobal global: CGRect, on geometry: ScreenGeometry) -> CGRect? {
        guard let local = localRect(fromGlobal: global, in: geometry) else { return nil }
        return local.applying(CGAffineTransform(scaleX: geometry.scaleFactor, y: geometry.scaleFactor))
    }

    /// 全局点 rect → 屏内点 rect；无交集返回 nil。
    public static func localRect(fromGlobal global: CGRect, in geometry: ScreenGeometry) -> CGRect? {
        let intersection = global.intersection(geometry.frame)
        guard !intersection.isNull, intersection.width > 0, intersection.height > 0 else { return nil }
        return CGRect(
            x: intersection.origin.x - geometry.frame.origin.x,
            y: intersection.origin.y - geometry.frame.origin.y,
            width: intersection.width,
            height: intersection.height
        )
    }

    /// 屏内像素 rect → 全局点 rect（反向映射）。
    public static func globalRect(fromPixel pixel: CGRect, geometry: ScreenGeometry) -> CGRect {
        let local = CGRect(
            x: pixel.origin.x / geometry.scaleFactor,
            y: pixel.origin.y / geometry.scaleFactor,
            width: pixel.width / geometry.scaleFactor,
            height: pixel.height / geometry.scaleFactor
        )
        return local.offsetBy(dx: geometry.frame.origin.x, dy: geometry.frame.origin.y)
    }

    /// 视图点坐标（视图左上原点，y 向下）→ 屏内点坐标（y 向上）。
    /// M0 覆盖层视图与屏幕等大，故仅需翻转 y。
    public static func localPoint(fromViewPoint p: CGPoint, viewHeight: CGFloat) -> CGPoint {
        CGPoint(x: p.x, y: viewHeight - p.y)
    }

    /// 归一化选区（0...1，相对某屏），供"上次区域"跨分辨率复用。
    public static func normalizedRegion(global: CGRect, on geometry: ScreenGeometry) -> CGRect? {
        guard let local = localRect(fromGlobal: global, in: geometry) else { return nil }
        return CGRect(
            x: local.origin.x / geometry.frame.width,
            y: local.origin.y / geometry.frame.height,
            width: local.width / geometry.frame.width,
            height: local.height / geometry.frame.height
        )
    }

    /// 覆盖层视图 rect → 冻结帧像素 rect。
    /// ⚠️ 输入是 AppKit 非翻转视图坐标：**原点左下、y 向上**。公式 (H - maxY)
    /// 实为"选区上缘距视图顶部的偏移"，与 CGImage.cropping 的顶部原点对齐
    /// （M0 用户实测导出正确）。早期注释误标为"y 向下"，2026-08-23 纠正——
    /// 该误标正是 M1 标注镜像 bug 的认知根源，详见 AGENTS.md 决策日志。
    public static func pixelRect(fromViewRect rect: CGRect,
                                 viewSize: CGSize,
                                 imageSize: CGSize) -> CGRect {
        guard viewSize.width > 0, viewSize.height > 0 else { return .zero }
        let sx = imageSize.width / viewSize.width
        let sy = imageSize.height / viewSize.height
        return CGRect(
            x: floor(rect.minX * sx),
            y: floor((viewSize.height - rect.maxY) * sy),
            width: floor(rect.width * sx),
            height: floor(rect.height * sy)
        )
    }
}
