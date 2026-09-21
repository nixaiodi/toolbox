// Copyright 2026 Toolbox. All rights reserved.
//
// MousePresenceMonitor.swift
// 外接鼠标在场监测（IOKit HID 设备插拔回调，零轮询）
//
// 用途（2026-09-21 触控板能耗优化）：滚轮翻转只服务外接鼠标滚轮；
// 触控板双指（isContinuous=1）事件在翻转器里直接放行不改方向——
// 纯触控板时 scrollWheel 监听是零功能收益的纯唤醒税（实测占双指能量 61%）。
// 因此仅在检测到外接鼠标时才注册 scrollWheel 监听；摘除后双指零功耗。
//
// 判据：IOHIDManager 匹配 GenericDesktop/Mouse 设备，且 transport 非内建
// （排除内建触控板，其 transport = "Apple Internal"）。
// 设备插拔回调驱动，无任何 Timer/轮询（R1 合规）。

import IOKit
import IOKit.hid

final class MousePresenceMonitor {

  static let shared = MousePresenceMonitor()

  /// 外接鼠标是否在场（主队列读写）
  private(set) var isMousePresent = false
  /// 在场状态变化（主队列回调）
  var onPresenceChanged: ((Bool) -> Void)?

  private var manager: IOHIDManager?
  nonisolated(unsafe) static var sharedForCallback: MousePresenceMonitor?

  private init() {}

  func start() {
    guard manager == nil else { return }
    Self.sharedForCallback = self

    let m = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
    let matching: [String: Any] = [
      kIOHIDDeviceUsagePageKey as String: kHIDPage_GenericDesktop,
      kIOHIDDeviceUsageKey as String: kHIDUsage_GD_Mouse,
    ]
    IOHIDManagerSetDeviceMatching(m, matching as CFDictionary)

    let selfPtr = Unmanaged.passUnretained(self).toOpaque()
    IOHIDManagerRegisterDeviceMatchingCallback(m, mouseDeviceCallback, selfPtr)
    IOHIDManagerRegisterDeviceRemovalCallback(m, mouseDeviceCallback, selfPtr)
    IOHIDManagerScheduleWithRunLoop(m, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
    IOHIDManagerOpen(m, IOOptionBits(kIOHIDOptionsTypeNone))
    manager = m

    refreshPresence()
    Logger.info("MousePresenceMonitor: started (present=\(isMousePresent))", module: "ScrollFlip")
  }

  /// 重新枚举设备并判定在场状态；变化时回调宿主
  private func refreshPresence() {
    guard let m = manager else { return }
    let devices = IOHIDManagerCopyDevices(m) as? Set<IOHIDDevice> ?? []
    // 诊断：列出匹配到的设备（product + transport），确认误判来源
    for d in devices {
      let product = IOHIDDeviceGetProperty(d, kIOHIDProductKey as CFString) as? String ?? "?"
      let transport = IOHIDDeviceGetProperty(d, kIOHIDTransportKey as CFString) as? String ?? "?"
      Logger.info("MousePresenceMonitor: 匹配设备 [\(product)] transport=\(transport) external=\(Self.isExternalMouse(d))", module: "ScrollFlip")
    }
    let present = devices.contains { Self.isExternalMouse($0) }
    guard present != isMousePresent else { return }
    isMousePresent = present
    Logger.info("MousePresenceMonitor: 外接鼠标\(present ? "已连接" : "已断开")", module: "ScrollFlip")
    onPresenceChanged?(present)
  }

  /// 外接鼠标判据（白名单）：transport 为 USB / 蓝牙。
  /// ⚠ 不用黑名单排除——Apple Silicon 内建触控板 transport 为 "SPI"，
  /// 实测只排除 "Apple Internal" 会把内建触控板误判成外接鼠标。
  private static func isExternalMouse(_ device: IOHIDDevice) -> Bool {
    guard let transport = IOHIDDeviceGetProperty(device, kIOHIDTransportKey as CFString) as? String else {
      return false
    }
    return transport == "USB" || transport == "Bluetooth" || transport == "Bluetooth Low Energy"
  }

  fileprivate func handleDeviceEvent() {
    refreshPresence()
  }
}

/// IOHID 设备插拔回调（插入与移除共用：统一重枚举判定在场状态）
private func mouseDeviceCallback(
  _ context: UnsafeMutableRawPointer?,
  _ result: IOReturn,
  _ sender: UnsafeMutableRawPointer?,
  _ device: IOHIDDevice?
) {
  guard let context else { return }
  let monitor = Unmanaged<MousePresenceMonitor>.fromOpaque(context).takeUnretainedValue()
  DispatchQueue.main.async {
    monitor.handleDeviceEvent()
  }
}
