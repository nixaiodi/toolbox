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
    // BUG-2（2026-09-20）：写回失败时绝不再模拟 ⌘V——否则会把用户剪贴板里
    // 残留的旧内容粘进前台应用，造成"粘出了别的东西"的二次伤害。
    guard writeBack(item: item) else { return }

    // 辅助功能权限校验（不弹窗；未授权则只写回，由日志提示）
    guard AXIsProcessTrusted() else {
      Logger.warning("辅助功能权限未就绪，已写回剪贴板但跳过自动粘贴", module: "Clipboard")
      return
    }
    simulateCmdV()
  }

  /// 仅写回剪贴板（不打内部标记的对外入口不存在——所有写回都必须带标记防回环）。
  ///
  /// ⚠ 顺序契约（2026-09-20 BUG-2）：**先准备好内容，全部成功后才 clearContents()**。
  /// 原实现是 `clearContents()` 打头、图片读盘失败直接 `return`，结果是
  /// 用户此刻剪贴板里的真实内容被永久清空且不可恢复（图片条目文件被外部
  /// 清理/迁移目录后点击回贴即触发）。
  ///
  /// 失败时保持剪贴板**原封不动**：若其中是我们上次写回的内容，它带内部标记，
  /// `ClipboardMonitor` 会跳过捕获；若是用户自己复制的内容，则本来就该保留。
  ///
  /// - Returns: 写回成功 true；失败 false（已记日志 + HUD，剪贴板未被触碰）。
  @discardableResult
  static func writeBack(item: ClipboardItem) -> Bool {
    // —— 阶段一：先把要写入的内容准备好，任何失败都发生在触碰剪贴板之前 ——
    let payload: (data: Data, type: NSPasteboard.PasteboardType)
    switch item.category {
    case .image:
      guard let path = item.imagePath,
            let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else {
        Logger.warning("图片文件缺失，未改动剪贴板（用户原内容已保留）: \(item.imagePath ?? "nil")", module: "Clipboard")
        ToastHUD.show("图片文件已丢失，未改动剪贴板", duration: 2.0)
        return false
      }
      payload = (data, .png)
    case .link, .text:
      guard let data = (item.fullText ?? item.preview).data(using: .utf8) else {
        Logger.warning("文本编码失败，未改动剪贴板", module: "Clipboard")
        ToastHUD.show("该条目无法写回剪贴板", duration: 2.0)
        return false
      }
      payload = (data, .string)
    }

    // —— 阶段二：内容已就绪，此刻才清空并写入 ——
    let pasteboard = NSPasteboard.general
    pasteboard.clearContents()
    guard pasteboard.setData(payload.data, forType: payload.type) else {
      // 写失败同样是"剪贴板已被清空但没写进东西"，必须回滚到"有反馈"而不是静默
      Logger.error("剪贴板写入失败: type=\(payload.type.rawValue)", module: "Clipboard")
      ToastHUD.show("写入剪贴板失败", duration: 2.0)
      return false
    }

    // 内部标记 + 来源标记：轮询读到标记即跳过，杜绝写回→捕获循环
    pasteboard.setString("", forType: NSPasteboard.PasteboardType(ClipboardConstants.internalMarkerType))
    pasteboard.setString("com.toolbox.app", forType: NSPasteboard.PasteboardType("org.nspasteboard.source"))
    return true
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
