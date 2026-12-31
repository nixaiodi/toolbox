// Copyright 2026 Toolbox. All rights reserved.
//
// ClipboardHeldWindow.swift
// 剪贴板卡片「摘下悬浮」桌面参考窗（无焦点、支持拖拽与缩放、层级 > 19 避开 MC）

import AppKit
import SwiftUI

final class ClipboardHeldManager {

  static let shared = ClipboardHeldManager()

  private var openPanels: [UUID: HeldClipboardPanel] = [:]

  private init() {}

  func show(item: ClipboardItem, store: ClipboardStore) {
    if let existing = openPanels[item.id] {
      existing.orderFrontRegardless()
      return
    }

    let mouse = NSEvent.mouseLocation
    let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main ?? NSScreen.screens.first
    let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

    let size: NSSize
    if item.kind == .image, let w = item.pixelWidth, let h = item.pixelHeight, w > 0, h > 0 {
      let scale = screen?.backingScaleFactor ?? 2.0
      let naturalW = CGFloat(w) / scale
      let naturalH = CGFloat(h) / scale
      let fit = min(1.0, (visible.width * 0.45) / naturalW, (visible.height * 0.45) / naturalH)
      size = NSSize(width: max(180, naturalW * fit + 12), height: max(120, naturalH * fit + 12))
    } else {
      size = NSSize(width: 280, height: 240)
    }

    let step = CGFloat(openPanels.count % 6) * 24
    let origin = NSPoint(
      x: visible.midX - size.width / 2 + step,
      y: visible.midY - size.height / 2 - step
    )
    let panel = HeldClipboardPanel(
      contentRect: NSRect(origin: origin, size: size),
      styleMask: [.borderless, .resizable, .nonactivatingPanel],
      backing: .buffered,
      defer: false
    )
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = false
    // 层级 23 > 19，严守 MC 覆盖窗边界
    panel.level = NSWindow.Level(rawValue: 23)
    panel.collectionBehavior = [.canJoinAllSpaces, .ignoresCycle, .fullScreenAuxiliary]
    panel.isMovableByWindowBackground = true
    panel.minSize = NSSize(width: 140, height: 100)
    panel.hidesOnDeactivate = false

    let itemID = item.id
    let rootView = HeldClipboardCardContent(
      item: item,
      image: item.kind == .image ? store.thumbnail(for: item, maxPixelDimension: 1400) : nil,
      fullText: item.kind == .image ? "" : store.fullText(for: item),
      onCopy: { _ = store.writeToPasteboard([itemID]) },
      onClose: { [weak self] in self?.close(id: itemID) }
    )
    panel.contentView = NSHostingView(rootView: rootView)
    panel.contentView?.layoutSubtreeIfNeeded()
    if let screen {
      WindowBackingScale.apply(panel, for: screen)
    }
    panel.installScreenObserver()
    panel.orderFrontRegardless()
    openPanels[itemID] = panel
  }

  func close(id: UUID) {
    guard let panel = openPanels.removeValue(forKey: id) else { return }
    panel.teardownObserver()
    panel.orderOut(nil)
    panel.contentView = nil
  }

  func closeAll() {
    for (_, panel) in openPanels {
      panel.teardownObserver()
      panel.orderOut(nil)
      panel.contentView = nil
    }
    openPanels.removeAll()
  }
}

private final class HeldClipboardPanel: NSPanel {
  private var screenObserver: NSObjectProtocol?

  override var canBecomeKey: Bool { false }
  override var canBecomeMain: Bool { false }

  func installScreenObserver() {
    teardownObserver()
    screenObserver = NotificationCenter.default.addObserver(
      forName: NSWindow.didChangeScreenNotification,
      object: self,
      queue: .main
    ) { [weak self] _ in
      guard let self, let screen = self.screen else { return }
      WindowBackingScale.apply(self, for: screen)
    }
  }

  func teardownObserver() {
    if let screenObserver {
      NotificationCenter.default.removeObserver(screenObserver)
      self.screenObserver = nil
    }
  }
}

private struct HeldClipboardCardContent: View {
  let item: ClipboardItem
  let image: NSImage?
  let fullText: String
  let onCopy: () -> Void
  let onClose: () -> Void

  @State private var hovering = false
  @State private var copiedToast = false

  var body: some View {
    ZStack(alignment: .topTrailing) {
      Group {
        if item.kind == .image, let image {
          Image(nsImage: image)
            .resizable()
            .aspectRatio(contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        } else {
          ScrollView {
            Text(fullText)
              .font(.system(size: 12.5, design: item.isCode ? .monospaced : .default))
              .foregroundStyle(ToolboxGlassTheme.swiftUILabelPrimary)
              .textSelection(.enabled)
              .frame(maxWidth: .infinity, alignment: .leading)
              .padding(12)
          }
          .background(ToolboxGlassTheme.swiftUIPlainWellFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
      }
      .padding(6)
      .toolboxGlassBackground(cornerRadius: 16, style: .regular)

      HStack(spacing: 6) {
        Button(action: {
          onCopy()
          copiedToast = true
          DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { copiedToast = false }
        }) {
          Image(systemName: copiedToast ? "checkmark" : "doc.on.doc")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(copiedToast ? ToolboxGlassTheme.swiftUIAccentBlue : ToolboxGlassTheme.swiftUILabelPrimary)
            .frame(width: 22, height: 22)
            .background(
              Circle()
                .fill(
                  LinearGradient(
                    colors: [ToolboxGlassTheme.swiftUIClearControlTop, ToolboxGlassTheme.swiftUIClearControlBottom],
                    startPoint: .top,
                    endPoint: .bottom
                  )
                )
                .overlay(Circle().strokeBorder(ToolboxGlassTheme.swiftUIClearControlBorder, lineWidth: 0.75))
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("复制悬浮内容")

        Button(action: onClose) {
          Image(systemName: "xmark")
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(ToolboxGlassTheme.swiftUILabelPrimary)
            .frame(width: 22, height: 22)
            .background(
              Circle()
                .fill(
                  LinearGradient(
                    colors: [ToolboxGlassTheme.swiftUIClearControlTop, ToolboxGlassTheme.swiftUIClearControlBottom],
                    startPoint: .top,
                    endPoint: .bottom
                  )
                )
                .overlay(Circle().strokeBorder(ToolboxGlassTheme.swiftUIClearControlBorder, lineWidth: 0.75))
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("关闭悬浮窗")
      }
      .padding(10)
      .opacity(hovering ? 1 : 0.55)
    }
    .onHover { hovering = $0 }
  }
}
