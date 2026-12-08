// Copyright 2026 Toolbox. All rights reserved.
//
// ClipboardHotkeyManager.swift
// 剪贴板（晾衣绳）全局热键管理器（Carbon RegisterEventHotKey，零轮询）

import Carbon.HIToolbox
import Foundation

final class ClipboardHotkeyManager {

  private static let signature: OSType = 0x5442_434C // 'TBCL'
  private static let hotKeyIDValue: UInt32 = 1

  private var hotKeyRef: EventHotKeyRef?
  private var eventHandlerRef: EventHandlerRef?
  private var registeredCombo: HotkeyCombo?

  var onTrigger: (() -> Void)?

  deinit {
    unregister()
  }

  @discardableResult
  func register(combo: HotkeyCombo) -> Bool {
    if registeredCombo == combo, hotKeyRef != nil {
      return true
    }

    var newRef: EventHotKeyRef?
    let id = EventHotKeyID(signature: Self.signature, id: Self.hotKeyIDValue)
    let status = RegisterEventHotKey(
      combo.keyCode,
      combo.modifiers,
      id,
      GetApplicationEventTarget(),
      0,
      &newRef
    )
    guard status == noErr else {
      Logger.warning("剪贴板热键注册失败（OSStatus=\(status)，组合=\(combo.displayFull)）", module: "Clipboard")
      return false
    }

    do {
      try installHandlerIfNeeded()
    } catch {
      if let ref = newRef { UnregisterEventHotKey(ref) }
      return false
    }

    if let oldRef = hotKeyRef {
      UnregisterEventHotKey(oldRef)
    }
    hotKeyRef = newRef
    registeredCombo = combo
    Logger.info("剪贴板热键就绪: \(combo.displayFull)", module: "Clipboard")
    return true
  }

  func unregister() {
    if let ref = hotKeyRef {
      UnregisterEventHotKey(ref)
      hotKeyRef = nil
    }
    registeredCombo = nil
    if let handler = eventHandlerRef {
      RemoveEventHandler(handler)
      eventHandlerRef = nil
    }
  }

  private func installHandlerIfNeeded() throws {
    guard eventHandlerRef == nil else { return }
    var spec = EventTypeSpec(
      eventClass: OSType(kEventClassKeyboard),
      eventKind: UInt32(kEventHotKeyPressed)
    )
    let selfPtr = Unmanaged.passUnretained(self).toOpaque()
    var ref: EventHandlerRef?
    let status = InstallEventHandler(
      GetApplicationEventTarget(),
      { _, event, userData -> OSStatus in
        guard let userData, let event else { return OSStatus(eventNotHandledErr) }
        var hotKeyID = EventHotKeyID()
        let err = GetEventParameter(
          event,
          EventParamName(kEventParamDirectObject),
          EventParamType(typeEventHotKeyID),
          nil,
          MemoryLayout<EventHotKeyID>.size,
          nil,
          &hotKeyID
        )
        guard err == noErr,
              hotKeyID.signature == ClipboardHotkeyManager.signature,
              hotKeyID.id == ClipboardHotkeyManager.hotKeyIDValue else {
          return OSStatus(eventNotHandledErr)
        }
        let mgr = Unmanaged<ClipboardHotkeyManager>.fromOpaque(userData).takeUnretainedValue()
        DispatchQueue.main.async {
          mgr.onTrigger?()
        }
        return noErr
      },
      1,
      &spec,
      selfPtr,
      &ref
    )
    guard status == noErr else {
      throw NSError(domain: "ClipboardHotkeyManager", code: Int(status))
    }
    eventHandlerRef = ref
  }
}
