// Copyright 2026 Toolbox. All rights reserved.
//
// MousePresenceMonitor.swift
// 外接鼠标在场监测 + 真实滚轮信号（v4 轻量 HID：val=0 零处理早退）
//
// 2026-09-22 v4 教训链：
//   v2 IOHIDDeviceRegisterInputValueCallback 收设备全部值（移动 X/Y 高频）→ 否
//   v3 无 HID + 自休眠 tap → 鼠标移动 0，但双指手势第一下必醒 → 否
//   v4 = HID 元素匹配（仅滚轮 0x38）+ **val==0 在 C 层直接早退**（无主线程、
//   无 Swift 工作）+ 翻转 tap 按需创建/销毁（ScrollWheelFlipper v4）。
//   小米鼠标每个报告带「滚轮=0」→ val=0 空唤醒无法在投递前过滤（设备报告
//   格式限制），但早退后单次成本压到纯唤醒级（~2.5–4µs）。
// 真实滚轮（val!=0）→ onWheelActivity → 创建翻转 tap；0.8s 无真实滚轮 → 销毁。

import IOKit
import IOKit.hid

final class MousePresenceMonitor {

  static let shared = MousePresenceMonitor()

  private(set) var isMousePresent = false
  var onPresenceChanged: ((Bool) -> Void)?
  /// 真实滚轮刻度（val != 0）——触控板与鼠标移动都不会触发
  var onWheelActivity: (() -> Void)?

  private var manager: IOHIDManager?
  /// 临时诊断计数
  nonisolated(unsafe) static var diagHIDCount = 0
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
    // 元素匹配：仅滚轮(GD 0x38)——移动 X/Y 不投递到回调
    let valueMatching: [String: Any] = [
      kIOHIDElementUsagePageKey as String: kHIDPage_GenericDesktop,
      kIOHIDElementUsageKey as String: 0x38,
    ]
    IOHIDManagerSetInputValueMatching(m, valueMatching as CFDictionary)

    let selfPtr = Unmanaged.passUnretained(self).toOpaque()
    IOHIDManagerRegisterDeviceMatchingCallback(m, mouseDeviceCallback, selfPtr)
    IOHIDManagerRegisterDeviceRemovalCallback(m, mouseDeviceCallback, selfPtr)
    IOHIDManagerRegisterInputValueCallback(m, wheelValueCallback, selfPtr)
    IOHIDManagerScheduleWithRunLoop(m, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
    IOHIDManagerOpen(m, IOOptionBits(kIOHIDOptionsTypeNone))
    manager = m

    refreshPresence()
    Logger.info("MousePresenceMonitor: started (present=\(isMousePresent), v4 val=0 早退)", module: "ScrollFlip")
  }

  private func refreshPresence() {
    guard let m = manager else { return }
    let devices = IOHIDManagerCopyDevices(m) as? Set<IOHIDDevice> ?? []
    let external = Array(devices.filter { Self.isExternalMouse($0) })
    let present = !external.isEmpty
    guard present != isMousePresent else { return }
    isMousePresent = present
    Logger.info("MousePresenceMonitor: 外接鼠标\(present ? "已连接" : "已断开")", module: "ScrollFlip")
    onPresenceChanged?(present)
  }

  private static func isExternalMouse(_ device: IOHIDDevice) -> Bool {
    guard let transport = IOHIDDeviceGetProperty(device, kIOHIDTransportKey as CFString) as? String else {
      return false
    }
    return transport == "USB" || transport == "Bluetooth" || transport == "Bluetooth Low Energy"
  }

  fileprivate func handleDeviceEvent() {
    refreshPresence()
  }

  fileprivate func handleRealWheel() {
    onWheelActivity?()
  }
}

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

/// v4 关键：val==0 在 C 层直接早退——不做任何 Swift 桥接/主线程派发。
/// 小米鼠标每个报告带「滚轮=0」，移动时约 400 次/秒空值事件；早退把单次
/// 成本压到纯唤醒级。val!=0（真实滚轮刻度）才进主线程触发翻转 tap 创建。
private func wheelValueCallback(
  _ context: UnsafeMutableRawPointer?,
  _ result: IOReturn,
  _ sender: UnsafeMutableRawPointer?,
  _ value: IOHIDValue?
) {
  guard let context, let value else { return }
  let raw = IOHIDValueGetIntegerValue(value)
  if raw == 0 { return }   // ← 空值零处理早退（无主线程、无 Swift 工作）
  let monitor = Unmanaged<MousePresenceMonitor>.fromOpaque(context).takeUnretainedValue()
  DispatchQueue.main.async {
    monitor.handleRealWheel()
  }
}
