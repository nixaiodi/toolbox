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

  /// 文字区内边距——必须与 ToastHUDView.draw 使用同一组常量，
  /// 否则 panel 高度与绘制 rect 不一致会裁掉字形底部（2026-09-09 用户实机反馈）。
  static let padH: CGFloat = 16
  static let padV: CGFloat = 12

  /// 显示 toast。
  /// - Parameters:
  ///   - text: 单行或含 \n 的多行文案（纯中文）
  ///   - duration: 停留秒数；传 0 表示 sticky（权限类），需手动 hideSticky
  ///   - screen: 目标屏幕；nil 时落在光标所在屏，再回退主屏
  static func show(
    _ text: String,
    duration: TimeInterval = 1.8,
    on screen: NSScreen? = nil
  ) {
    if Thread.isMainThread {
      MainActor.assumeIsolated {
        showOnMain(text, duration: duration, screen: screen)
      }
    } else {
      nonisolated(unsafe) let targetScreen = screen
      DispatchQueue.main.async {
        showOnMain(text, duration: duration, screen: targetScreen)
      }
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

  private static func preferredScreen(_ explicit: NSScreen?) -> NSScreen? {
    if let explicit { return explicit }
    let mouse = NSEvent.mouseLocation
    return NSScreen.screens.first { $0.frame.contains(mouse) }
      ?? NSScreen.main
      ?? NSScreen.screens.first
  }

  @MainActor
  private static func showOnMain(
    _ text: String,
    duration: TimeInterval,
    screen explicitScreen: NSScreen?
  ) {
    task?.cancel()
    task = nil
    window?.close()
    window = nil
    isSticky = duration <= 0

    guard let screen = preferredScreen(explicitScreen) else { return }
    let screenFrame = screen.frame
    guard screenFrame.width > 0 else { return }

    let paragraph = NSMutableParagraphStyle()
    paragraph.alignment = .center
    paragraph.lineSpacing = 2
    let attrs: [NSAttributedString.Key: Any] = [
      .font: NSFont.systemFont(ofSize: 13, weight: .medium),
      .foregroundColor: ToolboxGlassTheme.labelPrimary,
      .paragraphStyle: paragraph,
    ]
    let attributed = NSAttributedString(string: text, attributes: attrs)
    let maxTextWidth = max(screenFrame.width * 0.55, 160)
    let textSize = attributed.boundingRect(
      with: NSSize(width: maxTextWidth, height: 400),
      options: [.usesLineFragmentOrigin, .usesFontLeading]
    ).size
    // panel 尺寸 = 文字尺寸 + 与 draw 同步的内边距（保证字形不被裁切）
    let width = min(
      max(ceil(textSize.width) + padH * 2, 180),
      screenFrame.width * 0.72
    )
    let height = min(
      max(ceil(textSize.height) + padV * 2, 36),
      160
    )
    // 目标屏幕下方居中（AppKit y 向上：靠近 bottom）
    let origin = NSPoint(
      x: screenFrame.midX - width / 2,
      y: screenFrame.minY + 56
    )

    let panel = NSPanel(
      contentRect: NSRect(origin: origin, size: NSSize(width: width, height: height)),
      styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered, defer: false
    )
    panel.level = .statusBar
    panel.backgroundColor = .clear
    panel.isOpaque = false
    panel.hasShadow = false
    panel.ignoresMouseEvents = true
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    panel.isFloatingPanel = true
    panel.becomesKeyOnlyIfNeeded = true

    let container = NSView(frame: NSRect(origin: .zero, size: panel.frame.size))
    container.wantsLayer = true
    let installed = ToolboxGlass.installGlass(in: container, cornerRadius: 14, style: .clear)
    let view = ToastHUDView(frame: installed.contentHost.bounds, text: attributed)
    view.autoresizingMask = [.width, .height]
    installed.contentHost.addSubview(view)
    panel.contentView = container
    // 面板每次新建，AppKit 会用"当前主屏"的倍率初始化 layer——在 1x 外接屏上
    // 会把文字按 2 倍渲染再缩回，视觉上发虚（见 WindowBackingScale 说明）
    WindowBackingScale.apply(panel, for: screen)
    panel.alphaValue = 0
    panel.orderFrontRegardless()
    NSAnimationContext.runAnimationGroup { ctx in
      ctx.duration = 0.12
      panel.animator().alphaValue = 1
    }
    window = panel

    guard duration > 0 else { return }
    // 闭包标注 @MainActor：NSPanel 是主 actor 隔离类型，未隔离的并发闭包捕获它
    // 在 Swift 6 语言模式下是编译错误（2026-09-09 P2-1）。标注后既消警告，
    // 也免去内部的 MainActor.run 跳转。
    task = Task { @MainActor [weak panel] in
      try? await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
      guard !Task.isCancelled else { return }
      Self.fadeOut(panel)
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
  required init?(coder: NSCoder) { return nil }

  override func draw(_ dirtyRect: NSRect) {
    let padH = ToastHUD.padH
    let padV = ToastHUD.padV
    let rect = NSRect(
      x: padH, y: padV,
      width: bounds.width - padH * 2,
      height: bounds.height - padV * 2
    )
    text.draw(with: rect, options: [.usesLineFragmentOrigin, .usesFontLeading])
  }
}
