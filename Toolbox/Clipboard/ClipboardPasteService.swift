// Copyright 2026 Toolbox. All rights reserved.
//
// ClipboardPasteService.swift
// 剪切板写回 + 自动粘贴（F1，Deck 式）
//
// 两步：1) 把历史条目写回 NSPasteboard（打内部标记防自捕获）；
//       2) CGEvent 模拟 ⌘V 投递给当前前台应用（复用已有辅助功能权限，零新增权限）。
// 仅在用户点击条目的瞬间执行，空闲零开销。

import AppKit
import Accessibility

/// 剪切板写回与粘贴服务
enum ClipboardPasteService {

  /// 把条目写回系统剪贴板并向前台应用模拟 ⌘V
  static func paste(item: ClipboardItem) {
    writeBack(item: item)

    // 辅助功能权限校验（不弹窗；未授权则只写回，由日志提示）
    guard AXIsProcessTrusted() else {
      Logger.warning("辅助功能权限未就绪，已写回剪贴板但跳过自动粘贴", module: "Clipboard")
      return
    }
    simulateCmdV()
  }

  /// 仅写回剪贴板（不打内部标记的对外入口不存在——所有写回都必须带标记防回环）
  static func writeBack(item: ClipboardItem) {
    let pasteboard = NSPasteboard.general
    pasteboard.clearContents()

    switch item.category {
    case .image:
      if let path = item.imagePath, let data = try? Data(contentsOf: URL(fileURLWithPath: path)) {
        pasteboard.setData(data, forType: .png)
      } else {
        Logger.warning("图片文件缺失，无法写回: \(item.imagePath ?? "nil")", module: "Clipboard")
        return
      }
    case .link, .text:
      pasteboard.setString(item.fullText ?? item.preview, forType: .string)
    }

    // 内部标记 + 来源标记：轮询读到标记即跳过，杜绝写回→捕获循环
    pasteboard.setString("", forType: NSPasteboard.PasteboardType(ClipboardConstants.internalMarkerType))
    pasteboard.setString("com.toolbox.app", forType: NSPasteboard.PasteboardType("org.nspasteboard.source"))
  }

  /// 模拟 ⌘V 键击投递到会话事件流（与 Maccy/tinycast 同一实现思路）
  private static func simulateCmdV() {
    let source = CGEventSource(stateID: .combinedSessionState)
    let keyDown = CGEvent(keyboardEventSource: source, virtualKey: UInt16(9), keyDown: true)
    let keyUp = CGEvent(keyboardEventSource: source, virtualKey: UInt16(9), keyDown: false)
    keyDown?.flags = [.maskCommand]
    keyUp?.flags = [.maskCommand]
    // 抑制本地事件窗口期：防止模拟键击被其他拦截器二次消费
    source?.setLocalEventsFilterDuringSuppressionState(
      [.permitLocalMouseEvents, .permitSystemDefinedEvents],
      state: .eventSuppressionStateSuppressionInterval
    )
    keyDown?.post(tap: .cgSessionEventTap)
    keyUp?.post(tap: .cgSessionEventTap)
    Logger.debug("已模拟 ⌘V 粘贴", module: "Clipboard")
  }
}
