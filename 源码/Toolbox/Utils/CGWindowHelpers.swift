// Copyright 2026 Toolbox. All rights reserved.
//
// CGWindowHelpers.swift
// 工具箱 CGWindow 信息解析 + 坐标转换工具
//
// 提供两套坐标系之间的转换：
// - NSEvent 坐标系：左下角原点，Y 向上递增（AppKit / Cocoa）
// - CGWindow 坐标系：左上角原点，Y 向下递增（CoreGraphics）
//
// 同时提供从 CGWindow 字典解析 bounds 和 PID 的工具方法。

import AppKit
import CoreGraphics

/// CGWindow 信息解析 + 坐标转换工具，不可实例化
enum CGWindowHelpers {

  // MARK: - Coordinate Conversion

  /// 计算全局坐标空间的总高度（从最顶部屏幕到最底部屏幕）
  /// CGWindow 坐标系的原点在所有屏幕的"全局最顶部"的左上角，
  /// Y 向下递增。而 NSEvent 坐标系以主屏幕左下角为原点，Y 向上递增。
  /// 多屏幕布局中，有些屏幕在主屏幕上方（Y_NSEvent > mainScreenHeight），
  /// 有些在下方（Y_NSEvent < 0）。
  private static var globalCoordinateHeight: CGFloat {
    // 遍历所有屏幕，找到全局坐标空间的总高度
    // CGWindow 的 Y=0 在全局最顶部，Y 向下到全局最底部
    let screens = NSScreen.screens
    guard !screens.isEmpty else { return 0 }
    // 全局坐标空间：union of all screen frames (AppKit coordinates)
    // AppKit 坐标中，主屏幕左下角为原点，其他屏幕的 Y 可能 > mainScreenHeight 或 < 0
    // CGWindow 坐标中，Y=0 在全局最顶部（AppKit 中 Y 最大的位置）
    var minY: CGFloat = .greatestFiniteMagnitude
    var maxY: CGFloat = -.greatestFiniteMagnitude
    for screen in screens {
      minY = min(minY, screen.frame.minY)
      maxY = max(maxY, screen.frame.maxY)
    }
    return maxY - minY
  }

  /// 获取全局坐标空间中 CGWindow Y=0 对应的 AppKit Y 值
  /// CGWindow Y=0 是主屏幕顶部，对应 AppKit 中主屏幕的 maxY。
  /// DOT-2b（单/双/三屏）：`NSScreen.screens.first` **不一定是** origin==(0,0) 的主屏
  /// （Apple 文档：primary ≠ necessarily the screen at (0,0)）。必须按 origin 定位，
  /// 否则多屏时 y 轴整体偏移 → 命中/画点错位（体感「无红点」）。
  private static var cgWindowZeroYInAppKit: CGFloat {
    if let primary = NSScreen.screens.first(where: { $0.frame.origin == .zero }) {
      return primary.frame.maxY
    }
    // 兜底：取 AppKit 坐标里 maxY 最大者中 origin.y==0 的；再不然用 screens.first
    if let y0 = NSScreen.screens.filter({ $0.frame.origin.y == 0 }).map({ $0.frame.maxY }).max() {
      return y0
    }
    return NSScreen.screens.first?.frame.maxY ?? 0
  }

  /// 获取主屏幕的最大 Y 值（AppKit 坐标）
  static func globalMaxScreenY() -> CGFloat {
    return cgWindowZeroYInAppKit
  }

  /// 将 NSEvent 坐标（左下角原点）转换为 CGWindow 坐标（左上角原点）
  /// 支持多显示器：CGWindow 的 Y=0 在全局最顶部
  /// - Parameter point: NSEvent 坐标系的点
  /// - Returns: CGWindow 坐标系的点
  static func flippedToCG(_ point: NSPoint) -> CGPoint {
    let zeroY = cgWindowZeroYInAppKit
    return CGPoint(x: point.x, y: zeroY - point.y)
  }

  /// 将 CGWindow 坐标（左上角原点）转换为 NSEvent 坐标（左下角原点）
  /// 支持多显示器
  /// - Parameter point: CGWindow 坐标系的点
  /// - Returns: NSEvent/AppKit 坐标系的点
  static func cgToFlipped(_ point: CGPoint) -> NSPoint {
    let zeroY = cgWindowZeroYInAppKit
    return NSPoint(x: point.x, y: zeroY - point.y)
  }

  /// 将 CGWindow 坐标系的 CGRect 转换为 AppKit 坐标系的 NSRect
  /// 用于设置 NSWindow 的 frame，支持多显示器
  /// - Parameter rect: CGWindow 坐标系的矩形
  /// - Returns: AppKit 坐标系的矩形
  static func cgRectToFlipped(_ rect: CGRect) -> NSRect {
    let zeroY = cgWindowZeroYInAppKit
    let flippedY = zeroY - rect.origin.y - rect.height
    return NSRect(x: rect.origin.x, y: flippedY, width: rect.width, height: rect.height)
  }

  /// 将 AppKit 坐标系的点转换为 CGWindow 坐标系的点
  static func flippedPointToCG(_ point: CGPoint) -> CGPoint {
    let zeroY = cgWindowZeroYInAppKit
    return CGPoint(x: point.x, y: zeroY - point.y)
  }

  /// 将 AppKit 坐标系的 NSRect 转换为 CGWindow 坐标系的 CGRect
  /// 用于将 AXUIElement 返回的 AppKit 坐标转为 CGWindow 坐标
  /// - Parameter rect: AppKit 坐标系的矩形
  /// - Returns: CGWindow 坐标系的矩形
  static func flippedRectToCG(_ rect: NSRect) -> CGRect {
    let zeroY = cgWindowZeroYInAppKit
    let cgY = zeroY - rect.origin.y - rect.height
    return CGRect(x: rect.origin.x, y: cgY, width: rect.width, height: rect.height)
  }

  // MARK: - Window Info Parsing

  // MARK: - CGWindowList Cache

  /// CGWindowListCopyWindowInfo 缓存（100ms TTL）
  /// 这是 macOS 最重的用户态 API 之一，同一时刻多次查询应复用结果
  ///
  /// ⚠ 并发契约（2026-09-20 BUG-1）：本缓存是**进程级静态状态**，而调用方分布在
  /// 两条线程上——后台快照链（`DockAXInspector.fetchThumbnails` →
  /// `resolveEmptyTitles`）与主线程（悬停匹配 `matchThumbnailToCGWindow`、
  /// `WindowActionExecutor`、`EdgeDockCoordinator`）。`[[String: Any]]` 是 Swift
  /// 数组（值语义），无锁并发读写属 UB，可触发运行时独占访问 trap。故读写一律持锁。
  private static var cachedWindowList: [[String: Any]]?
  private static var cachedWindowListTime: Date = .distantPast
  private static let windowListCacheTTL: TimeInterval = 0.1
  private static let windowListLock = NSLock()

  /// 获取缓存的窗口列表，过期则重新获取
  ///
  /// 取快照副本后即释放锁再返回：调用方拿到的是数组的值拷贝（COW），
  /// 后续读取不触碰共享状态；同时避免把 `CGWindowListCopyWindowInfo`
  /// 的结果拷贝构造留在临界区内。
  static func getCachedWindowList() -> [[String: Any]]? {
    windowListLock.lock()
    defer { windowListLock.unlock() }
    let now = Date()
    if let cached = cachedWindowList,
       now.timeIntervalSince(cachedWindowListTime) < windowListCacheTTL {
      return cached
    }
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
    cachedWindowList = list
    cachedWindowListTime = now
    return list
  }

  /// 使窗口列表缓存失效（窗口创建/销毁/移动后调用）
  static func invalidateWindowListCache() {
    windowListLock.lock()
    defer { windowListLock.unlock() }
    cachedWindowList = nil
    cachedWindowListTime = .distantPast
  }

  /// 从 CGWindow 字典解析窗口 bounds
  /// - Parameter windowInfo: CGWindowListCopyWindowInfo 返回的窗口字典
  /// - Returns: 解析成功返回 CGRect，否则返回 nil
  static func parseBounds(from windowInfo: [String: Any]) -> CGRect? {
    guard let boundsDict = windowInfo[kCGWindowBounds as String] as? [String: CGFloat] else {
      return nil
    }
    guard let x = boundsDict["X"],
          let y = boundsDict["Y"],
          let width = boundsDict["Width"],
          let height = boundsDict["Height"] else {
      return nil
    }
    return CGRect(x: x, y: y, width: width, height: height)
  }

  /// 从 CGWindow 字典解析进程 PID
  /// - Parameter windowInfo: CGWindowListCopyWindowInfo 返回的窗口字典
  /// - Returns: 解析成功返回 pid_t，否则返回 nil
  static func parsePID(from windowInfo: [String: Any]) -> pid_t? {
    return windowInfo[kCGWindowOwnerPID as String] as? pid_t
  }

  /// 从 CGWindow 字典解析窗口 ID
  /// - Parameter windowInfo: CGWindowListCopyWindowInfo 返回的窗口字典
  /// - Returns: 解析成功返回 CGWindowID，否则返回 nil
  static func parseWindowID(from windowInfo: [String: Any]) -> CGWindowID? {
    return windowInfo[kCGWindowNumber as String] as? CGWindowID
  }

  /// 从 CGWindow 字典解析窗口所有者名称
  /// - Parameter windowInfo: CGWindowListCopyWindowInfo 返回的窗口字典
  /// - Returns: 解析成功返回名称字符串，否则返回 nil
  static func parseOwnerName(from windowInfo: [String: Any]) -> String? {
    return windowInfo[kCGWindowOwnerName as String] as? String
  }

  /// 从 CGWindow 字典解析窗口标题
  /// - Parameter windowInfo: CGWindowListCopyWindowInfo 返回的窗口字典
  /// - Returns: 解析成功返回标题字符串（可能为空），否则返回 nil
  static func parseWindowName(from windowInfo: [String: Any]) -> String? {
    return windowInfo[kCGWindowName as String] as? String
  }

  /// 从 CGWindow 字典解析窗口透明度
  /// - Parameter windowInfo: CGWindowListCopyWindowInfo 返回的窗口字典
  /// - Returns: 解析成功返回 alpha 值，否则返回 1.0（完全不透明）
  static func parseAlpha(from windowInfo: [String: Any]) -> CGFloat {
    return windowInfo[kCGWindowAlpha as String] as? CGFloat ?? 1.0
  }

  /// 从 CGWindow 字典解析窗口 layer
  /// - Parameter windowInfo: CGWindowListCopyWindowInfo 返回的窗口字典
  /// - Returns: 解析成功返回 layer 值，否则返回 0
  static func parseLayer(from windowInfo: [String: Any]) -> Int {
    return windowInfo[kCGWindowLayer as String] as? Int ?? 0
  }

  /// 从 CGWindow 字典解析是否在屏幕上
  /// - Parameter windowInfo: CGWindowListCopyWindowInfo 返回的窗口字典
  /// - Returns: 解析成功返回 Bool，否则返回 false
  static func parseIsOnScreen(from windowInfo: [String: Any]) -> Bool {
    return windowInfo[kCGWindowIsOnscreen as String] as? Bool ?? false
  }
}
