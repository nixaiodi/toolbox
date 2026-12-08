// Copyright 2026 Toolbox. All rights reserved.
//
// ScreenshotOCRResultPanel.swift
// 截图 OCR 识别结果轻量浮窗（支持局部划选、再次复制、Esc/关闭即销毁释放）

import AppKit
import Carbon.HIToolbox
import SwiftUI

@MainActor
final class ScreenshotOCRResultPanel {

  static let shared = ScreenshotOCRResultPanel()

  private var panel: NSPanel?
  private var keyMonitor: Any?

  private init() {}

  func show(text: String, near globalRect: CGRect) {
    close()

    let screen = NSScreen.screens.first { $0.frame.intersects(globalRect) }
      ?? NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }
      ?? NSScreen.main
      ?? NSScreen.screens.first
    let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

    let lineCount = text.components(separatedBy: .newlines).count
    let width: CGFloat = 420
    let height: CGFloat = min(440, max(180, CGFloat(lineCount) * 20 + 110))

    let originX = max(visible.minX + 16, min(globalRect.midX - width / 2, visible.maxX - width - 16))
    let originY = max(visible.minY + 16, min(globalRect.midY - height / 2, visible.maxY - height - 16))
    let frame = NSRect(x: originX.rounded(), y: originY.rounded(), width: width, height: height)

    let win = OCRPanelWindow(contentRect: frame)
    let content = ScreenshotOCRResultView(
      text: text,
      lineCount: lineCount,
      onCopyAll: {
        Clipboard.writeText(text)
      },
      onClose: { [weak self] in
        self?.close()
      }
    )
    let host = NSHostingView(rootView: content)
    win.contentView = host
    if let screen {
      WindowBackingScale.apply(win, for: screen)
    }

    NSApp.activate(ignoringOtherApps: true)
    win.makeKeyAndOrderFront(nil)
    panel = win

    keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
      if event.keyCode == UInt16(kVK_Escape) {
        self?.close()
        return nil
      }
      return event
    }
  }

  func close() {
    if let monitor = keyMonitor {
      NSEvent.removeMonitor(monitor)
      keyMonitor = nil
    }
    if let panel {
      panel.orderOut(nil)
      panel.contentView = nil
      self.panel = nil
    }
  }
}

private final class OCRPanelWindow: NSPanel {
  init(contentRect: NSRect) {
    super.init(
      contentRect: contentRect,
      styleMask: [.borderless, .resizable],
      backing: .buffered,
      defer: false
    )
    isOpaque = false
    backgroundColor = .clear
    hasShadow = false
    // 层级 23 > 19，严守 MC 覆盖窗边界
    level = NSWindow.Level(rawValue: 23)
    collectionBehavior = [.canJoinAllSpaces, .ignoresCycle, .fullScreenAuxiliary]
    isMovableByWindowBackground = true
    minSize = NSSize(width: 280, height: 150)
  }

  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { false }
}

private struct ScreenshotOCRResultView: View {
  let text: String
  let lineCount: Int
  let onCopyAll: () -> Void
  let onClose: () -> Void

  @State private var copiedFeedback = true

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 8) {
        Image(systemName: "text.viewfinder")
          .font(.system(size: 13, weight: .semibold))
          .foregroundColor(Color(red: 0.39, green: 0.82, blue: 1.0))

        Text("识别结果 · \(lineCount) 行（已自动复制）")
          .font(.system(size: 12, weight: .semibold))
          .foregroundColor(.white)

        Spacer()

        Button(action: {
          onCopyAll()
          copiedFeedback = true
          DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            copiedFeedback = false
          }
        }) {
          Label(copiedFeedback ? "已复制" : "复制全部", systemImage: copiedFeedback ? "checkmark" : "doc.on.doc")
            .font(.system(size: 11, weight: .medium))
            .foregroundColor(.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Capsule().fill(Color(red: 0.04, green: 0.52, blue: 1.0).opacity(0.72)))
        }
        .buttonStyle(.plain)

        Button(action: onClose) {
          Image(systemName: "xmark")
            .font(.system(size: 10, weight: .bold))
            .foregroundColor(.white.opacity(0.8))
            .frame(width: 22, height: 22)
            .background(Circle().fill(Color.white.opacity(0.12)))
        }
        .buttonStyle(.plain)
      }
      .padding(.horizontal, 14)
      .padding(.vertical, 10)

      Divider().background(Color.white.opacity(0.12))

      ScrollView {
        Text(text)
          .font(.system(size: 12.5))
          .foregroundColor(.white.opacity(0.92))
          .lineSpacing(3)
          .textSelection(.enabled)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(14)
      }
    }
    .background(
      RoundedRectangle(cornerRadius: 16, style: .continuous)
        .fill(Color(red: 0.086, green: 0.086, blue: 0.114).opacity(0.94))
        .overlay(
          RoundedRectangle(cornerRadius: 16, style: .continuous)
            .stroke(Color.white.opacity(0.22), lineWidth: 0.75)
        )
    )
    .onAppear {
      DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
        copiedFeedback = false
      }
    }
  }
}
