// Copyright 2026 Toolbox. All rights reserved.
//
// ThreeFingerSwipeDetector.swift
// 三指上滑手势监听（CGEventTap + NSEventMaskGesture + NSEvent.allTouches）
//
// 为什么换这条路线（2026-09-18 探针实证）：私有 MultitouchSupport.framework 的触点回调
// 在 macOS 27 上彻底失效（dlopen/dlsym 成功、设备注册成功、120s 窗口 0 回调）。
// 可靠路线（alt-tab-macos commit 1a85669，macOS 26.5 实测）：CGEventTap 监听手势事件，
// CGEvent → NSEvent → allTouches() 拿到每个触点的 phase/normalizedPosition/identity。
//
// 纪律（alt-tab 实证教训）：
// - **listen-only**：active tap 会让 WindowServer 等待本进程回调，手势事件在手指
//   接触期间持续流动——active tap 会拖慢整个鼠标。listen-only 下 WindowServer 不等我们。
// - 始终常驻但空闲零功耗：无触摸即无回调，无任何 Timer/轮询。
// - 掌压/静指防误判：过滤 .stationary（isResting 实测无效，alt-tab 同款做法）。
// - 触发判定：began/moved 触点数 3–4 且质心纵向位移 ≥0.12（归一化，取绝对值——
//   下滑误触发仅一次廉价探测零副作用）；一次手势只触发一次，全部触点抬起后重置。
// - 降级：tap 创建失败（辅助功能缺失）→ 键盘 F3/⌃↑ 直连 + 空间切换通知 + 兜底轮询。

import AppKit
import CoreGraphics

final class ThreeFingerSwipeDetector {

  /// 触发三指上滑手势（主队列回调）
  var onSwipeUp: (() -> Void)?

  private var eventTap: CFMachPort?
  private var runLoopSource: CFRunLoopSource?

  /// 触发阈值：触点质心相对起始位置的纵向位移（归一化，0.12 ≈ 屏高 12%）
  private static let swipeDistanceThreshold: CGFloat = 0.12

  // 手势判定状态（tap 回调线程独占访问，无锁）
  private var startPositions: [String: CGPoint] = [:]
  private var fired = false

  init() {}

  deinit {
    if let tap = eventTap { CGEvent.tapEnable(tap: tap, enable: false) }
    if let source = runLoopSource { CFRunLoopSourceInvalidate(source) }
  }

  // MARK: - 启停

  /// 创建手势事件 tap。失败返回 false（调用方降级到现有信号）。
  @discardableResult
  func start() -> Bool {
    guard eventTap == nil else { return true }
    // NSEventMaskGesture（NSEvent.EventType.gesture rawValue = 29）
    let gestureMask: CGEventMask = 1 << 29
    let tap = CGEvent.tapCreate(
      tap: .cghidEventTap,
      place: .headInsertEventTap,
      options: .listenOnly,
      eventsOfInterest: gestureMask,
      callback: { _, type, event, refcon -> Unmanaged<CGEvent>? in
        // tap 被系统禁用（主 runloop 阻塞超时 / 用户输入）：必须立刻 tapEnable 恢复，
        // 否则 WindowServer 永久跳过本 tap，三指上滑彻底失效直到重启 App（照 EventTapManager 同款写法）。
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
          if let refcon {
            let detector = Unmanaged<ThreeFingerSwipeDetector>.fromOpaque(refcon).takeUnretainedValue()
            if let tap = detector.eventTap { CGEvent.tapEnable(tap: tap, enable: true) }
          }
          // refcon 为 nil 时拿不到实例，无法恢复，只能忽略（实测 listen-only tap 不传 nil）。
          return Unmanaged.passUnretained(event)
        }
        guard let refcon else { return Unmanaged.passUnretained(event) }
        let detector = Unmanaged<ThreeFingerSwipeDetector>.fromOpaque(refcon).takeUnretainedValue()
        detector.handleGestureEvent(event)
        return Unmanaged.passUnretained(event)   // listen-only：永远放行
      },
      userInfo: Unmanaged.passUnretained(self).toOpaque()
    )
    guard let tap else {
      Logger.info("Gesture event tap creation failed — falling back to key/space signals", module: "Swipe")
      return false
    }
    eventTap = tap
    let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
    runLoopSource = source
    CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    CGEvent.tapEnable(tap: tap, enable: true)
    Logger.info("Gesture event tap installed (listen-only, always-on, zero idle cost)", module: "Swipe")
    return true
  }

  func stop() {
    if let tap = eventTap { CGEvent.tapEnable(tap: tap, enable: false) }
    if let source = runLoopSource {
      CFRunLoopSourceInvalidate(source)
      CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
    }
    eventTap = nil
    runLoopSource = nil
    startPositions.removeAll()
    Logger.info("Gesture event tap removed", module: "Swipe")
  }

  // MARK: - 手势处理（tap runLoopSource 挂主 RunLoop → 回调主线程独占，状态免锁）

  private func handleGestureEvent(_ event: CGEvent) {
    guard let nsEvent = NSEvent(cgEvent: event) else { return }
    let allTouches: Set<NSTouch> = nsEvent.allTouches()
    // 打字/单指移动绝不会是三指手势：触点数 <3 时立即返回，
    // 不做 identity 字符串与字典写入（单指滑动实测 60–136 次/秒）。
    guard allTouches.count >= 3 else {
      if allTouches.count <= 1, !startPositions.isEmpty {
        startPositions.removeAll()
        fired = false
      }
      return
    }
    guard !allTouches.isEmpty else { return }

    var active: Set<NSTouch> = []
    for t in allTouches where t.phase == .began || t.phase == .moved {
      active.insert(t)
    }
    if active.isEmpty {
      if !startPositions.isEmpty { startPositions.removeAll() }
      fired = false
      return
    }
    if active.count < 3 {
      return
    }

    for t in active where startPositions["\(t.identity)"] == nil {
      startPositions["\(t.identity)"] = t.normalizedPosition
    }

    guard active.count >= 3, active.count <= 4, !fired else { return }

    var totalDy: CGFloat = 0
    var counted = 0
    for t in active {
      guard let start = startPositions["\(t.identity)"] else { continue }
      totalDy += start.y - t.normalizedPosition.y
      counted += 1
    }
    guard counted >= 3 else { return }
    if abs(totalDy / CGFloat(counted)) >= Self.swipeDistanceThreshold {
      fired = true
      startPositions.removeAll()
      DispatchQueue.main.async { [weak self] in
        self?.onSwipeUp?()
      }
      Logger.info("3-finger vertical swipe detected", module: "Swipe")
    }
  }
}

private extension NSTouch.Phase {
  var readable: String {
    switch self {
    case .began: "began"
    case .moved: "moved"
    case .stationary: "stationary"
    case .ended: "ended"
    case .cancelled: "cancelled"
    default: "touching"
    }
  }
}
