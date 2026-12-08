// Copyright 2026 Toolbox. All rights reserved.
//
// ScrollDeviceClassifier.swift
// 滚轮事件硬件设备归因（私有 API 单文件收敛点，macOS 大版本升级需回归）
//
// ⚠ 私有 API 纪律（PROJECT_CONVENTIONS.md R7）：
//   ① 无公开等价物：公开 CGEvent 未携带硬件 SenderID / 服务节点引用，
//      部分平滑滚轮鼠标会发送 isContinuous=1，只靠公开字段会与触控板混淆。
//   ② 运行时探测：通过 dlopen + dlsym 加载 CoreGraphics.CGEventCopyIOHIDEvent
//      与 IOKit.IOHIDEventGetSenderID；任一符号加载失败即禁用硬件归因。
//   ③ 失败自动回退：不可用或未查到有效 SenderID 时返回 .unknown，
//      由 ScrollFlipPolicy 自动回退至公开 isContinuous 字段判定。
//   ④ 触碰点收敛在本文件；其余 IORegistry 属性查询全部走公开 IOKit API。

import CoreGraphics
import Foundation
import IOKit
import os.lock

/// 基于 IOHIDEvent SenderID 与公开 IORegistry 的设备归因器
final class ScrollDeviceClassifier {

  private typealias CGEventCopyIOHIDEventFn = @convention(c) (CGEvent) -> Unmanaged<CFTypeRef>?
  private typealias IOHIDEventGetSenderIDFn = @convention(c) (CFTypeRef) -> UInt64

  private struct Symbols {
    let copyIOHIDEvent: CGEventCopyIOHIDEventFn
    let getSenderID: IOHIDEventGetSenderIDFn
  }

  private static let maxCacheEntries = 128

  private let symbols: Symbols?
  private var cache: [UInt64: ScrollDeviceSource] = [:]
  private var lock = os_unfair_lock()

  /// 探测结果摘要（仅供启动日志记录，不在高频回调内读取）
  var isHardwareAttributionAvailable: Bool {
    symbols != nil
  }

  init() {
    self.symbols = Self.loadSymbols()
  }

  /// 识别给定滚轮事件的硬件设备类别；高性能热路径，命中缓存仅需一次纳秒级锁查表
  func classify(event: CGEvent) -> ScrollDeviceSource {
    classifyWithSenderID(event: event).source
  }

  /// 同时返回硬件设备类别与底层 HID SenderID（供诊断追踪，无额外开销）
  func classifyWithSenderID(event: CGEvent) -> (source: ScrollDeviceSource, senderID: UInt64) {
    guard let symbols else { return (.unknown, 0) }
    guard let hidEventRef = symbols.copyIOHIDEvent(event)?.takeRetainedValue() else {
      return (.unknown, 0)
    }
    let senderID = symbols.getSenderID(hidEventRef)
    guard senderID != 0 else {
      return (.unknown, 0)
    }

    os_unfair_lock_lock(&lock)
    if let cached = cache[senderID] {
      os_unfair_lock_unlock(&lock)
      return (cached, senderID)
    }
    os_unfair_lock_unlock(&lock)

    let resolved = Self.resolveDeviceSource(senderID: senderID)
    guard resolved != .unknown else {
      return (.unknown, senderID)
    }

    os_unfair_lock_lock(&lock)
    if cache.count >= Self.maxCacheEntries {
      cache.removeAll(keepingCapacity: true)
    }
    cache[senderID] = resolved
    os_unfair_lock_unlock(&lock)
    return (resolved, senderID)
  }

  // MARK: - Private

  private static func loadSymbols() -> Symbols? {
    guard
      let cgHandle = dlopen(
        "/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics",
        RTLD_LAZY
      ),
      let ioHandle = dlopen(
        "/System/Library/Frameworks/IOKit.framework/IOKit",
        RTLD_LAZY
      ),
      let copyPtr = dlsym(cgHandle, "CGEventCopyIOHIDEvent"),
      let senderPtr = dlsym(ioHandle, "IOHIDEventGetSenderID")
    else {
      return nil
    }

    let copyFn = unsafeBitCast(copyPtr, to: CGEventCopyIOHIDEventFn.self)
    let senderFn = unsafeBitCast(senderPtr, to: IOHIDEventGetSenderIDFn.self)
    return Symbols(copyIOHIDEvent: copyFn, getSenderID: senderFn)
  }

  private static func resolveDeviceSource(senderID: UInt64) -> ScrollDeviceSource {
    guard let matching = IORegistryEntryIDMatching(senderID) else {
      return .unknown
    }
    let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
    guard service != 0 else {
      return .unknown
    }
    defer { IOObjectRelease(service) }

    // 1. 最可靠判据：公开属性 HIDScrollAccelerationType（本机实测：
    //    小米鼠标 = HIDMouseScrollAcceleration，内建触控板 = HIDTrackpadScrollAcceleration）
    if let accelType = IORegistryEntrySearchCFProperty(
      service,
      kIOServicePlane,
      "HIDScrollAccelerationType" as CFString,
      kCFAllocatorDefault,
      IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)
    ) as? String {
      if accelType == "HIDTrackpadScrollAcceleration" {
        return .trackpad
      }
      if accelType == "HIDMouseScrollAcceleration" {
        return .mouse
      }
    }

    // 2. 驱动类名兜底（例如触控板或虚拟驱动尚未挂加速键时）
    var classBuffer = [CChar](repeating: 0, count: 128)
    if IOObjectGetClass(service, &classBuffer) == KERN_SUCCESS {
      let className = String(cString: classBuffer)
      if className.contains("MultitouchTrackpad") || className.contains("MultitouchDevice") {
        return .trackpad
      }
    }

    // 3. Built-In + Product 名兜底
    let builtIn = IORegistryEntryCreateCFProperty(
      service,
      "Built-In" as CFString,
      kCFAllocatorDefault,
      0
    )?.takeRetainedValue() as? Bool

    let product = IORegistryEntryCreateCFProperty(
      service,
      "Product" as CFString,
      kCFAllocatorDefault,
      0
    )?.takeRetainedValue() as? String

    if let product {
      let lower = product.lowercased()
      if lower.contains("trackpad") {
        return .trackpad
      }
      if lower.contains("magic mouse") {
        return .mouse
      }
    }

    if builtIn == false {
      return .mouse
    }
    return .unknown
  }
}
