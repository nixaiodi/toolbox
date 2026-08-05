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

  /// 配色：默认冰蓝（吸附接近中）与暖金（吸附就绪）。
  private enum Palette {
    static let glow = NSColor(calibratedRed: 90/255, green: 200/255, blue: 250/255, alpha: 0.16)
    static let glowShadow = NSColor(calibratedRed: 90/255, green: 200/255, blue: 250/255, alpha: 0.72)
    static let core = NSColor(calibratedRed: 221/255, green: 245/255, blue: 1, alpha: 0.96)
    static let coreShadow = NSColor(calibratedRed: 90/255, green: 200/255, blue: 250/255, alpha: 0.9)

    static let readyGlow = NSColor(calibratedRed: 1, green: 0.84, blue: 0.36, alpha: 0.26)
    static let readyGlowShadow = NSColor(calibratedRed: 1, green: 0.72, blue: 0.28, alpha: 0.88)
    static let readyCore = NSColor(calibratedRed: 1, green: 0.96, blue: 0.82, alpha: 0.98)
    static let readyCoreShadow = NSColor(calibratedRed: 1, green: 0.66, blue: 0.24, alpha: 0.92)
  }

  private enum AnimationKeys {
    static let dockReadyPulse = "dockReadyPulse"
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
  private var isDockReady = false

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
    clearDockReadyState()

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

  /// 吸附就绪状态提示：窗口已进入可吸附距离（松手即吸附）。
  /// 就绪时线条由冰蓝转为暖金并叠加呼吸脉冲；退出就绪区时恢复冰蓝。
  /// 幂等：重复调用相同状态不会重启动画。
  func setDockReady(_ ready: Bool) {
    guard ready != isDockReady else { return }

    if ready {
      guard window.isVisible else { return }
      isDockReady = true

      // 暖金配色（隐式动画平滑过渡）
      CATransaction.begin()
      CATransaction.setAnimationDuration(0.15)
      CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
      glowLayer.backgroundColor = Palette.readyGlow.cgColor
      glowLayer.shadowColor = Palette.readyGlowShadow.cgColor
      glowLayer.shadowRadius = 13
      coreLayer.backgroundColor = Palette.readyCore.cgColor
      coreLayer.shadowColor = Palette.readyCoreShadow.cgColor
      CATransaction.commit()

      // 呼吸脉冲：glow 亮度 + 尺寸同步起伏，core 轻微跟随
      let glowPulse = CAAnimationGroup()
      let glowBreath = CAKeyframeAnimation(keyPath: "backgroundColor")
      glowBreath.values = [
        Palette.readyGlow.withAlphaComponent(0.20).cgColor,
        Palette.readyGlow.withAlphaComponent(0.34).cgColor
      ]
      let glowScale = CABasicAnimation(keyPath: "transform.scale")
      glowScale.fromValue = 1.0
      glowScale.toValue = 1.28
      glowPulse.animations = [glowBreath, glowScale]
      glowPulse.duration = 0.8
      glowPulse.autoreverses = true
      glowPulse.repeatCount = .greatestFiniteMagnitude
      glowPulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
      glowLayer.add(glowPulse, forKey: AnimationKeys.dockReadyPulse)

      let corePulse = CABasicAnimation(keyPath: "transform.scale")
      corePulse.fromValue = 1.0
      corePulse.toValue = 1.07
      corePulse.duration = 0.8
      corePulse.autoreverses = true
      corePulse.repeatCount = .greatestFiniteMagnitude
      corePulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
      coreLayer.add(corePulse, forKey: AnimationKeys.dockReadyPulse)
    } else {
      clearDockReadyState()
    }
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
      NSValue(caTransform3D: CATransform3DMakeScale(2.5, 1.1, 1)),
      NSValue(caTransform3D: CATransform3DMakeScale(0.6, 0.9, 1)),
      NSValue(caTransform3D: CATransform3DMakeScale(0.72, 0.84, 1))
    ]
    transform.keyTimes = [0, 0.4, 0.7, 1]

    let group = CAAnimationGroup()
    group.animations = [opacity, transform]
    group.duration = 0.25
    group.timingFunction = CAMediaTimingFunction(name: .easeOut)
    containerLayer.add(group, forKey: "confirm")
    scheduleOrderOut(after: 0.26)
  }

  /// 吸附成功时在屏幕边缘播放涟漪波效果。
  /// 使用独立窗口避免被 confirmAndHide 的 scheduleOrderOut 提前清理。
  func showEdgeRipple(edge: String, screen: NSScreen) {
    let windowSize: CGFloat = 120
    let rippleWin = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: windowSize, height: windowSize),
      styleMask: .borderless,
      backing: .buffered,
      defer: false
    )
    rippleWin.isOpaque = false
    rippleWin.backgroundColor = .clear
    rippleWin.hasShadow = false
    rippleWin.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.floatingWindow)) + 3)
    rippleWin.ignoresMouseEvents = true
    rippleWin.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]

    let contentView = NSView(frame: NSRect(x: 0, y: 0, width: windowSize, height: windowSize))
    contentView.wantsLayer = true
    rippleWin.contentView = contentView

    // 创建涟漪层
    let rippleLayer = CAShapeLayer()
    let rippleSize: CGFloat = 60
    let rippleRect = CGRect(x: -rippleSize/2, y: -rippleSize/2, width: rippleSize, height: rippleSize)
    rippleLayer.path = CGPath(ellipseIn: rippleRect, transform: nil)
    rippleLayer.fillColor = NSColor.clear.cgColor
    rippleLayer.strokeColor = NSColor(calibratedRed: 90/255, green: 200/255, blue: 250/255, alpha: 0.6).cgColor
    rippleLayer.lineWidth = 3
    rippleLayer.position = CGPoint(x: windowSize / 2, y: windowSize / 2)

    contentView.layer?.addSublayer(rippleLayer)

    // 定位到吸附点（屏幕边缘中央）
    let centerX: CGFloat
    if edge == "left" {
      centerX = screen.frame.minX - windowSize / 2
    } else {
      centerX = screen.frame.maxX - windowSize / 2
    }
    let centerY = displayedCenterY ?? screen.frame.midY
    rippleWin.setFrameOrigin(NSPoint(x: centerX, y: centerY - windowSize / 2))

    rippleWin.orderFrontRegardless()

    // 动画：扩散 + 淡出
    let scaleAnimation = CABasicAnimation(keyPath: "transform.scale")
    scaleAnimation.fromValue = 0.5
    scaleAnimation.toValue = 3.0

    let opacityAnimation = CABasicAnimation(keyPath: "opacity")
    opacityAnimation.fromValue = 0.6
    opacityAnimation.toValue = 0

    let lineWidthAnimation = CABasicAnimation(keyPath: "lineWidth")
    lineWidthAnimation.fromValue = 3
    lineWidthAnimation.toValue = 0.5

    let group = CAAnimationGroup()
    group.animations = [scaleAnimation, opacityAnimation, lineWidthAnimation]
    group.duration = 0.4
    group.timingFunction = CAMediaTimingFunction(name: .easeOut)
    group.isRemovedOnCompletion = true

    rippleLayer.add(group, forKey: "ripple")

    // 0.45s 后移除窗口（比动画稍长确保视觉完成）
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
      rippleWin.orderOut(nil)
    }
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
    glowLayer.backgroundColor = Palette.glow.cgColor
    glowLayer.shadowColor = Palette.glowShadow.cgColor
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
    coreLayer.backgroundColor = Palette.core.cgColor
    coreLayer.shadowColor = Palette.coreShadow.cgColor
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
    clearDockReadyState()
  }

  /// 清理就绪状态：移除呼吸动画并恢复默认冰蓝外观（幂等）。
  private func clearDockReadyState() {
    guard isDockReady else { return }
    isDockReady = false
    glowLayer.removeAnimation(forKey: AnimationKeys.dockReadyPulse)
    coreLayer.removeAnimation(forKey: AnimationKeys.dockReadyPulse)
    restoreDefaultAppearance()
  }

  /// 恢复默认冰蓝外观（与 configureLayers 配色一致）。
  private func restoreDefaultAppearance() {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    glowLayer.backgroundColor = Palette.glow.cgColor
    glowLayer.shadowColor = Palette.glowShadow.cgColor
    glowLayer.shadowRadius = 9
    coreLayer.backgroundColor = Palette.core.cgColor
    coreLayer.shadowColor = Palette.coreShadow.cgColor
    coreLayer.shadowRadius = 4
    CATransaction.commit()
  }
}
