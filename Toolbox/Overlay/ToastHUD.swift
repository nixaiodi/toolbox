// Copyright 2026 Toolbox. All rights reserved.
//
// ToastHUD.swift
// 宿主级轻量失败/提示 toast（B-1）
//
// 设计约束（R1 能耗）：
// - 仅事件触发时创建 NSPanel，用完 close，无常驻窗口、无 Timer；
// - 淡出用 Task.sleep 单次延迟（与截图 HUD 同模式）；
// - ignoresMouseEvents=true，不抢焦点、不拦截点击。
// 入口可在任意线程调用，内部统一切主线程。

import AppKit

enum ToastHUD {

  private static var window: NSPanel?
  private static var task: Task<Void, Never>?
  /// 权限类提示常驻：不自动消失，直到 hideSticky() 或新 toast 顶掉
  private static var isSticky = false

  /// 屏幕下方居中 toast。
  /// - Parameters:
  ///   - text: 单行或含 \n 的多行文案（纯中文）
  ///   - duration: 停留秒数；传 0 表示 sticky（权限类），需手动 hideSticky
  static func show(_ text: String, duration: TimeInterval = 1.8) {
    let work = { showOnMain(text, duration: duration) }
    if Thread.isMainThread {
      work()
    } else {
      DispatchQueue.main.async(execute: work)
    }
  }

  /// 关闭 sticky toast（权限恢复后调用）
  static func hideSticky() {
    let work = { hideStickyOnMain() }
    if Thread.isMainThread {
      work()
    } else {
      DispatchQueue.main.async(execute: work)
    }
  }

  private static func showOnMain(_ text: String, duration: TimeInterval) {
    task?.cancel()
    task = nil
    window?.close()
    window = nil
    isSticky = duration <= 0

    let screens = NSScreen.screens
    let mainFrame = screens.first?.frame ?? .zero
    guard mainFrame.width > 0 else { return }

    let paragraph = NSMutableParagraphStyle()
    paragraph.alignment = .center
    paragraph.lineSpacing = 3
    let attrs: [NSAttributedString.Key: Any] = [
      .font: NSFont.systemFont(ofSize: 12, weight: .medium),
      .foregroundColor: NSColor.white.withAlphaComponent(0.92),
      .paragraphStyle: paragraph,
    ]
    let attributed = NSAttributedString(string: text, attributes: attrs)
    let textSize = attributed.boundingRect(
      with: NSSize(width: mainFrame.width * 0.55, height: 200),
      options: [.usesLineFragmentOrigin, .usesFontLeading]
    ).size
    let width = min(max(ceil(textSize.width) + 32, 200), mainFrame.width * 0.7)
    let height = min(max(ceil(textSize.height) + 22, 40), 120)
    // 屏幕下方居中（AppKit y 向上：靠近 bottom）
    let origin = NSPoint(
      x: mainFrame.midX - width / 2,
      y: mainFrame.minY + 72
    )

    let panel = NSPanel(
      contentRect: NSRect(origin: origin, size: NSSize(width: width, height: height)),
      styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered, defer: false
    )
    panel.level = .statusBar
    panel.backgroundColor = .clear
    panel.isOpaque = false
    panel.hasShadow = true
    panel.ignoresMouseEvents = true
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    panel.isFloatingPanel = true
    panel.becomesKeyOnlyIfNeeded = true

    let view = ToastHUDView(frame: NSRect(origin: .zero, size: panel.frame.size), text: attributed)
    panel.contentView = view
    panel.alphaValue = 0
    panel.orderFrontRegardless()
    NSAnimationContext.runAnimationGroup { ctx in
      ctx.duration = 0.12
      panel.animator().alphaValue = 1
    }
    window = panel

    guard duration > 0 else { return }
    task = Task { [weak panel] in
      try? await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
      guard !Task.isCancelled else { return }
      await MainActor.run {
        Self.fadeOut(panel)
      }
    }
  }

  private static func hideStickyOnMain() {
    guard isSticky else { return }
    task?.cancel()
    task = nil
    let panel = window
    window = nil
    isSticky = false
    if let panel { fadeOut(panel) }
  }

  private static func fadeOut(_ panel: NSPanel?) {
    guard let panel else { return }
    NSAnimationContext.runAnimationGroup({ ctx in
      ctx.duration = 0.18
      panel.animator().alphaValue = 0
    }, completionHandler: {
      DispatchQueue.main.async {
        panel.close()
        if ToastHUD.window === panel { ToastHUD.window = nil }
      }
    })
  }
}

// MARK: - View

final class ToastHUDView: NSView {
  private let text: NSAttributedString

  init(frame: NSRect, text: NSAttributedString) {
    self.text = text
    super.init(frame: frame)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func draw(_ dirtyRect: NSRect) {
    let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 12, yRadius: 12)
    NSColor(calibratedWhite: 0.08, alpha: 0.88).setFill()
    path.fill()
    NSColor.white.withAlphaComponent(0.12).setStroke()
    path.lineWidth = 0.5
    path.stroke()

    let pad: CGFloat = 14
    let rect = NSRect(
      x: pad, y: pad,
      width: bounds.width - pad * 2,
      height: bounds.height - pad * 2
    )
    text.draw(with: rect, options: [.usesLineFragmentOrigin, .usesFontLeading])
  }
}
