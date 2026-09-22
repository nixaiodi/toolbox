// Copyright 2026 Toolbox. All rights reserved.
//
// ClipboardHotkeyManager.swift
// 剪切板面板呼出热键（F1）
//
// Carbon RegisterEventHotKey 系统级门铃：未命中组合时进程零唤醒。
// 2026-09-21 能耗改造：移除 F-5 全局 keyDown 兜底，与截图 HotkeyManager 同模型。
// 中文输入法下若 ⌥+字母 失效，请在设置改为含 ⌘ 或 ⌃ 的组合（如 ⌃⌥V）。
// 热键可改：SettingsService → AppDelegate Combine → applyHotkey() → install() 重注册。

import AppKit
import Carbon.HIToolbox

/// 剪切板面板呼出热键管理器
final class ClipboardHotkeyManager {

  /// 热键触发（主队列回调）
  var onHotkey: (() -> Void)?

  private var hotkeyRef: EventHotKeyRef?
  private var eventHandler: EventHandlerRef?
  private var isInstalled = false


  /// 当前注册的键值（用于 UI 展示）
  private(set) var currentKeyCode: Int = 9
  private(set) var currentModifiers: Int = 2048

  /// 静态引用：Carbon C 回调无法携带上下文，模块内单实例使用
  private static weak var activeInstance: ClipboardHotkeyManager?

  /// 'TBCB' — Toolbox Clipboard。Carbon 事件会广播给同 target 的所有 handler，
  /// 必须校验签名+ID 后才认领，否则截图等其他模块的热键会误触发剪切板面板
  /// （2026-08-24 与截图模块集成时发现的串扰缺陷）。
  private static let signature = OSType(0x5442_4342)
  private static let hotkeyID: UInt32 = 1

  // MARK: - 启停

  func install(keyCode: Int, modifiers: Int) {
    uninstall()
    ClipboardHotkeyManager.activeInstance = self
    currentKeyCode = keyCode
    currentModifiers = modifiers

    var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
    let handlerStatus = InstallEventHandler(
      GetApplicationEventTarget(),
      { (_, eventRef, _) -> OSStatus in
        guard let eventRef else { return OSStatus(eventNotHandledErr) }
        var hkID = EventHotKeyID()
        let status = GetEventParameter(
          eventRef,
          EventParamName(kEventParamDirectObject),
          EventParamType(typeEventHotKeyID),
          nil,
          MemoryLayout<EventHotKeyID>.size,
          nil,
          &hkID
        )
        guard status == noErr,
              hkID.signature == ClipboardHotkeyManager.signature,
              hkID.id == ClipboardHotkeyManager.hotkeyID else {
          return OSStatus(eventNotHandledErr)   // 他模块热键：不认领，交还事件流
        }
        ClipboardHotkeyManager.activeInstance?.fire()
        return noErr
      },
      1,
      &eventType,
      nil,
      &eventHandler
    )
    guard handlerStatus == noErr else {
      Logger.error("剪切板热键处理器安装失败: \(handlerStatus)", module: "Clipboard")
      return
    }

    let registerStatus = RegisterEventHotKey(
      UInt32(keyCode),
      UInt32(modifiers),
      EventHotKeyID(signature: Self.signature, id: Self.hotkeyID),
      GetApplicationEventTarget(),
      0,
      &hotkeyRef
    )
    guard registerStatus == noErr else {
      Logger.error("剪切板热键注册失败: \(registerStatus)", module: "Clipboard")
      return
    }
    isInstalled = true
    Logger.info("剪切板热键已注册（Carbon 门铃）: \(Self.describe(keyCode: keyCode, modifiers: modifiers))", module: "Clipboard")
    // 2026-09-21 能耗改造：不再挂 F-5 全局 keyDown 兜底（打字零唤醒）。
    // 若中文输入法下 ⌥+字母 失效，请在设置中改为含 ⌘ 或 ⌃ 的组合。
  }

  func uninstall() {
    if let ref = hotkeyRef {
      UnregisterEventHotKey(ref)
      hotkeyRef = nil
    }
    if let handler = eventHandler {
      RemoveEventHandler(handler)
      eventHandler = nil
    }
    isInstalled = false
  }


  var installed: Bool { isInstalled }

  /// 0.15s 去重：防面板开合抖动（历史 F-5 双路遗留的保护，保留无害）。
  /// ⚠ 计时必须用 CFAbsoluteTimeGetCurrent()：`CFAbsoluteTime` 是类型别名（=Double），
  /// `CFAbsoluteTime()` 是 Double() = 0.0——delta 恒 0 会把唯一一次触发全部拦掉（2026-09-15 实测踩坑）。
  private var lastFireTime: TimeInterval = 0

  private func fire() {
    let now = CFAbsoluteTimeGetCurrent()
    guard now - lastFireTime > 0.15 else { return }
    lastFireTime = now
    Logger.debug("剪切板热键触发", module: "Clipboard")
    onHotkey?()
  }

  // MARK: - 键值描述（设置页展示与录制校验用）

  private static let modifierNames: [(UInt32, String)] = [
    (UInt32(controlKey), "⌃"),
    (UInt32(optionKey), "⌥"),
    (UInt32(shiftKey), "⇧"),
    (UInt32(cmdKey), "⌘"),
  ]

  /// 常用键名映射：字母 / 数字 / 符号 / 导航键。
  /// 刻意不含 F 键区——录制器对 F 键放行「无修饰键」组合，展示走 Key(N) 兜底即可，
  /// 避免 kVK_F 区冷僻码位的映射错误风险。
  private static let keyNames: [Int: String] = [
    0: "A", 1: "S", 2: "D", 3: "F", 4: "H", 5: "G", 6: "Z", 7: "X",
    8: "C", 9: "V", 11: "B", 12: "Q", 13: "W", 14: "E", 15: "R",
    16: "Y", 17: "T", 31: "O", 32: "U", 34: "I", 35: "P", 37: "L",
    38: "J", 40: "K", 45: "N", 46: "M",
    18: "1", 19: "2", 20: "3", 21: "4", 23: "5", 22: "6", 26: "7", 28: "8", 25: "9", 29: "0",
    27: "-", 24: "=", 33: "[", 30: "]", 41: ";", 39: "'", 43: ",", 44: "/", 47: ".",
    49: "空格", 36: "↩", 51: "⌫", 53: "Esc", 48: "Tab",
    123: "←", 124: "→", 125: "↓", 126: "↑", 115: "Home", 119: "End",
    116: "PgUp", 121: "PgDn",
  ]

  /// 把 keyCode + Carbon modifiers 转成可读文案（如「⌥V」）
  static func describe(keyCode: Int, modifiers: Int) -> String {
    var result = ""
    let mask = UInt32(modifiers)
    for (flag, name) in modifierNames where mask & flag != 0 {
      result += name
    }
    result += keyNames[keyCode] ?? "Key(\(keyCode))"
    return result
  }

  /// 把 NSEvent.ModifierFlags 转成 Carbon modifier 掩码（录制器使用）
  static func carbonModifiers(from flags: NSEvent.ModifierFlags) -> Int {
    var carbon: Int = 0
    if flags.contains(.control) { carbon |= Int(controlKey) }
    if flags.contains(.option) { carbon |= Int(optionKey) }
    if flags.contains(.shift) { carbon |= Int(shiftKey) }
    if flags.contains(.command) { carbon |= Int(cmdKey) }
    return carbon
  }
}
