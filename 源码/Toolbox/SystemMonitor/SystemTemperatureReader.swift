// Copyright 2026 Toolbox. All rights reserved.
//
// SystemTemperatureReader.swift
// Apple Silicon（M 系列芯片）整机最高温度读取器（免 root、零新增权限）
//
// ⚠️ 私有 API 纪律声明（PROJECT_CONVENTIONS.md R7）：
//   ① 无公开等价 API：macOS 未提供公开的芯片/机身温度查询接口；
//   ② 启动时运行时探测：全部通过 dlopen + dlsym 动态解析 6 个 IOKit HID 符号，
//      任一缺失则自动标记 isAvailable = false 并静默禁用；
//   ③ 失败自动回退：读取异常或非 arm64 架构直接返回 nil，绝不崩溃、不影响其他监控项；
//   ④ 单文件收敛：本文件是全仓库唯一触碰 IOHIDEventSystemClient 温度符号的位置，
//      **macOS 大版本升级需回归**。

import Foundation

/// 芯片温度读取器（所有可变状态仅在调用方单一串行队列内读写）
final class SystemTemperatureReader: @unchecked Sendable {

  private typealias CreateFn = @convention(c) (CFAllocator?) -> Unmanaged<AnyObject>?
  private typealias SetMatchingFn = @convention(c) (AnyObject, CFDictionary?) -> Void
  private typealias CopyServicesFn = @convention(c) (AnyObject) -> Unmanaged<CFArray>?
  private typealias CopyPropertyFn = @convention(c) (AnyObject, CFString) -> Unmanaged<CFTypeRef>?
  private typealias CopyEventFn = @convention(c) (AnyObject, Int64, Int32, Int64) -> Unmanaged<AnyObject>?
  private typealias GetFloatValueFn = @convention(c) (AnyObject, Int32) -> Double

  private struct Symbols {
    let create: CreateFn
    let setMatching: SetMatchingFn
    let copyServices: CopyServicesFn
    let copyProperty: CopyPropertyFn
    let copyEvent: CopyEventFn
    let getFloat: GetFloatValueFn
  }

  /// 探测一次即可，失败则返回 nil 永久禁用
  private static let symbols: Symbols? = {
    #if arch(arm64)
    guard let handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY) else {
      return nil
    }
    guard
      let pCreate = dlsym(handle, "IOHIDEventSystemClientCreate"),
      let pSetMatch = dlsym(handle, "IOHIDEventSystemClientSetMatching"),
      let pCopySvc = dlsym(handle, "IOHIDEventSystemClientCopyServices"),
      let pCopyProp = dlsym(handle, "IOHIDServiceClientCopyProperty"),
      let pCopyEvt = dlsym(handle, "IOHIDServiceClientCopyEvent"),
      let pGetFloat = dlsym(handle, "IOHIDEventGetFloatValue")
    else {
      return nil
    }
    return Symbols(
      create: unsafeBitCast(pCreate, to: CreateFn.self),
      setMatching: unsafeBitCast(pSetMatch, to: SetMatchingFn.self),
      copyServices: unsafeBitCast(pCopySvc, to: CopyServicesFn.self),
      copyProperty: unsafeBitCast(pCopyProp, to: CopyPropertyFn.self),
      copyEvent: unsafeBitCast(pCopyEvt, to: CopyEventFn.self),
      getFloat: unsafeBitCast(pGetFloat, to: GetFloatValueFn.self)
    )
    #else
    return nil
    #endif
  }()

  /// 当前设备与系统是否支持免 root 读取 M 芯片温度
  static var isAvailable: Bool {
    symbols != nil
  }

  private var client: AnyObject?
  private var cachedDieServices: [(name: String, service: AnyObject)] = []
  private var hasAttemptedSetup = false
  private var nextRetryAt: TimeInterval = 0

  /// 读取当前 M 芯片片上最高温度（°C）；失败或不可用返回 nil
  func readMaxTemperatureCelsius() -> Double? {
    guard let syms = Self.symbols else { return nil }
    if cachedDieServices.isEmpty {
      let now = CFAbsoluteTimeGetCurrent()
      if !hasAttemptedSetup || now >= nextRetryAt {
        setupClientAndCache(syms: syms, now: now)
      }
    }
    guard !cachedDieServices.isEmpty else { return nil }

    var samples: [TemperatureSensorSample] = []
    samples.reserveCapacity(cachedDieServices.count)
    for entry in cachedDieServices {
      guard let eventRef = syms.copyEvent(entry.service, 15, 0, 0) else { continue }
      let event = eventRef.takeRetainedValue()
      let celsius = syms.getFloat(event, 15 << 16)
      samples.append(TemperatureSensorSample(name: entry.name, celsius: celsius))
    }
    return SystemMetricsPolicy.maxChipTemperature(from: samples)
  }

  /// 释放底层 client 与传感器缓存（关闭温度开关/锁屏/休眠时调用，确保零驻留）
  func releaseResources() {
    cachedDieServices.removeAll()
    client = nil
    hasAttemptedSetup = false
    nextRetryAt = 0
  }

  private func setupClientAndCache(syms: Symbols, now: TimeInterval) {
    hasAttemptedSetup = true
    nextRetryAt = now + 30.0
    guard let clientRef = syms.create(kCFAllocatorDefault) else {
      return
    }
    let newClient = clientRef.takeRetainedValue()
    let matching: [String: Any] = [
      "PrimaryUsagePage": 0xFF00,
      "PrimaryUsage": 0x05,
    ]
    syms.setMatching(newClient, matching as CFDictionary)

    guard let servicesRef = syms.copyServices(newClient) else {
      return
    }
    let services = servicesRef.takeRetainedValue() as [AnyObject]
    var dieList: [(name: String, service: AnyObject)] = []
    for svc in services {
      guard let nameRef = syms.copyProperty(svc, "Product" as CFString),
            let name = nameRef.takeRetainedValue() as? String else { continue }
      if SystemMetricsPolicy.isChipDieTemperatureSensor(name: name) {
        dieList.append((name, svc))
      }
    }
    if !dieList.isEmpty {
      self.client = newClient
      self.cachedDieServices = dieList
      self.nextRetryAt = 0
    }
  }
}
