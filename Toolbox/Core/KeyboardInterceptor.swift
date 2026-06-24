// Copyright 2026 Toolbox. All rights reserved.
//
// KeyboardInterceptor.swift
// 工具箱 CGEvent Tap 全局键盘拦截
//
// 通过 CGEvent Tap 拦截全局键盘事件，仅在以下条件全部满足时拦截：
// 1. MC 激活（missionControlDetector.isMissionControlActive == true）
// 2. 有悬停窗口（windowHoverTracker.currentHoverWindow != nil）
// 3. 对应功能开关已启用
// 4. 按键为 Cmd+Q 或 Cmd+W（不含其他修饰键）
//
// CGEvent Tap 回调通过 userInfo (Unmanaged.passUnretained(self).toOpaque()) 获取 self 引用。
// Event Tap 被禁用时自动重新启用。

import CoreGraphics
import AppKit

/// 键盘事件拦截器
class KeyboardInterceptor {

  // MARK: - Private Properties

  private var eventTap: CFMachPort?
  private var runLoopSource: CFRunLoopSource?

  // MARK: - Dependencies

  private let missionControlDetector: MissionControlDetector
  private let windowHoverTracker: WindowHoverTracker
  private let settingsService: SettingsService
  private let actionExecutor: WindowActionExecutor

  // MARK: - Key Codes

  /// Q 键的 keyCode
  private let keyCodeQ: Int64 = 12
  /// W 键的 keyCode
  private let keyCodeW: Int64 = 13
  /// ESC 键的 keyCode
  /// ESC 长按退出所需时长（秒）

  // MARK: - Clean Mode State

  /// ESC 按下时间
  /// 清理模式覆盖层
  /// ESC 长按追踪定时器
  private var timer: Timer?

  // MARK: - Initialization

  /// 创建键盘拦截器
  /// - Parameters:
  ///   - missionControlDetector: MC 状态检测器
  ///   - windowHoverTracker: 悬停窗口追踪器
  ///   - settingsService: 设置服务
  ///   - actionExecutor: 窗口操作执行器
  init(
    missionControlDetector: MissionControlDetector,
    windowHoverTracker: WindowHoverTracker,
    settingsService: SettingsService,
    actionExecutor: WindowActionExecutor
  ) {
    self.missionControlDetector = missionControlDetector
    self.windowHoverTracker = windowHoverTracker
    self.settingsService = settingsService
    self.actionExecutor = actionExecutor
  }

  // MARK: - Public Methods

  /// 安装 Event Tap
  /// - Returns: 安装是否成功
  @discardableResult
  func install() -> Bool {
    let eventMask: CGEventMask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)

    guard let tap = CGEvent.tapCreate(
      tap: .cgSessionEventTap,
      place: .headInsertEventTap,
      options: .listenOnly,
      eventsOfInterest: eventMask,
      callback: { (proxy, type, event, refcon) -> Unmanaged<CGEvent>? in
        // 通过 refcon (userInfo) 获取 self 引用
        guard let refcon = refcon else {
          return Unmanaged.passRetained(event)
        }
        let interceptor = Unmanaged<KeyboardInterceptor>.fromOpaque(refcon).takeUnretainedValue()
        return interceptor.handleEvent(proxy: proxy, type: type, event: event)
      },
      userInfo: Unmanaged.passUnretained(self).toOpaque()
      // 安全性说明：此处使用 passUnretained 而非 passRetained 是安全的。
      // 原因：KeyboardInterceptor 的生命周期由 AppDelegate 持有，
      // 在 AppDelegate.teardownCoreEngine() 中会先调用 uninstall() 移除 Event Tap，
      // 然后才释放 interceptor。因此回调执行时 self 始终有效。
      // 若使用 passRetained 会导致循环引用（Event Tap 持有 self → self 持有 Event Tap）。
    ) else {
      Logger.error("Failed to create CGEvent Tap — accessibility permission may not be granted", module: "KeyIntercept")
      return false
    }

    self.eventTap = tap

    let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
    self.runLoopSource = source
    CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
    CGEvent.tapEnable(tap: tap, enable: true)

    Logger.info("Keyboard interceptor installed successfully", module: "KeyIntercept")
    return true
  }

  /// 卸载 Event Tap
  func uninstall() {
    if let tap = eventTap {
      CGEvent.tapEnable(tap: tap, enable: false)
    }
    if let source = runLoopSource {
      CFRunLoopRemoveSource(CFRunLoopGetCurrent(), source, .commonModes)
    }
    eventTap = nil
    runLoopSource = nil

    Logger.info("Keyboard interceptor uninstalled", module: "KeyIntercept")
  }

  /// 检查 Event Tap 是否仍有效
  /// - Returns: Event Tap 是否启用
  func isEventTapEnabled() -> Bool {
    guard let tap = eventTap else { return false }
    return CGEvent.tapIsEnabled(tap: tap)
  }

  // MARK: - Private Methods

  /// 处理拦截到的键盘事件
  /// - Parameters:
  ///   - proxy: Event Tap proxy
  ///   - type: 事件类型
  ///   - event: 键盘事件
  /// - Returns: 传递给系统的事件（nil 表示吞掉事件）
  private func handleEvent(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent
  ) -> Unmanaged<CGEvent>? {
    // 处理 Event Tap 被禁用的情况
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
      if let tap = eventTap {
        CGEvent.tapEnable(tap: tap, enable: true)
        Logger.warning("Event Tap was disabled, re-enabled it", module: "KeyIntercept")
      }
      return Unmanaged.passRetained(event)
    }

    let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
    let flags = event.flags

    // MARK: - 正常模式处理
    // 仅处理 keyDown 事件
    guard type == .keyDown else {
      return Unmanaged.passRetained(event)
    }

    let isCommand = flags.contains(.maskCommand)
    let isShift = flags.contains(.maskShift)
    let isControl = flags.contains(.maskControl)
    let isAlternate = flags.contains(.maskAlternate)

    // 仅拦截 Cmd+Q 和 Cmd+W（不含其他修饰键）
    guard isCommand && !isShift && !isControl && !isAlternate else {
      return Unmanaged.passRetained(event)
    }

    // 仅处理 Q 或 W 键，其他 Cmd 组合直接放行
    let isQ = keyCode == keyCodeQ
    let isW = keyCode == keyCodeW
    guard isQ || isW else {
      return Unmanaged.passRetained(event)
    }

    // 检查功能是否已暂停
    guard !settingsService.isPaused else {
      return Unmanaged.passRetained(event)
    }

    // 使用线程安全的方式检查 MC 状态
    // CGEvent Tap 回调在 RunLoop 线程执行，而非主线程。
    // 直接读取 @Published isMissionControlActive 有竞态条件风险。
    let mcActive = missionControlDetector.getMCActive()
    guard mcActive else {
      // MC 未激活，放行
      return Unmanaged.passRetained(event)
    }

    // 实时查询鼠标下的缩略图（按需查询，不再依赖轮询）
    guard let hoverWindow = windowHoverTracker.queryHoverWindowAtMouse() else {
      Logger.info("Cmd+\(isQ ? "Q" : "W") pressed in MC but no hover window — passing through", module: "KeyIntercept")
      return Unmanaged.passRetained(event)
    }

    // Cmd+Q 处理
    if isQ && settingsService.enableCmdQ {
      Logger.info("Cmd+Q intercepted — quitting application PID: \(hoverWindow.pid), name: \(hoverWindow.ownerName)", module: "KeyIntercept")
      actionExecutor.quitApplication(pid: hoverWindow.pid)
      return nil  // 吞掉事件
    }

    // Cmd+W 处理
    if isW && settingsService.enableCmdW {
      Logger.info("Cmd+W intercepted — closing window for PID: \(hoverWindow.pid), name: \(hoverWindow.ownerName), bounds: \(hoverWindow.bounds)", module: "KeyIntercept")
      actionExecutor.closeWindow(
        pid: hoverWindow.pid,
        windowID: hoverWindow.windowID,
        windowName: hoverWindow.windowName,
        bounds: hoverWindow.bounds,
        axElement: hoverWindow.axElement
      )
      return nil  // 吞掉事件
    }

    // 功能未启用，放行
    Logger.info("Cmd+\(isQ ? "Q" : "W") in MC but feature disabled — passing through", module: "KeyIntercept")
    return Unmanaged.passRetained(event)
  }
}
