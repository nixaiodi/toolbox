// Copyright 2026 Toolbox. All rights reserved.
//
// EdgeDockAnimator.swift
// 窗口吸附动画管理器
//
// 从 EdgeDockCoordinator 提取的动画逻辑，负责：
// - 平滑 X 轴动画（cubic ease-out / ease-in）
// - 带透明度的同步动画
// - 动画 Timer 生命周期管理
//
// 使用 Timer + RunLoop.main 实现 60fps 动画，
// 每帧通过 AXUIElementSetAttributeValue 设置窗口位置。
// 虽然是同步 IPC 调用，但在 EdgeDock 场景下（单窗口、短距离）性能足够。

import AppKit
import CoreGraphics

// MARK: - Private APIs (shared with EdgeDockCoordinator)

@_silgen_name("CGSMainConnectionID")
func EdgeDockCGSMainConnectionID() -> CInt

@_silgen_name("CGSSetWindowAlpha")
private func EdgeDockCGSSetWindowAlpha(_ cid: CInt, _ wid: CInt, _ alpha: Float) -> CGError

/// 窗口吸附动画管理器
class EdgeDockAnimator {

  // MARK: - Properties

  /// 当前活跃的动画 Timer（同一时间只有一个动画在运行）
  private var animationTimer: Timer?

  // MARK: - Public API

  /// 当前是否有动画正在运行
  var isAnimating: Bool {
    return animationTimer != nil
  }

  /// 平滑 X 轴动画（cubic ease-out / ease-in）
  ///
  /// 注意：手机镜像等特殊窗口不能直接调用本方法做 peek。连续 60fps 的
  /// AXPosition 写入会触发小米互联的 40pt 贴边钳制；调用方必须先经过
  /// EdgeDockWindowCompatibility.performPeek 选择 jump 或 animated 路径。
  ///
  /// - Parameters:
  ///   - startX: 起始 X 坐标
  ///   - endX: 目标 X 坐标
  ///   - y: Y 坐标（动画期间保持不变）
  ///   - axElement: 目标窗口的 AXUIElement
  ///   - windowID: 窗口 ID（用于同步动画透明度，nil 则不动画透明度）
  ///   - alphaFrom: 起始透明度
  ///   - alphaTo: 目标透明度
  ///   - duration: 动画时长（秒）
  ///   - easeOut: true=ease-out（快开始慢结束），false=ease-in（慢开始快结束）
  ///   - setAXPosition: 设置窗口位置的闭包（由 Coordinator 提供，避免重复定义 AX 工具方法）
  ///   - completion: 动画完成回调
  func animateSmoothX(
    from startX: CGFloat, to endX: CGFloat, y: CGFloat,
    axElement: AXUIElement, windowID: CGWindowID?,
    alphaFrom: Float, alphaTo: Float,
    duration: TimeInterval, easeOut: Bool,
    setAXPosition: @escaping (AXUIElement, CGPoint) -> Void,
    completion: (() -> Void)? = nil
  ) {
    cancelAnimation()

    let fps: CGFloat = 60
    let totalFrames = max(Int(duration * Double(fps)), 1)
    var frame = 0
    let cid = windowID != nil ? EdgeDockCGSMainConnectionID() : 0

    let timer = Timer(timeInterval: 1.0 / Double(fps), repeats: true) { t in
      frame += 1
      let rawProgress = min(CGFloat(frame) / CGFloat(totalFrames), 1.0)
      // Cubic ease-out: fast start, smooth deceleration
      // Cubic ease-in: smooth acceleration, fast end
      let easedProgress: CGFloat = easeOut
        ? (1.0 - pow(1.0 - rawProgress, 3))
        : (rawProgress * rawProgress * rawProgress)
      let x = startX + (endX - startX) * easedProgress
      setAXPosition(axElement, CGPoint(x: x, y: y))
      if windowID != nil {
        let alpha = alphaFrom + (alphaTo - alphaFrom) * Float(easedProgress)
        _ = EdgeDockCGSSetWindowAlpha(cid, CInt(windowID!), alpha)
      }
      if frame >= totalFrames {
        t.invalidate()
        setAXPosition(axElement, CGPoint(x: endX, y: y))
        if windowID != nil { _ = EdgeDockCGSSetWindowAlpha(cid, CInt(windowID!), alphaTo) }
        completion?()
      }
    }
    RunLoop.main.add(timer, forMode: .common)
    animationTimer = timer
  }

  /// 取消当前动画
  func cancelAnimation() {
    animationTimer?.invalidate()
    animationTimer = nil
  }
}
