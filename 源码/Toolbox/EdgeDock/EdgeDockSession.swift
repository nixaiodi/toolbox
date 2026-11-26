// Copyright 2026 Toolbox. All rights reserved.
//
// EdgeDockSession.swift
// Per-window state machine for EdgeDock
//
// Tracks a single docked window's identity, saved frame, screen,
// snap/peek state, and auto-collapse / peek-leave timers.

import AppKit
import CoreGraphics

// MARK: - Screen Info (locked at snap time)

struct ScreenInfo {
  let screenID: String
  let frame: NSRect
  let visibleFrame: NSRect
  let isPrimary: Bool

  /// Check if a point is at a multi-monitor boundary (prevents snap at junction)
  func isAtScreenBoundary(point: NSPoint, tolerance: CGFloat = 5.0) -> Bool {
    for other in NSScreen.screens {
      guard other.localizedName != screenID else { continue }
      let otherFrame = other.frame
      if abs(frame.minX - otherFrame.maxX) < tolerance, point.x < frame.minX + tolerance {
        return true
      }
      if abs(frame.maxX - otherFrame.minX) < tolerance, point.x > frame.maxX - tolerance {
        return true
      }
    }
    return false
  }
}

// MARK: - Window Session

class EdgeDockSession {

  // Identity
  let id: String
  let pid: pid_t
  let windowID: CGWindowID
  var axElement: AXUIElement
  let bundleID: String
  let appName: String
  let windowTitle: String

  // Snap state
  var savedFrame: NSRect          // AppKit coords at snap time (var: screen reconcile updates Y)
  let preDockFrame: NSRect?       // Window position before drag (for restore)
  let edge: String                // "left" or "right"
  var screenID: String            // NSScreen.localizedName (var: screen reconcile updates)
  var displayID: CGDirectDisplayID
  let screenInfo: ScreenInfo
  let colorIndex: Int

  /// 吸附顺序（进程内单调递增，不持久化）。
  /// updateOverlayForEdge 用它挑"最新吸附"的会话来决定 overlay 落在哪块屏：
  /// colorIndex 会因回收复用而小于更早的会话，不能当"最新"用（P1-9）。
  var dockSequence: UInt64 = 0

  // State flags
  var isSnapped: Bool = false
  var isPeeking: Bool = false
  var isLocked: Bool = false
  var lastPeekFrame: NSRect?

  // Timers
  private var peekLeaveTimer: Timer?
  private var onPeekLeave: (() -> Void)?

  init(
    pid: pid_t,
    windowID: CGWindowID,
    axElement: AXUIElement,
    bundleID: String,
    appName: String,
    windowTitle: String,
    savedFrame: NSRect,
    preDockFrame: NSRect?,
    edge: String,
    screenID: String,
    displayID: CGDirectDisplayID = 0,
    screenInfo: ScreenInfo,
    colorIndex: Int
  ) {
    self.id = "\(pid)_\(windowID)"
    self.pid = pid
    self.windowID = windowID
    self.axElement = axElement
    self.bundleID = bundleID
    self.appName = appName
    self.windowTitle = windowTitle
    self.savedFrame = savedFrame
    self.preDockFrame = preDockFrame
    self.edge = edge
    self.screenID = screenID
    self.displayID = displayID
    self.screenInfo = screenInfo
    self.colorIndex = colorIndex
  }

  // MARK: - State Transitions

  func snap() {
    isSnapped = true
    Logger.info("Session \(id): snapped \(appName) to \(edge)", module: "EdgeDock")
  }

  func unsnap() {
    isSnapped = false
    isPeeking = false
    stopPeekLeaveTimer()
    Logger.info("Session \(id): unsnapped \(appName)", module: "EdgeDock")
  }

  // MARK: - Peek Leave Timer

  func startPeekLeaveTimer(callback: @escaping () -> Void) {
    stopPeekLeaveTimer()
    onPeekLeave = callback
    // 必须挂到 .common modes：scheduledTimer 只进 .default，菜单追踪/拖拽
    // 期间（.eventTracking）不会触发，预览会一直挂在屏幕上不收回
    // （2026-09-09 交互瑕疵；EdgeDockAnimator 已是同一写法）。
    let timer = Timer(timeInterval: 0.18, repeats: false) { [weak self] _ in
      self?.onPeekLeave?()
    }
    RunLoop.main.add(timer, forMode: .common)
    peekLeaveTimer = timer
  }

  func stopPeekLeaveTimer() {
    peekLeaveTimer?.invalidate()
    peekLeaveTimer = nil
  }
}
