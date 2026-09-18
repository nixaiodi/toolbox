// Copyright 2026 Toolbox. All rights reserved.
//
// ThreeFingerSwipeDetector.swift
// 三指上滑手势监听（私有 MultitouchSupport.framework，dlopen 动态加载）
//
// 为什么必须监听手势（2026-09-18 用户需求）：99% 用三指上滑打开 Mission Control，
// 而手势事件不进 NSEvent 全局监听（Dock 进程独占消费）、26+ Dock AXExpose 失效、
// 空间切换通知在 26+ 未核验——只能监听原始触点。调研结论（GitHub 实证）：
// - Kyome22/OpenMultitouchSupport（Swift wrapper，macOS 26 仍有维护）
// - MatMercer/mactic（M3 + macOS Sequoia 实测可用；arm64e 必须 dlopen/dlsym 动态加载）
// - calftrail/TrackMagic 的 MultitouchSupport.h（MTTouch 布局权威来源）
//
// 触发判定：3 个以上触点同时接触（state=4）+ 触点质心纵向位移超过阈值
// （三指上滑/下滑均触发——手势打开 MC 之外的场景 arm burst 探测不到 layer 即零副作用，
// 误触发成本是一次廉价 CGWindowList 检查）。一次手势只触发一次（触点归零前不再触发）。
//
// 能耗：零常驻 Timer/轮询——仅在触摸回调时耗电，空闲期零唤醒。加载失败自动
// 降级到现有信号（键盘 F3/⌃↑ 直连 + 空间切换通知 + 兜底轮询），零功能风险。

import CoreGraphics
import Foundation

final class ThreeFingerSwipeDetector {

  /// 触发三指上滑手势（主队列回调）
  var onSwipeUp: (() -> Void)?

  /// MTTouch 私有结构布局（TrackMagic / OpenMultitouchSupport 权威来源，88 字节）
  private struct MTTouch {
    var frame: Int32
    var timestamp: Double
    var identifier: Int32
    var state: Int32
    var foo3: Int32
    var foo4: Int32
    var x: Float
    var y: Float
    var dx: Float
    var dy: Float
    var velocityX: Float
    var velocityY: Float
    var foo5: Int32, foo6: Int32, foo7: Int32, foo8: Int32
    var size: Float
    var zero1: Int32, zero2: Int32, zero3: Int32, zero4: Int32
    var angle: Float
    var majorAxis: Float
    var minorAxis: Float
  }

  /// state=4 即 Touching（MTTouchState 枚举）
  private static let touchStateTouching: Int32 = 4
  /// 触发阈值：触点质心纵向累计位移（归一化坐标，>0.1 ≈ 屏幕高度 10%）
  private static let verticalTravelThreshold: Float = 0.1

  private var loaded = false
  private var deviceHandles: [UnsafeMutableRawPointer] = []
  private var releaseFunc: (@convention(c) (UnsafeMutableRawPointer) -> Void)?

  // 手势判定状态（回调线程独占访问，无锁）
  private var gestureActive = false
  private var fired = false
  private var lastCentroidY: Float = 0

  /// C 回调无法携带上下文：全局唯一实例（进程生命周期最多一个检测器）
  nonisolated(unsafe) private static var shared: ThreeFingerSwipeDetector?

  init() {}

  // MARK: - 启停

  /// 加载私有框架并注册触点回调。失败返回 false（调用方降级到现有信号）。
  @discardableResult
  func start() -> Bool {
    guard !loaded else { return true }
    ThreeFingerSwipeDetector.shared = self

    guard let handle = dlopen("/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport", RTLD_LAZY) else {
      Logger.info("MultitouchSupport dlopen failed — 3-finger swipe detection disabled", module: "Swipe")
      return false
    }

    typealias CreateListFn = @convention(c) () -> UnsafeMutablePointer<UnsafeMutableRawPointer?>?
    typealias RegisterCallbackFn = @convention(c) (UnsafeMutableRawPointer, @convention(c) (UnsafeMutableRawPointer?, UnsafeRawPointer?, Int, Double, Int) -> Int32) -> Int32
    typealias StartFn = @convention(c) (UnsafeMutableRawPointer, Int32) -> Int32
    typealias ReleaseFn = @convention(c) (UnsafeMutableRawPointer) -> Void

    guard let createListSym = dlsym(handle, "MTDeviceCreateList"),
          let registerSym = dlsym(handle, "MTRegisterContactFrameCallback"),
          let startSym = dlsym(handle, "MTDeviceStart") else {
      Logger.info("MultitouchSupport symbols not found — 3-finger swipe detection disabled", module: "Swipe")
      return false
    }
    let createList = unsafeBitCast(createListSym, to: CreateListFn.self)
    let registerCallback = unsafeBitCast(registerSym, to: RegisterCallbackFn.self)
    let deviceStart = unsafeBitCast(startSym, to: StartFn.self)
    if let releaseSym = dlsym(handle, "MTDeviceRelease") {
      releaseFunc = unsafeBitCast(releaseSym, to: ReleaseFn.self)
    }

    let callback: @convention(c) (UnsafeMutableRawPointer?, UnsafeRawPointer?, Int, Double, Int) -> Int32 = { _, touches, count, _, _ in
      guard let touches, count > 0 else { return 1 }
      ThreeFingerSwipeDetector.shared?.processRawTouches(touches, count: count)
      return 1
    }

    guard let list = createList() else {
      Logger.info("MTDeviceCreateList returned nil — 3-finger swipe detection disabled", module: "Swipe")
      return false
    }

    var idx = 0
    while idx < 16, let device = list[idx] {
      _ = registerCallback(device, callback)
      _ = deviceStart(device, 0)
      deviceHandles.append(device)
      idx += 1
    }

    guard !deviceHandles.isEmpty else {
      Logger.info("No MT devices found — 3-finger swipe detection disabled", module: "Swipe")
      return false
    }

    loaded = true
    Logger.info("MultitouchSupport gesture detector started (\(deviceHandles.count) devices)", module: "Swipe")
    return true
  }

  func stop() {
    guard loaded else { return }
    if let release = releaseFunc {
      for device in deviceHandles { release(device) }
    }
    deviceHandles.removeAll()
    loaded = false
    ThreeFingerSwipeDetector.shared = nil
    Logger.info("MultitouchSupport gesture detector stopped", module: "Swipe")
  }

  // MARK: - 触点判定（回调线程独占）

  /// C 内存 → MTTouch 布局绑定（布局与 TrackMagic 的 MultitouchSupport.h 一致）
  private func processRawTouches(_ ptr: UnsafeRawPointer, count: Int) {
    let touches = ptr.assumingMemoryBound(to: MTTouch.self)
    var touchingCount = 0
    var centroidY: Float = 0
    for i in 0..<count {
      let touch = touches[i]
      guard touch.state == Self.touchStateTouching else { continue }
      touchingCount += 1
      centroidY += touch.y
    }

    guard touchingCount >= 3 else {
      // 触点归零/不足三指：手势结束，重置判定（下次手势重新计一次）
      if gestureActive {
        gestureActive = false
        fired = false
      }
      return
    }
    centroidY /= Float(touchingCount)

    if !gestureActive {
      gestureActive = true
      fired = false
      lastCentroidY = centroidY
      return
    }

    guard !fired else { return }
    let travel = lastCentroidY - centroidY   // 归一化坐标：方向不确定，取绝对值判纵向位移
    if abs(travel) >= Self.verticalTravelThreshold {
      fired = true
      lastCentroidY = centroidY
      DispatchQueue.main.async { [weak self] in
        self?.onSwipeUp?()
      }
      Logger.info("3-finger vertical swipe detected", module: "Swipe")
    } else {
      lastCentroidY = centroidY
    }
  }
}
