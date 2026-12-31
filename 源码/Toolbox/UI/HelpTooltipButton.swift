// Copyright 2026 Toolbox. All rights reserved.
//
// HelpTooltipButton.swift
// 工具箱 通用「?」悬停用法气泡组件
//
// 设计约束：
// 1. 悬停时使用独立的 nonactivatingPanel 展示，绝不嵌套 SwiftUI.popover（避免抢焦点导致主 Popover 意外收起）。
// 2. ignoresMouseEvents = true，面板层级 > 19（避开 MC 覆盖窗判据），移出即 orderOut 零常驻资源。
// 3. 纯中文提示文案，支持编号要点与可选警示条。

import AppKit
import SwiftUI

/// 功能开关旁的小「?」悬停按钮
struct HelpTooltipButton: View {
  let title: String
  let tips: [String]
  var warning: String? = nil

  @State private var id = UUID()
  @State private var hovering = false
  @State private var anchorView: NSView?

  var body: some View {
    Image(systemName: "questionmark")
      .font(.system(size: 8.5, weight: .bold))
      .foregroundColor(hovering ? ToolboxGlassTheme.swiftUILabelPrimary : ToolboxGlassTheme.swiftUILabelSecondary)
      .frame(width: 15, height: 15)
      .background(
        Circle()
          .fill(hovering ? ToolboxGlassTheme.swiftUIAccentBlue.opacity(0.18) : ToolboxGlassTheme.swiftUIPlainWellFill)
          .overlay(
            Circle().strokeBorder(
              hovering ? ToolboxGlassTheme.swiftUIAccentBlue.opacity(0.38) : ToolboxGlassTheme.swiftUISubtleDivider,
              lineWidth: 0.6
            )
          )
      )
      .contentShape(Circle().inset(by: -4))
      .background(HelpAnchorProbe(anchorView: $anchorView))
      .accessibilityLabel("\(title)：\(tips.joined(separator: "；"))")
      .onHover { inside in
        hovering = inside
        if inside, let view = anchorView, let win = view.window {
          let rectInWin = view.convert(view.bounds, to: nil)
          let screenRect = win.convertToScreen(rectInWin)
          HelpTooltipPanel.shared.show(
            owner: id,
            title: title,
            tips: tips,
            warning: warning,
            anchorScreenRect: screenRect,
            hostWindow: win
          )
        } else {
          HelpTooltipPanel.shared.hide(owner: id)
        }
      }
      .onDisappear {
        hovering = false
        HelpTooltipPanel.shared.hide(owner: id)
      }
      .onReceive(NotificationCenter.default.publisher(for: HelpTooltipPanel.didHideAllNotification)) { _ in
        hovering = false
      }
  }
}

private struct HelpAnchorProbe: NSViewRepresentable {
  @Binding var anchorView: NSView?

  func makeNSView(context: Context) -> NSView {
    let view = NSView()
    DispatchQueue.main.async {
      anchorView = view
    }
    return view
  }

  func updateNSView(_ nsView: NSView, context: Context) {
    if anchorView !== nsView {
      DispatchQueue.main.async {
        anchorView = nsView
      }
    }
  }
}

// MARK: - 独立悬停浮层

@MainActor
final class HelpTooltipPanel {
  static let shared = HelpTooltipPanel()
  static let didHideAllNotification = Notification.Name("com.toolbox.helpTooltip.didHideAll")

  private var panel: NSPanel?
  private var currentOwner: UUID?
  private var windowObservers: [NSObjectProtocol] = []

  private init() {}

  func show(
    owner: UUID,
    title: String,
    tips: [String],
    warning: String?,
    anchorScreenRect: NSRect,
    hostWindow: NSWindow?
  ) {
    currentOwner = owner
    installDismissObservers(for: hostWindow)

    let content = HelpTooltipContentView(title: title, tips: tips, warning: warning)
    let hosting = NSHostingView(rootView: content)
    let fitting = hosting.fittingSize
    let width = max(230, min(280, fitting.width))
    let height = max(48, fitting.height)

    let p = ensurePanel()
    hosting.frame = NSRect(x: 0, y: 0, width: width, height: height)
    p.contentView = hosting
    p.contentView?.layoutSubtreeIfNeeded()

    let (frame, screen) = placedFrame(
      size: NSSize(width: width, height: height),
      anchor: anchorScreenRect,
      hostWindowFrame: hostWindow?.frame
    )
    p.setFrame(frame, display: false)
    if let screen {
      WindowBackingScale.apply(p, for: screen)
    }
    p.alphaValue = 1
    p.orderFrontRegardless()
  }

  func hide(owner: UUID) {
    guard currentOwner == owner else { return }
    hideAll()
  }

  func hideAll() {
    let hadOwner = currentOwner != nil || panel?.isVisible == true
    currentOwner = nil
    removeDismissObservers()
    panel?.orderOut(nil)
    panel?.contentView = nil
    if hadOwner {
      NotificationCenter.default.post(name: Self.didHideAllNotification, object: nil)
    }
  }

  private func installDismissObservers(for hostWindow: NSWindow?) {
    removeDismissObservers()
    let nc = NotificationCenter.default
    if let hostWindow {
      let closeObs = nc.addObserver(
        forName: NSWindow.willCloseNotification,
        object: hostWindow,
        queue: .main
      ) { [weak self] _ in
        Task { @MainActor in self?.hideAll() }
      }
      let resignKeyObs = nc.addObserver(
        forName: NSWindow.didResignKeyNotification,
        object: hostWindow,
        queue: .main
      ) { [weak self] _ in
        Task { @MainActor in self?.hideAll() }
      }
      windowObservers.append(contentsOf: [closeObs, resignKeyObs])
    }
    let appResignObs = nc.addObserver(
      forName: NSApplication.didResignActiveNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      Task { @MainActor in self?.hideAll() }
    }
    windowObservers.append(appResignObs)
  }

  private func removeDismissObservers() {
    let nc = NotificationCenter.default
    for obs in windowObservers {
      nc.removeObserver(obs)
    }
    windowObservers.removeAll()
  }

  private func ensurePanel() -> NSPanel {
    if let existing = panel { return existing }
    let p = NSPanel(
      contentRect: .zero,
      styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered,
      defer: false
    )
    p.isOpaque = false
    p.backgroundColor = .clear
    p.hasShadow = false
    p.ignoresMouseEvents = true
    p.hidesOnDeactivate = false
    // > 19，严格避开调度中心 2...19 覆盖窗判据
    p.level = .popUpMenu
    p.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle, .fullScreenAuxiliary]
    panel = p
    return p
  }

  private func placedFrame(
    size: NSSize,
    anchor: NSRect,
    hostWindowFrame: NSRect?
  ) -> (NSRect, NSScreen?) {
    let screen = NSScreen.screens.first { $0.frame.intersects(anchor) } ?? NSScreen.main ?? NSScreen.screens.first
    let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

    // 优先放在按钮右侧（或 Popover 外侧），若右侧贴屏边且左侧向内会遮挡主面板，则向 Popover 左外侧弹出
    var x = anchor.maxX + 10
    if x + size.width > visible.maxX - 8 {
      if let hostFrame = hostWindowFrame, hostFrame.minX - size.width - 10 >= visible.minX + 8 {
        x = hostFrame.minX - size.width - 10
      } else {
        x = anchor.minX - size.width - 10
      }
    }
    x = max(visible.minX + 8, min(x, visible.maxX - size.width - 8))

    var y = anchor.midY - size.height / 2
    y = max(visible.minY + 8, min(y, visible.maxY - size.height - 8))

    return (NSRect(x: x.rounded(), y: y.rounded(), width: size.width, height: size.height), screen)
  }
}

private struct HelpTooltipContentView: View {
  let title: String
  let tips: [String]
  let warning: String?

  var body: some View {
    VStack(alignment: .leading, spacing: 7) {
      Text(title)
        .font(.system(size: 11, weight: .semibold))
        .foregroundColor(ToolboxGlassTheme.swiftUILabelPrimary)

      ForEach(Array(tips.enumerated()), id: \.offset) { idx, tip in
        HStack(alignment: .top, spacing: 6) {
          Text("\(idx + 1)")
            .font(.system(size: 8.5, weight: .semibold))
            .foregroundColor(ToolboxGlassTheme.swiftUILabelSecondary)
            .frame(width: 14, height: 14)
            .background(Circle().fill(ToolboxGlassTheme.swiftUIPlainWellFill))
            .padding(.top, 1.5)

          Text(tip)
            .font(.system(size: 10.5))
            .foregroundColor(ToolboxGlassTheme.swiftUILabelPrimary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }

      if let warning, !warning.isEmpty {
        HStack(alignment: .top, spacing: 6) {
          Image(systemName: "exclamationmark.triangle.fill")
            .font(.system(size: 10))
            .foregroundColor(ToolboxGlassTheme.swiftUIWarningOrange)
            .padding(.top, 1.5)
          Text(warning)
            .font(.system(size: 10))
            .foregroundColor(ToolboxGlassTheme.swiftUIWarningOrange)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.top, 2)
      }
    }
    .padding(12)
    .frame(width: 260, alignment: .leading)
    .toolboxGlassBackground(cornerRadius: 12, style: .regular)
    .overlay {
      if #available(macOS 26.0, *) {
        RoundedRectangle(cornerRadius: 12, style: .continuous)
          .strokeBorder(ToolboxGlassTheme.swiftUIPanelBorder, lineWidth: 0.75)
      }
    }
    .padding(4)
  }
}
