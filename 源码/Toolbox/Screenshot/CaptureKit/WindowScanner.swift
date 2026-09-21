import AppKit
import CoreGraphics

/// 屏幕上可见应用窗口的轻量快照（M3 窗口识别）。
/// 坐标：rect 统一为 **AppKit 全局坐标（左下原点，y 向上）**，
/// 与覆盖层/选区管线一致；CG 的顶部原点在扫描时即完成换算。
public struct WindowInfo: Equatable, Sendable {
    public var rect: CGRect          // AppKit 全局坐标
    public var title: String
    public var ownerName: String
    public let ownerPID: pid_t
    public let windowID: CGWindowID

    public init(rect: CGRect, title: String, ownerName: String, ownerPID: pid_t, windowID: CGWindowID) {
        self.rect = rect; self.title = title; self.ownerName = ownerName
        self.ownerPID = ownerPID; self.windowID = windowID
    }
}

public enum WindowScanner {

    /// CG 窗口 bounds（全局顶部原点）→ AppKit 全局（底部原点）。
    /// 换算基准是【主屏高度】：CG 坐标系锚定主屏左上角（y 向下），AppKit 锚定
    /// 主屏左下角（y 向上），二者共享 x 轴与主屏锚点，垂直平移量恒等于主屏高，
    /// 与外接屏的数量/摆放无关。
    /// ⚠️ 2026-08-23 回归修复：此前误用 max(各屏 maxY) 作基准——单屏时恰好等于
    /// 主屏高所以 M0–M3 未暴露；外接屏顶边一旦高于主屏顶边，全部窗口矩形整体
    /// 偏移「超出量」，实测 +410pt：悬停高亮错位、单击整窗截到别处（外接显示器
    /// 选区错乱 bug 根因）。纯函数，可单测。
    public static func appKitRect(fromCGBounds b: CGRect, primaryHeight: CGFloat) -> CGRect? {
        guard primaryHeight > 0, b.width > 1, b.height > 1 else { return nil }
        // CG y 自顶向下：appKitY_bottom = primaryHeight - cgMaxY
        return CGRect(x: b.origin.x, y: primaryHeight - b.maxY,
                      width: b.width, height: b.height)
    }

    /// 扫描当前屏幕上的可见普通窗口（排除桌面元素、自身进程、无面积窗口）。
    /// 每次会话开始时调用一次并缓存（会话期间不重复扫描——铁律①）。
    public static func scan(excludingPID ownPID: pid_t) -> [WindowInfo] {
        let opt: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(opt, kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        // 主屏高度 = 换算基准（主屏 frame.origin 恒为 (0,0)，兜底取首屏）
        let primaryHeight = (NSScreen.screens.first { $0.frame.origin == .zero }
                             ?? NSScreen.screens.first)?.frame.height ?? 0
        var out: [WindowInfo] = []
        for w in list {
            guard let pid = w[kCGWindowOwnerPID as String] as? pid_t,
                  pid != ownPID,
                  (w[kCGWindowLayer as String] as? Int) == 0,           // 普通层
                  (w[kCGWindowAlpha as String] as? Double).map({ $0 > 0.05 }) ?? true,
                  let raw = w[kCGWindowBounds as String] as? [String: CGFloat],
                  let x = raw["X"], let y = raw["Y"], let width = raw["Width"], let height = raw["Height"]
            else { continue }
            guard let rect = appKitRect(fromCGBounds: CGRect(x: x, y: y, width: width, height: height),
                                        primaryHeight: primaryHeight) else { continue }
            // 过滤极小/全屏背景类条目
            if rect.width < 60 || rect.height < 40 { continue }
            let title = w[kCGWindowName as String] as? String ?? ""
            let owner = w[kCGWindowOwnerName as String] as? String ?? "未知应用"
            out.append(WindowInfo(rect: rect, title: title, ownerName: owner,
                                  ownerPID: pid, windowID: w[kCGWindowNumber as String] as? CGWindowID ?? 0))
        }
        // 保持 CG 返回的前→后 z 序：命中测试取「光标上方最顶层」窗口，
        // 被完全遮挡的窗口自然永远不会被选中（M3 用户反馈修正）。
        return out
    }

    /// 光标处最顶层的可见窗口（windows 必须保持前→后序）。
    public static func window(at point: CGPoint, in windows: [WindowInfo]) -> WindowInfo? {
        windows.first { $0.rect.contains(point) }
    }
}
