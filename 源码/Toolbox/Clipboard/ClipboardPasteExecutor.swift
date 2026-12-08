// Copyright 2026 Toolbox. All rights reserved.
//
// ClipboardPasteExecutor.swift
// 按需向系统 HID 事件流投递 ⌘V（零常驻、仅依赖已授权的辅助功能权限）

import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics

enum ClipboardPasteExecutor {

  /// 向当前焦点输入框投递一次 ⌘V 按键组合；无权限或事件构造失败时返回 false
  @discardableResult
  static func postCommandV() -> Bool {
    guard AXIsProcessTrusted() else { return false }
    guard let source = CGEventSource(stateID: .combinedSessionState) else {
      return false
    }
    let keyV = CGKeyCode(kVK_ANSI_V)
    guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: keyV, keyDown: true),
          let keyUp = CGEvent(keyboardEventSource: source, virtualKey: keyV, keyDown: false) else {
      return false
    }
    keyDown.flags = .maskCommand
    keyUp.flags = .maskCommand
    keyDown.post(tap: .cghidEventTap)
    keyUp.post(tap: .cghidEventTap)
    return true
  }
}
