// Copyright 2026 Toolbox. All rights reserved.
//
// EventTapManager.swift
// 统一 CGEvent Tap 管理器
//
// 将 KeyboardInterceptor、EdgeDockCoordinator、ScrollWheelFlipper 的事件监听
// 合并到尽可能少的 CGEvent Tap 中，减少 WindowServer Mach port 开销。
//
// 设计约束：
// - CGEvent.tapCreate 的 options（.listenOnly vs .defaultTap）不能在同一 tap 中混合
// - .listenOnly 模式下不能消费事件（必须返回 event）
// - .defaultTap 模式下可以返回 nil 消费事件
//
// 策略：
// - 所有 handler 统一使用 .defaultTap，通过返回 nil/event 控制消费
// - 当所有注册的 handler 都是 listen-only 时，自动降级为 .listenOnly

import CoreGraphics
import AppKit

/// 事件处理结果
enum EventTapResult {
  /// 放行事件（等同于返回 event）
  case passthrough
  /// 消费事件（等同于返回 nil）
  case consume
}

/// 事件 tap handler 协议
protocol EventHandler: AnyObject {
  /// handler 关心的事件掩码
  var eventMask: CGEventMask { get }
  /// 是否需要 .defaultTap 模式（可修改/消费事件）
  var needsDefaultTap: Bool { get }
  /// 事件分发优先级（越大越先收到事件；F2 清理模式用高优先级保证锁定期间最先消费键盘事件）
  var eventPriority: Int { get }
  /// 处理事件，返回处理结果
  func handleEvent(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent) -> EventTapResult
  /// tap 被系统禁用时的恢复回调
  func tapDisabled()
}

/// 默认实现：不需要 defaultTap，普通优先级
extension EventHandler {
  var needsDefaultTap: Bool { false }
  var eventPriority: Int { 0 }
}

/// 统一事件 tap 管理器
class EventTapManager {

  // MARK: - Properties

  private var eventTap: CFMachPort?
  private var runLoopSource: CFRunLoopSource?
  private var handlers: [EventHandler] = []

  private let lock = NSRecursiveLock()

  // MARK: - Public API

  /// 注册一个事件 handler（按优先级降序插入，高优先级先收到事件）
  func register(_ handler: EventHandler) {
    lock.lock()
    defer { lock.unlock() }
    guard !handlers.contains(where: { $0 === handler }) else { return }
    let insertIndex = handlers.firstIndex { $0.eventPriority < handler.eventPriority } ?? handlers.count
    handlers.insert(handler, at: insertIndex)
    scheduleRebuild()
  }

  /// 注销一个事件 handler
  func unregister(_ handler: EventHandler) {
    lock.lock()
    defer { lock.unlock() }
    handlers.removeAll { $0 === handler }
    if handlers.isEmpty {
      destroyTap()
    } else {
      scheduleRebuild()
    }
  }

  /// 安装 tap（如果尚未安装）
  func install() {
    lock.lock()
    defer { lock.unlock() }
    guard eventTap == nil, !handlers.isEmpty else { return }
    createTap()
  }

  /// 卸载 tap
  func uninstall() {
    lock.lock()
    defer { lock.unlock() }
    destroyTap()
  }

  /// 当前是否已安装 tap
  var isInstalled: Bool {
    return eventTap != nil
  }

  /// 检查指定 handler 是否已注册
  func isRegistered(_ handler: EventHandler) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return handlers.contains { $0 === handler }
  }

  // MARK: - Private

  /// 合并所有 handler 的事件掩码
  private func combinedMask() -> CGEventMask {
    return handlers.reduce(0) { $0 | $1.eventMask }
  }

  /// 检查是否所有 handler 都是 listen-only（可以使用 .listenOnly 优化）
  private var allListenOnly: Bool {
    return !handlers.contains { $0.needsDefaultTap }
  }

  /// 创建 tap
  private func createTap() {
    let mask = combinedMask()
    guard mask != 0 else { return }

    let tap = allListenOnly
      ? CGEvent.tapCreate(
          tap: .cgSessionEventTap,
          place: .headInsertEventTap,
          options: .listenOnly,
          eventsOfInterest: mask,
          callback: tapCallback,
          userInfo: Unmanaged.passUnretained(self).toOpaque()
        )
      : CGEvent.tapCreate(
          tap: .cgSessionEventTap,
          place: .headInsertEventTap,
          options: .defaultTap,
          eventsOfInterest: mask,
          callback: tapCallback,
          userInfo: Unmanaged.passUnretained(self).toOpaque()
        )

    guard let tap = tap else {
      Logger.error("EventTapManager: failed to create unified event tap", module: "EventTap")
      return
    }

    self.eventTap = tap
    let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
    self.runLoopSource = source
    CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    CGEvent.tapEnable(tap: tap, enable: true)

    Logger.info("EventTapManager: unified tap installed (mask=0x\(String(mask, radix: 16)), handlers=\(handlers.count), options=\(allListenOnly ? "listenOnly" : "defaultTap"))", module: "EventTap")
  }

  /// 销毁 tap
  private func destroyTap() {
    if let tap = eventTap {
      CGEvent.tapEnable(tap: tap, enable: false)
      CFMachPortInvalidate(tap)
    }
    if let source = runLoopSource {
      CFRunLoopSourceInvalidate(source)
    }
    eventTap = nil
    runLoopSource = nil
    Logger.info("EventTapManager: unified tap removed", module: "EventTap")
  }

  /// 重建 tap（handler 列表变化时）
  /// MC-R2 会话挂死看门狗：注入方提供「当前是否应保留 tap」（AppDelegate 传
  /// MC 激活状态）。nil = 不启用该守卫。重建后只剩 MC 会话 tap（mask=0x402：
  /// keyDown+leftMouseDown）且 MC 未激活 → 不重建（不留 listenOnly 空转 tap）。
  var shouldKeepTapProvider: (() -> Bool)?

  /// 重建合并（MC-R2 待机 0 功耗）：多个 handler 注销/注册合并到下一 runloop
  /// tick 只重建一次（会话结束的 register+unregister 风暴不再多次拆建 tap）。
  private var rebuildScheduled = false
  private func scheduleRebuild() {
    guard !rebuildScheduled else { return }
    rebuildScheduled = true
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.rebuildScheduled = false
      self.rebuildTap()
    }
  }

  /// 重建 tap（handler 列表变化时）
  private func rebuildTap() {
    destroyTap()
    // 只要有 handler 注册就创建 tap（包括首次注册）
    guard !handlers.isEmpty else { return }
    // MC-R2：重建后只剩会话期 tap 且 MC 未激活 → 直接不建（消灭挂死 tap 空转）
    if combinedMask() == 0x402, let keep = shouldKeepTapProvider, !keep() {
      Logger.info("EventTapManager: rebuild 后仅剩 MC 会话 tap（0x402）且 MC 未激活 → 跳过重建", module: "EventTap")
      return
    }
    createTap()
  }

  // MARK: - C Callback

  /// CGEvent tap 回调函数
  private let tapCallback: CGEventTapCallBack = { proxy, type, event, refcon -> Unmanaged<CGEvent>? in
    guard let refcon = refcon else { return Unmanaged.passUnretained(event) }
    let manager = Unmanaged<EventTapManager>.fromOpaque(refcon).takeUnretainedValue()
    return manager.dispatchEvent(proxy: proxy, type: type, event: event)
  }

  /// 分发事件给所有匹配的 handler
  private func dispatchEvent(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
    // 处理 tap 被禁用
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
      lock.lock()
      let tap = eventTap
      let currentHandlers = handlers
      lock.unlock()

      if let tap = tap {
        CGEvent.tapEnable(tap: tap, enable: true)
      }
      for handler in currentHandlers {
        handler.tapDisabled()
      }
      return Unmanaged.passUnretained(event)
    }

    lock.lock()
    let currentHandlers = handlers
    lock.unlock()

    var shouldConsume = false

    for handler in currentHandlers {
      guard (handler.eventMask & (1 << type.rawValue)) != 0 else { continue }
      let result = handler.handleEvent(proxy: proxy, type: type, event: event)
      if result == .consume {
        shouldConsume = true
        break
      }
    }

    return shouldConsume ? nil : Unmanaged.passUnretained(event)
  }
}
