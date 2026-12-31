// Copyright 2026 Toolbox. All rights reserved.
//
// EdgeDockPeekOverlay.swift
// Overlay window displayed above peeked windows on Control+Option
//
// Dark frosted capsule with lock/restore icons (Style 3 Rounded).

import AppKit

class EdgeDockPeekOverlay: NSWindow {
  
  var onLockToggle: (() -> Void)?
  var onRestore: (() -> Void)?
  
  private var isLocked: Bool = false
  private var iconView: PeekOverlayIconView?
  
  init(session: EdgeDockSession, peekFrame: NSRect) {
    let frame = EdgeDockPeekOverlay.calculateFrame(peekFrame: peekFrame)
    super.init(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
    
    isOpaque = false
    backgroundColor = .clear
    hasShadow = false
    level = NSWindow.Level(rawValue: EdgeDockWindowLevels.peekOverlay)
    ignoresMouseEvents = false
    collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    
    let cv = PeekOverlayContentView(frame: NSRect(origin: .zero, size: frame.size))
    cv.wantsLayer = true
    contentView = cv
    
    let iconV = PeekOverlayIconView(frame: NSRect(origin: .zero, size: frame.size))
    iconV.onLockTap = { [weak self] in self?.onLockToggle?() }
    iconV.onRestoreTap = { [weak self] in self?.onRestore?() }
    cv.addSubview(iconV)
    iconView = iconV

    if let targetScreen = NSScreen.screens.first(where: { $0.frame.intersects(peekFrame) }) ?? NSScreen.main {
      WindowBackingScale.apply(self, for: targetScreen)
    }
  }
  
  func setLocked(_ locked: Bool) {
    isLocked = locked
    iconView?.setLocked(locked, animated: true)
  }
  
  private static func calculateFrame(peekFrame: NSRect) -> NSRect {
    let w: CGFloat = 68
    let h: CGFloat = 30
    let gap: CGFloat = 6
    return NSRect(
      x: peekFrame.midX - w / 2,
      y: peekFrame.maxY + gap,
      width: w,
      height: h
    )
  }
}

// MARK: - Icon View

private class PeekOverlayIconView: NSView {
  
  var onLockTap: (() -> Void)?
  var onRestoreTap: (() -> Void)?
  
  private var isLocked: Bool = false
  private enum HoveredPart { case none, lock, restore }
  private var hoveredPart: HoveredPart = .none
  
  private let lockIconSize = NSSize(width: 18, height: 18)
  private let restoreIconSize = NSSize(width: 18, height: 18)
  private let capsulePadH: CGFloat = 7
  private let capsulePadV: CGFloat = 5
  private let iconGap: CGFloat = 4

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    for area in trackingAreas { removeTrackingArea(area) }
    addTrackingArea(NSTrackingArea(
      rect: .zero,
      options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
      owner: self,
      userInfo: nil
    ))
  }

  override func mouseMoved(with event: NSEvent) {
    let pt = convert(event.locationInWindow, from: nil)
    let next: HoveredPart = (pt.x < bounds.midX) ? .lock : .restore
    if next != hoveredPart {
      hoveredPart = next
      needsDisplay = true
    }
  }

  override func mouseExited(with event: NSEvent) {
    if hoveredPart != .none {
      hoveredPart = .none
      needsDisplay = true
    }
  }
  
  func setLocked(_ locked: Bool, animated: Bool) {
    isLocked = locked
    needsDisplay = true
    
    if animated {
      // Bump animation: scale up slightly then back
      let scaleAnim = CAKeyframeAnimation(keyPath: "transform.scale")
      scaleAnim.values = [1.0, 1.2, 0.94, 1.0]
      scaleAnim.keyTimes = [0, 0.3, 0.65, 1.0]
      scaleAnim.duration = 0.28
      scaleAnim.timingFunction = CAMediaTimingFunction(name: .easeOut)
      layer?.add(scaleAnim, forKey: "bump")
    }
  }
  
  override func draw(_ dirtyRect: NSRect) {
    super.draw(dirtyRect)
    guard let ctx = NSGraphicsContext.current?.cgContext else { return }
    
    // Capsule background
    let capRect = bounds
    let capRadius = capRect.height / 2
    let capPath = CGPath(roundedRect: capRect, cornerWidth: capRadius, cornerHeight: capRadius, transform: nil)
    ctx.addPath(capPath)
    ctx.setFillColor(red: 0.08, green: 0.08, blue: 0.1, alpha: 0.72)
    ctx.fillPath()
    ctx.addPath(capPath)
    ctx.setStrokeColor(red: 1, green: 1, blue: 1, alpha: 0.18)
    ctx.setLineWidth(0.8)
    ctx.strokePath()
    
    // Lock icon position (left)
    let lockX = capsulePadH
    let lockY = (bounds.height - lockIconSize.height) / 2
    let lockRect = NSRect(x: lockX, y: lockY, width: lockIconSize.width, height: lockIconSize.height)
    if hoveredPart == .lock {
      ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 0.18)
      ctx.fillEllipse(in: lockRect.insetBy(dx: -3, dy: -3))
    }
    drawLockIcon(at: lockRect)
    
    // Restore icon position (right, symmetrically)
    let restoreX = bounds.width - capsulePadH - restoreIconSize.width
    let restoreY = (bounds.height - restoreIconSize.height) / 2
    let restoreRect = NSRect(x: restoreX, y: restoreY, width: restoreIconSize.width, height: restoreIconSize.height)
    if hoveredPart == .restore {
      ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 0.18)
      ctx.fillEllipse(in: restoreRect.insetBy(dx: -3, dy: -3))
    }
    drawRestoreIcon(at: restoreRect)
  }
  
  // MARK: - Lock Icon (Style 3 Rounded)
  
  private func drawLockIcon(at rect: NSRect) {
    guard let ctx = NSGraphicsContext.current?.cgContext else { return }
    
    let hovered = (hoveredPart == .lock)
    let bodyAlpha: CGFloat = isLocked ? (hovered ? 1.0 : 0.92) : (hovered ? 0.95 : 0.78)
    let strokeAlpha: CGFloat = isLocked ? (hovered ? 1.0 : 0.92) : (hovered ? 0.95 : 0.78)
    let dotAlpha: CGFloat = isLocked ? 0.85 : 0.72
    
    // Map 14x14 HTML coords → rect, flipping Y (HTML: top-left, CG: bottom-left)
    ctx.saveGState()
    ctx.translateBy(x: rect.minX, y: rect.maxY)
    ctx.scaleBy(x: rect.width / 14.0, y: -rect.height / 14.0)
    
    // Body: rect(3, 6.5, 8, 5.5) rx=2.75
    ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: bodyAlpha)
    let body = CGPath(roundedRect: CGRect(x: 3, y: 6.5, width: 8, height: 5.5),
                       cornerWidth: 2.75, cornerHeight: 2.75, transform: nil)
    ctx.addPath(body)
    ctx.fillPath()
    
    // Shackle
    ctx.setStrokeColor(red: 1, green: 1, blue: 1, alpha: strokeAlpha)
    ctx.setLineWidth(1.6)
    ctx.setLineCap(.round)
    
    let shackle = CGMutablePath()
    shackle.move(to: CGPoint(x: 4.5, y: 6.5))
    shackle.addLine(to: CGPoint(x: 4.5, y: 4.5))
    
    if isLocked {
      shackle.addCurve(to: CGPoint(x: 9.5, y: 4.5),
                       control1: CGPoint(x: 4.5, y: 1.5),
                       control2: CGPoint(x: 9.5, y: 1.5))
      shackle.addLine(to: CGPoint(x: 9.5, y: 6.5))
    } else {
      shackle.addCurve(to: CGPoint(x: 9, y: 5.6),
                       control1: CGPoint(x: 4.5, y: 1.5),
                       control2: CGPoint(x: 9, y: 1.5))
    }
    ctx.addPath(shackle)
    ctx.strokePath()
    
    // Dot: circle(7, 9.2, r=0.9)
    ctx.setFillColor(red: 0, green: 0, blue: 0, alpha: dotAlpha)
    ctx.addEllipse(in: CGRect(x: 6.1, y: 8.3, width: 1.8, height: 1.8))
    ctx.fillPath()
    
    ctx.restoreGState()
  }
  
  // MARK: - Restore Icon
  
  private func drawRestoreIcon(at rect: NSRect) {
    guard let ctx = NSGraphicsContext.current?.cgContext else { return }
    
    ctx.saveGState()
    ctx.translateBy(x: rect.minX, y: rect.maxY)
    ctx.scaleBy(x: rect.width / 14.0, y: -rect.height / 14.0)
    
    let restoreAlpha: CGFloat = (hoveredPart == .restore) ? 0.98 : 0.78
    ctx.setStrokeColor(red: 1, green: 1, blue: 1, alpha: restoreAlpha)
    ctx.setLineWidth(1.3)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    
    // Arrow
    let arrow = CGMutablePath()
    arrow.move(to: CGPoint(x: 9, y: 7.5))
    arrow.addLine(to: CGPoint(x: 4.5, y: 7.5))
    arrow.move(to: CGPoint(x: 6.5, y: 9.5))
    arrow.addLine(to: CGPoint(x: 4.5, y: 7.5))
    arrow.addLine(to: CGPoint(x: 6.5, y: 5.5))
    ctx.addPath(arrow)
    ctx.strokePath()
    
    // Window frame: rect(5.5, 2.5, 5.5, 4) rx=0.8
    ctx.setLineWidth(1.1)
    let frame = CGPath(roundedRect: CGRect(x: 5.5, y: 2.5, width: 5.5, height: 4),
                        cornerWidth: 0.8, cornerHeight: 0.8, transform: nil)
    ctx.addPath(frame)
    ctx.strokePath()
    
    ctx.restoreGState()
  }
  
  // MARK: - Hit Testing
  
  override func mouseDown(with event: NSEvent) {
    let pt = convert(event.locationInWindow, from: nil)
    
    // Lock icon area (left half)
    let lockRect = NSRect(x: 0, y: 0, width: bounds.width / 2, height: bounds.height)
    if lockRect.contains(pt) {
      onLockTap?()
      return
    }
    
    // Restore icon area (right half)
    let restoreRect = NSRect(x: bounds.midX, y: 0, width: bounds.width / 2, height: bounds.height)
    if restoreRect.contains(pt) {
      onRestoreTap?()
      return
    }
  }
}

// MARK: - Content View

private class PeekOverlayContentView: NSView {
  override func hitTest(_ point: NSPoint) -> NSView? {
    for subview in subviews {
      if subview.frame.contains(point), !subview.isHidden, subview.alphaValue > 0 {
        return subview
      }
    }
    return nil
  }
}
