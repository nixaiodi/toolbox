// Copyright 2026 Toolbox. All rights reserved.
//
// MCKeyboardHotkeys.swift
// 调度中心（Mission Control）键盘热键 — Carbon 门铃
//
// 与截图 HotkeyManager 同一模型：RegisterEventHotKey 系统级注册，
// 未命中组合时进程零唤醒。F3 / ⌃↑ 为固定默认（暂不开放用户改键）；
// 若将来开放改键，须照截图模块「先注册新键 → 成功再注销旧键」实现。

import AppKit
import Carbon.HIToolbox

final class MCKeyboardHotkeys {

  /// 打开 MC 探测（主队列回调）
  var onOpenMissionControl: (() -> Void)?

  private var f3Ref: EventHotKeyRef?
  private var ctrlUpRef: EventHotKeyRef?
  private var eventHandler: EventHandlerRef?
  private var isInstalled = false

  private static weak var activeInstance: MCKeyboardHotkeys?

  /// 'TBMC' — Toolbox Mission Control。同进程多模块热键必须按签名过滤。
  private static let signature = OSType(0x5442_4D43)
  private static let f3ID: UInt32 = 1
  private static let ctrlUpID: UInt32 = 2

  /// F3 keyCode（kVK_F3）
  private static let f3KeyCode: UInt32 = 99
  /// ↑ keyCode（kVK_UpArrow）
  private static let upKeyCode: UInt32 = 126

  func install() {
    uninstall()
    MCKeyboardHotkeys.activeInstance = self

    var eventType = EventTypeSpec(
      eventClass: OSType(kEventClassKeyboard),
      eventKind: UInt32(kEventHotKeyPressed)
    )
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
              hkID.signature == MCKeyboardHotkeys.signature,
              hkID.id == MCKeyboardHotkeys.f3ID || hkID.id == MCKeyboardHotkeys.ctrlUpID else {
          return OSStatus(eventNotHandledErr)
        }
        MCKeyboardHotkeys.activeInstance?.fire()
        return noErr
      },
      1,
      &eventType,
      nil,
      &eventHandler
    )
    guard handlerStatus == noErr else {
      Logger.error("MC 热键处理器安装失败: \(handlerStatus)", module: "MCDetect")
      return
    }

    var f3Ref: EventHotKeyRef?
    let f3Status = RegisterEventHotKey(
      Self.f3KeyCode,
      0,
      EventHotKeyID(signature: Self.signature, id: Self.f3ID),
      GetApplicationEventTarget(),
      0,
      &f3Ref
    )
    self.f3Ref = f3Ref
    if f3Status != noErr {
      Logger.warning("MC F3 热键注册失败: \(f3Status)（三指上滑/空间事件仍可用）", module: "MCDetect")
    }

    var ctrlUpRef: EventHotKeyRef?
    let ctrlUpStatus = RegisterEventHotKey(
      Self.upKeyCode,
      UInt32(controlKey),
      EventHotKeyID(signature: Self.signature, id: Self.ctrlUpID),
      GetApplicationEventTarget(),
      0,
      &ctrlUpRef
    )
    self.ctrlUpRef = ctrlUpRef
    if ctrlUpStatus != noErr {
      Logger.warning("MC ⌃↑ 热键注册失败: \(ctrlUpStatus)", module: "MCDetect")
    }

    isInstalled = true
    Logger.info("MC 键盘热键已注册（Carbon 门铃：F3 / ⌃↑）", module: "MCDetect")
  }

  func uninstall() {
    if let ref = f3Ref {
      UnregisterEventHotKey(ref)
      f3Ref = nil
    }
    if let ref = ctrlUpRef {
      UnregisterEventHotKey(ref)
      ctrlUpRef = nil
    }
    if let handler = eventHandler {
      RemoveEventHandler(handler)
      eventHandler = nil
    }
    if isInstalled {
      isInstalled = false
      Logger.info("MC 键盘热键已注销", module: "MCDetect")
    }
  }

  private func fire() {
    // 根因 2 可观测性：DEBUG → INFO（Release 落盘，区分「没按」与「按了没触发」）
    Logger.info("MC 键盘热键触发（Carbon）", module: "MCDetect")
    onOpenMissionControl?()
  }
}
