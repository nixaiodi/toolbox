// Copyright 2026 Toolbox. All rights reserved.
//
// EdgeDockDragIndicator.swift
// 窗口拖向屏幕边缘时的低功耗磁吸指示器

import AppKit

/// 短冰蓝磁吸线。动画全部由 Core Animation 合成，位置跟随复用现有拖拽轮询。
final class EdgeDockDragIndicator {

  private enum Metrics {
    static let windowSize = NSSize(width: 28, height: 180)
    static let lineHeight: CGFloat = 140
    static let coreWidth: CGFloat = 3
    static let glowWidth: CGFloat = 10
    static let edgeInset: CGFloat = 2
    static let followFactor: CGFloat = 0.34
  }

  private let window: NSWindow
  private let containerLayer = CALayer()
  private let glowLayer = CALayer()
  private let coreLayer = CALayer()

  private var currentEdge: String?
  private var currentDisplayID: CGDirectDisplayID?
  private var displayedCenterY: CGFloat?
  private var pendingHideWork: DispatchWorkItem?
  private var transitionGeneration: UInt = 0

  init() {
    window = NSWindow(
      contentRect: NSRect(origin: .zero, size: Metrics.windowSize),
      styleMask: .borderless,
      backing: .buffered,
      defer: false
    )
    window.isOpaque = false
    window.backgroundColor = .clear
    window.hasShadow = false
    window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.floatingWindow)) + 2)
    window.ignoresMouseEvents = true
    window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]

    let contentView = NSView(frame: NSRect(origin: .zero, size: Metrics.windowSize))
    contentView.wantsLayer = true
    contentView.layer = containerLayer
    window.contentView = contentView

    configureLayers()
  }

  /// 首次进入吸附区域：定位并播放一次展开动画。
  func show(edge: String, screen: NSScreen, mouseLocation: NSPoint) {
    cancelPendingHide()

    let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    let configurationChanged = currentEdge != edge || currentDisplayID != displayID
    currentEdge = edge
    currentDisplayID = displayID

    if configurationChanged || !window.isVisible {
      displayedCenterY = clampedCenterY(mouseLocation.y, on: screen)
      updateWindowFrame(edge: edge, screen: screen, centerY: displayedCenterY!)
    } else {
      update(mouseLocation: mouseLocation, screen: screen)
    }

    let transition = capturePresentation(
      defaultOpacity: 0,
      defaultTransform: CATransform3DMakeScale(0.65, 0.28, 1)
    )
    setContainerOpacity(1)
    setContainerTransform(CATransform3DIdentity)
    window.orderFrontRegardless()

    let opacity = CABasicAnimation(keyPath: "opacity")
    opacity.fromValue = transition.opacity
    opacity.toValue = 1

    let transform = CAKeyframeAnimation(keyPath: "transform")
    transform.values = [
      NSValue(caTransform3D: transition.transform),
      NSValue(caTransform3D: CATransform3DMakeScale(1.55, 1.0, 1)),
      NSValue(caTransform3D: CATransform3DIdentity)
    ]
    transform.keyTimes = [0, 0.58, 1]

    let group = CAAnimationGroup()
    group.animations = [opacity, transform]
    group.duration = 0.18
    group.timingFunction = CAMediaTimingFunction(name: .easeOut)
    containerLayer.add(group, forKey: "appear")
  }

  /// 拖拽期间调用：使用低通插值跟随鼠标，不创建额外 Timer 或事件监听。
  func update(mouseLocation: NSPoint, screen: NSScreen) {
    guard let edge = currentEdge, window.isVisible else { return }
    let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    let target = clampedCenterY(mouseLocation.y, on: screen)
    let current = displayedCenterY ?? target
    let delta = target - current
    if currentDisplayID != displayID {
      currentDisplayID = displayID
      displayedCenterY = target
      updateWindowFrame(edge: edge, screen: screen, centerY: target)
      return
    }
    guard abs(delta) >= 0.5 else { return }
    let next = current + delta * Metrics.followFactor
    displayedCenterY = next
    updateWindowFrame(edge: edge, screen: screen, centerY: next)
  }

  /// 离开吸附区域时淡出。
  func hide(animated: Bool = true) {
    cancelPendingHide()
    guard window.isVisible else {
      resetState()
      return
    }

    guard animated else {
      window.orderOut(nil)
      resetState()
      return
    }

    let transition = capturePresentation(
      defaultOpacity: 1,
      defaultTransform: CATransform3DIdentity
    )
    setContainerOpacity(0)
    setContainerTransform(CATransform3DIdentity)
    let opacity = CABasicAnimation(keyPath: "opacity")
    opacity.fromValue = transition.opacity
    opacity.toValue = 0
    let transform = CABasicAnimation(keyPath: "transform")
    transform.fromValue = NSValue(caTransform3D: transition.transform)
    transform.toValue = NSValue(caTransform3D: CATransform3DIdentity)
    let group = CAAnimationGroup()
    group.animations = [opacity, transform]
    group.duration = 0.12
    group.timingFunction = CAMediaTimingFunction(name: .easeOut)
    containerLayer.add(group, forKey: "fadeOut")
    scheduleOrderOut(after: 0.13)
  }

  /// 成功吸附时短促亮起并收束，表达“磁吸完成”。
  func confirmAndHide() {
    cancelPendingHide()
    guard window.isVisible else {
      resetState()
      return
    }

    let transition = capturePresentation(
      defaultOpacity: 1,
      defaultTransform: CATransform3DIdentity
    )
    setContainerOpacity(0)
    setContainerTransform(CATransform3DIdentity)

    let opacity = CAKeyframeAnimation(keyPath: "opacity")
    opacity.values = [transition.opacity, 1.0, 0.0]
    opacity.keyTimes = [0, 0.42, 1]

    let transform = CAKeyframeAnimation(keyPath: "transform")
    transform.values = [
      NSValue(caTransform3D: transition.transform),
      NSValue(caTransform3D: CATransform3DMakeScale(2.1, 1.08, 1)),
      NSValue(caTransform3D: CATransform3DMakeScale(0.72, 0.84, 1))
    ]
    transform.keyTimes = [0, 0.38, 1]

    let group = CAAnimationGroup()
    group.animations = [opacity, transform]
    group.duration = 0.18
    group.timingFunction = CAMediaTimingFunction(name: .easeOut)
    containerLayer.add(group, forKey: "confirm")
    scheduleOrderOut(after: 0.19)
  }

  private func configureLayers() {
    containerLayer.frame = NSRect(origin: .zero, size: Metrics.windowSize)
    containerLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
    containerLayer.position = CGPoint(x: Metrics.windowSize.width / 2, y: Metrics.windowSize.height / 2)

    let lineY = (Metrics.windowSize.height - Metrics.lineHeight) / 2

    glowLayer.frame = CGRect(
      x: (Metrics.windowSize.width - Metrics.glowWidth) / 2,
      y: lineY,
      width: Metrics.glowWidth,
      height: Metrics.lineHeight
    )
    glowLayer.cornerRadius = Metrics.glowWidth / 2
    glowLayer.backgroundColor = NSColor(calibratedRed: 90/255, green: 200/255, blue: 250/255, alpha: 0.16).cgColor
    glowLayer.shadowColor = NSColor(calibratedRed: 90/255, green: 200/255, blue: 250/255, alpha: 0.72).cgColor
    glowLayer.shadowOffset = .zero
    glowLayer.shadowRadius = 9
    glowLayer.shadowOpacity = 0.72
    glowLayer.shadowPath = CGPath(
      roundedRect: glowLayer.bounds,
      cornerWidth: Metrics.glowWidth / 2,
      cornerHeight: Metrics.glowWidth / 2,
      transform: nil
    )

    coreLayer.frame = CGRect(
      x: (Metrics.windowSize.width - Metrics.coreWidth) / 2,
      y: lineY,
      width: Metrics.coreWidth,
      height: Metrics.lineHeight
    )
    coreLayer.cornerRadius = Metrics.coreWidth / 2
    coreLayer.backgroundColor = NSColor(calibratedRed: 221/255, green: 245/255, blue: 1, alpha: 0.96).cgColor
    coreLayer.shadowColor = NSColor(calibratedRed: 90/255, green: 200/255, blue: 250/255, alpha: 0.9).cgColor
    coreLayer.shadowOffset = .zero
    coreLayer.shadowRadius = 4
    coreLayer.shadowOpacity = 0.85
    coreLayer.shadowPath = CGPath(
      roundedRect: coreLayer.bounds,
      cornerWidth: Metrics.coreWidth / 2,
      cornerHeight: Metrics.coreWidth / 2,
      transform: nil
    )

    containerLayer.addSublayer(glowLayer)
    containerLayer.addSublayer(coreLayer)
  }

  private func clampedCenterY(_ mouseY: CGFloat, on screen: NSScreen) -> CGFloat {
    let halfHeight = Metrics.windowSize.height / 2
    return min(max(mouseY, screen.frame.minY + halfHeight), screen.frame.maxY - halfHeight)
  }

  private func updateWindowFrame(edge: String, screen: NSScreen, centerY: CGFloat) {
    let x: CGFloat
    if edge == "left" {
      x = screen.frame.minX - Metrics.windowSize.width / 2 + Metrics.edgeInset
    } else {
      x = screen.frame.maxX - Metrics.windowSize.width / 2 - Metrics.edgeInset
    }
    window.setFrameOrigin(NSPoint(x: x, y: centerY - Metrics.windowSize.height / 2))
  }

  private func setContainerOpacity(_ opacity: Float) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    containerLayer.opacity = opacity
    CATransaction.commit()
  }

  private func setContainerTransform(_ transform: CATransform3D) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    containerLayer.transform = transform
    CATransaction.commit()
  }

  private func capturePresentation(
    defaultOpacity: Float,
    defaultTransform: CATransform3D
  ) -> (opacity: Float, transform: CATransform3D) {
    let presentation = containerLayer.presentation()
    let opacity = presentation?.opacity ?? defaultOpacity
    let transform = presentation?.transform ?? defaultTransform
    containerLayer.removeAllAnimations()
    return (opacity, transform)
  }

  private func scheduleOrderOut(after delay: TimeInterval) {
    transitionGeneration &+= 1
    let generation = transitionGeneration
    let work = DispatchWorkItem { [weak self] in
      guard let self = self,
            self.transitionGeneration == generation,
            self.pendingHideWork?.isCancelled == false else { return }
      self.window.orderOut(nil)
      self.resetState()
    }
    pendingHideWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
  }

  private func cancelPendingHide() {
    transitionGeneration &+= 1
    pendingHideWork?.cancel()
    pendingHideWork = nil
  }

  private func resetState() {
    currentEdge = nil
    currentDisplayID = nil
    displayedCenterY = nil
    pendingHideWork = nil
    containerLayer.removeAllAnimations()
    setContainerOpacity(1)
    setContainerTransform(CATransform3DIdentity)
  }
}
