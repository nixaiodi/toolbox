// Copyright 2026 Toolbox. All rights reserved.
//
// SelectionView+OCR.swift
// 截图选区原位实况文本（Live Text）交互扩展：
// - 加载提示（识别期间保持截图画面不退出）
// - 识别后直接在选区原图上方高亮可识别文字框
// - 支持 I-Beam 光标、拖拽划选局部文字、双击选整行、⌘A 全选、⌘C 复制并继续对照
// - 选区顶部内/外缘附带轻量级「复制 / 完成」迷你操作条，零常驻功耗

import AppKit

enum SelectionOCRMode: Equatable {
  case inactive
  case loading
  case active
}

final class SelectionOCRController {
  var mode: SelectionOCRMode = .inactive
  var lines: [ScreenshotOCRLine] = []
  var selectionRange: ScreenshotOCRTextRange?
  var dragAnchor: ScreenshotOCRTextPos?
  var dragStartPoint: NSPoint?
  var dragMovedEnough: Bool = false
  var statusToast: String?
  var copyButtonRect: NSRect = .zero
  var exitButtonRect: NSRect = .zero
  var pillBarRect: NSRect = .zero
  var requestGeneration: UInt64 = 0
  var avoidToolbarGlobalRect: NSRect?
  private var toastClearWork: DispatchWorkItem?

  var isActiveOrLoading: Bool { mode != .inactive }

  func reset() {
    toastClearWork?.cancel()
    toastClearWork = nil
    requestGeneration &+= 1
    mode = .inactive
    lines = []
    selectionRange = nil
    dragAnchor = nil
    dragStartPoint = nil
    dragMovedEnough = false
    statusToast = nil
    copyButtonRect = .zero
    exitButtonRect = .zero
    pillBarRect = .zero
  }

  func clearToastOnly(on owner: NSView) {
    guard statusToast != nil else { return }
    toastClearWork?.cancel()
    toastClearWork = nil
    statusToast = nil
    owner.needsDisplay = true
  }

  func showToast(_ message: String, on owner: NSView) {
    toastClearWork?.cancel()
    statusToast = message
    owner.needsDisplay = true
    let work = DispatchWorkItem { [weak self, weak owner] in
      self?.statusToast = nil
      owner?.needsDisplay = true
    }
    toastClearWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.6, execute: work)
  }
}

extension SelectionView {

  // MARK: - 状态控制

  @discardableResult
  func enterOCRLoading() -> UInt64 {
    if translate.isActiveOrLoading {
      translate.reset()
    } else {
      translate.clearToastOnly(on: self)
    }
    // 若正在编辑文字/注释，先落库提交并清除历史标注选中态
    finishTextEditor(committing: true, announceSelection: false)
    finishCalloutEditor(committing: true, announceSelection: false)
    selectedIndex = nil
    selectionAutoSelected = false
    if tool != nil {
      tool = nil
      onToolActivated?(nil)
    }
    ocr.reset()
    ocr.mode = .loading
    window?.invalidateCursorRects(for: self)
    onStateChanged?()
    needsDisplay = true
    return ocr.requestGeneration
  }

  func applyOCRLines(_ lines: [ScreenshotOCRLine]) {
    guard ocr.mode == .loading else { return }
    if lines.isEmpty {
      ocr.reset()
      ocr.showToast("未在选区中识别到文字", on: self)
      window?.invalidateCursorRects(for: self)
      onStateChanged?()
      needsDisplay = true
      return
    }
    ocr.lines = lines
    ocr.mode = .active
    ocr.selectionRange = nil
    ocr.dragAnchor = nil
    if let sel = confirmedRect {
      _ = computeAndSyncOCRMiniBarLayout(in: sel)
    }
    window?.invalidateCursorRects(for: self)
    onStateChanged?()
    needsDisplay = true
  }

  func exitOCRMode() {
    guard ocr.isActiveOrLoading else { return }
    ocr.reset()
    window?.invalidateCursorRects(for: self)
    onStateChanged?()
    needsDisplay = true
  }

  // MARK: - 坐标换算（AppKit 左下原点与 Vision 归一化左下原点一致）

  private func ocrExactRect() -> NSRect? {
    guard let sel = confirmedRect else { return nil }
    if let cached = cachedCropPixel {
      return pixelExactRect(for: cached)
    }
    return sel
  }

  private func ocrNormPoint(from viewPoint: NSPoint) -> CGPoint? {
    guard let r = ocrExactRect(), r.width > 1, r.height > 1 else { return nil }
    return CGPoint(
      x: (viewPoint.x - r.minX) / r.width,
      y: (viewPoint.y - r.minY) / r.height
    )
  }

  private func ocrViewRect(fromNorm normRect: CGRect, in exactRect: NSRect) -> NSRect {
    CGRect(
      x: exactRect.minX + normRect.minX * exactRect.width,
      y: exactRect.minY + normRect.minY * exactRect.height,
      width: normRect.width * exactRect.width,
      height: normRect.height * exactRect.height
    )
  }

  // MARK: - 复制逻辑（留在截图对照界面，不退出）

  @discardableResult
  func copyOCRText(allIfNoSelection: Bool = true) -> Bool {
    guard ocr.mode == .active else { return false }
    let text: String
    if let range = ocr.selectionRange {
      text = ScreenshotOCRPolicy.selectedText(in: ocr.lines, range: range)
    } else if allIfNoSelection {
      text = ScreenshotOCRPolicy.joinAllText(from: ocr.lines)
    } else {
      return false
    }
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return false }
    if Clipboard.writeText(text) {
      let label = ocr.selectionRange != nil ? "已复制选中 \(trimmed.count) 字" : "已复制全部 \(trimmed.count) 字"
      ocr.showToast(label, on: self)
      if let sel = confirmedRect { _ = computeAndSyncOCRMiniBarLayout(in: sel) }
      return true
    }
    return false
  }

  func selectAllOCRText() {
    guard ocr.mode == .active, !ocr.lines.isEmpty,
          let lastLine = ocr.lines.last, !lastLine.chars.isEmpty else { return }
    ocr.selectionRange = ScreenshotOCRTextRange(
      anchor: ScreenshotOCRTextPos(lineIndex: 0, charIndex: 0),
      focus: ScreenshotOCRTextPos(lineIndex: ocr.lines.count - 1, charIndex: lastLine.chars.count - 1)
    )
    if let sel = confirmedRect { _ = computeAndSyncOCRMiniBarLayout(in: sel) }
    needsDisplay = true
  }

  // MARK: - 事件分发（仅 ocr.isActiveOrLoading 时接管）

  func ocrHandleMouseDown(with event: NSEvent, at p: NSPoint) -> Bool {
    guard ocr.isActiveOrLoading else { return false }
    if let win = window, win.firstResponder !== self {
      win.makeFirstResponder(self)
    }

    if ocr.mode == .loading {
      return true // 识别中吞掉画布误触，不退截图
    }

    // 1. 迷你操作胶囊按钮命中
    if ocr.copyButtonRect.contains(p) {
      _ = copyOCRText(allIfNoSelection: true)
      return true
    }
    if ocr.exitButtonRect.contains(p) {
      exitOCRMode()
      return true
    }
    if ocr.pillBarRect.contains(p) {
      return true
    }

    guard let norm = ocrNormPoint(from: p) else { return true }
    guard let hit = ScreenshotOCRPolicy.hitTest(lines: ocr.lines, pointNorm: norm, maxSnapDistance: 0.025) else {
      // 点击空白处清除局部划选，留在 OCR 模式继续对照
      ocr.selectionRange = nil
      ocr.dragAnchor = nil
      needsDisplay = true
      return true
    }

    // 双击快速选中整行
    if event.clickCount >= 2, ocr.lines.indices.contains(hit.lineIndex) {
      let line = ocr.lines[hit.lineIndex]
      if !line.chars.isEmpty {
        ocr.selectionRange = ScreenshotOCRTextRange(
          anchor: ScreenshotOCRTextPos(lineIndex: hit.lineIndex, charIndex: 0),
          focus: ScreenshotOCRTextPos(lineIndex: hit.lineIndex, charIndex: line.chars.count - 1)
        )
        ocr.dragAnchor = nil
        ocr.dragStartPoint = nil
        ocr.dragMovedEnough = false
        needsDisplay = true
        return true
      }
    }

    // 单击先记录锚点，拖过阈值或跨字符时才激活高亮（单击松开即视作取消选区）
    ocr.dragAnchor = hit
    ocr.dragStartPoint = p
    ocr.dragMovedEnough = false
    if ocr.selectionRange != nil {
      ocr.selectionRange = nil
      needsDisplay = true
    }
    return true
  }

  func ocrHandleMouseDragged(at p: NSPoint) -> Bool {
    guard ocr.isActiveOrLoading else { return false }
    guard ocr.mode == .active, let anchor = ocr.dragAnchor,
          let norm = ocrNormPoint(from: p),
          let focus = ScreenshotOCRPolicy.hitTest(lines: ocr.lines, pointNorm: norm, maxSnapDistance: 2.0) else {
      return true
    }
    if !ocr.dragMovedEnough {
      let dist = ocr.dragStartPoint.map { hypot(p.x - $0.x, p.y - $0.y) } ?? 0
      if dist < 3 && focus == anchor {
        return true
      }
      ocr.dragMovedEnough = true
    }
    ocr.selectionRange = ScreenshotOCRTextRange(anchor: anchor, focus: focus)
    needsDisplay = true
    return true
  }

  func ocrHandleMouseUp() -> Bool {
    guard ocr.isActiveOrLoading else { return false }
    if ocr.dragAnchor != nil && !ocr.dragMovedEnough && ocr.selectionRange != nil {
      ocr.selectionRange = nil
      needsDisplay = true
    }
    ocr.dragAnchor = nil
    ocr.dragStartPoint = nil
    ocr.dragMovedEnough = false
    return true
  }

  func ocrHandleMouseMoved(at p: NSPoint) -> Bool {
    guard ocr.isActiveOrLoading else { return false }
    if ocr.mode == .loading {
      NSCursor.arrow.set()
      return true
    }
    if ocr.pillBarRect.contains(p) {
      NSCursor.arrow.set()
    } else if let sel = confirmedRect, sel.contains(p) {
      NSCursor.iBeam.set()
    } else {
      NSCursor.arrow.set()
    }
    return true
  }

  func ocrHandleKeyDown(with event: NSEvent) -> Bool {
    guard ocr.isActiveOrLoading else { return false }
    let chars = event.charactersIgnoringModifiers ?? ""
    let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])

    if mods == .command, chars == "c" || chars == "C" {
      _ = copyOCRText(allIfNoSelection: true)
      return true
    }
    if mods == .command, chars == "a" || chars == "A" {
      selectAllOCRText()
      return true
    }
    if event.keyCode == 53 { // Esc
      if ocr.selectionRange != nil {
        ocr.selectionRange = nil
        needsDisplay = true
      } else {
        exitOCRMode()
      }
      return true
    }
    if mods.isEmpty, event.keyCode == 36 || event.keyCode == 76 { // Return
      _ = copyOCRText(allIfNoSelection: true)
      return true
    }
    return true
  }

  func ocrContextMenu(at p: NSPoint) -> NSMenu? {
    guard ocr.mode == .active, let sel = confirmedRect, sel.contains(p) else { return nil }
    let menu = NSMenu()
    if ocr.selectionRange != nil {
      menu.addItem(ClosureMenuItem(title: "复制选中文字") { [weak self] in
        _ = self?.copyOCRText(allIfNoSelection: false)
      })
    }
    menu.addItem(ClosureMenuItem(title: "复制全部文字") { [weak self] in
      self?.selectAllOCRText()
      _ = self?.copyOCRText(allIfNoSelection: true)
    })
    menu.addItem(.separator())
    menu.addItem(ClosureMenuItem(title: "退出文字识别") { [weak self] in
      self?.exitOCRMode()
    })
    return menu
  }

  // MARK: - 原位视觉绘制

  func drawOCROverlay(in sel: NSRect) {
    if let toast = ocr.statusToast, ocr.mode == .inactive {
      drawOCRCenterPill(text: toast, accent: false, around: sel)
      return
    }
    guard ocr.isActiveOrLoading else { return }

    if ocr.mode == .loading {
      drawOCRCenterPill(text: "正在识别选区文字…", accent: true, around: sel)
      return
    }

    guard let exactRect = ocrExactRect() else { return }

    // 1. 识别文本行浅青底提示框（直观对照原图已识别出的文字位置）
    for line in ocr.lines {
      let r = ocrViewRect(fromNorm: line.boundingBox, in: exactRect).insetBy(dx: -2, dy: -1.5)
      let path = NSBezierPath(roundedRect: r, xRadius: 3.5, yRadius: 3.5)
      NSColor(srgbRed: 0.39, green: 0.82, blue: 1.0, alpha: 0.12).setFill()
      path.fill()
      NSColor(srgbRed: 0.39, green: 0.82, blue: 1.0, alpha: 0.32).setStroke()
      path.lineWidth = 0.75
      path.stroke()
    }

    // 2. 已划选文字的系统高亮蓝覆盖层
    if let range = ocr.selectionRange {
      let boxes = ScreenshotOCRPolicy.selectedHighlightBoxes(in: ocr.lines, range: range)
      for box in boxes {
        let r = ocrViewRect(fromNorm: box, in: exactRect).insetBy(dx: -1.5, dy: -1.5)
        let path = NSBezierPath(roundedRect: r, xRadius: 3.5, yRadius: 3.5)
        NSColor(srgbRed: 0.04, green: 0.52, blue: 1.0, alpha: 0.36).setFill()
        path.fill()
        NSColor(srgbRed: 0.39, green: 0.82, blue: 1.0, alpha: 0.78).setStroke()
        path.lineWidth = 1.0
        path.stroke()
      }
    }

    // 3. 迷你实况文本操作胶囊（不退出截图即可复制或反馈）
    drawOCRMiniActionBar(in: sel)
  }

  private func drawOCRCenterPill(text: String, accent: Bool, around sel: NSRect) {
    let font = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
    let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.white]
    let str = NSAttributedString(string: text, attributes: attrs)
    let textSize = str.size()
    let pillW = textSize.width + 32
    let pillH: CGFloat = 34
    let x = max(bounds.minX + 12, min(sel.midX - pillW / 2, bounds.maxX - pillW - 12))
    let y = max(bounds.minY + 12, min(sel.midY - pillH / 2, bounds.maxY - pillH - 12))
    let rect = NSRect(x: x, y: y, width: pillW, height: pillH)

    let path = NSBezierPath(roundedRect: rect, xRadius: pillH / 2, yRadius: pillH / 2)
    NSColor(srgbRed: 0.086, green: 0.086, blue: 0.114, alpha: 0.90).setFill()
    path.fill()
    (accent
      ? NSColor(srgbRed: 0.39, green: 0.82, blue: 1.0, alpha: 0.65)
      : NSColor.white.withAlphaComponent(0.28)).setStroke()
    path.lineWidth = 1.0
    path.stroke()

    str.draw(at: NSPoint(x: rect.minX + 16, y: rect.midY - textSize.height / 2))
  }

  private struct OCRMiniBarLayout {
    let barRect: NSRect
    let copyRect: NSRect
    let exitRect: NSRect
    let statusStr: NSAttributedString
    let copyStr: NSAttributedString
    let exitStr: NSAttributedString
  }

  @discardableResult
  private func computeAndSyncOCRMiniBarLayout(in sel: NSRect) -> OCRMiniBarLayout {
    let rawStatusText: String
    if let toast = ocr.statusToast {
      rawStatusText = toast
    } else if let range = ocr.selectionRange {
      let count = ScreenshotOCRPolicy.selectedText(in: ocr.lines, range: range)
        .trimmingCharacters(in: .whitespacesAndNewlines).count
      rawStatusText = "已选 \(count) 字 · ⌘C"
    } else {
      rawStatusText = "识别 \(ocr.lines.count) 处 · 拖选或复制"
    }
    let statusText = rawStatusText.count > 22 ? String(rawStatusText.prefix(21)) + "…" : rawStatusText

    let copyTitle = ocr.selectionRange != nil ? "复制选中" : "复制全部"
    let exitTitle = "退出识别"

    let labelFont = NSFont.systemFont(ofSize: 11.5, weight: .medium)
    let btnFont = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
    let statusStr = NSAttributedString(string: statusText, attributes: [.font: labelFont, .foregroundColor: NSColor.white.withAlphaComponent(0.88)])
    let copyStr = NSAttributedString(string: copyTitle, attributes: [.font: btnFont, .foregroundColor: NSColor.white])
    let exitStr = NSAttributedString(string: exitTitle, attributes: [.font: labelFont, .foregroundColor: NSColor.white.withAlphaComponent(0.82)])

    let maxAvailableW = max(210, bounds.width - 16)
    let copyW = copyStr.size().width + 20
    let exitW = exitStr.size().width + 18
    let fixedOverhead = 14 + 10 + copyW + 6 + exitW + 8
    let statusW = min(statusStr.size().width, max(60, maxAvailableW - fixedOverhead))
    let totalW = min(maxAvailableW, fixedOverhead + statusW)
    let barH: CGFloat = 32

    let barX = max(bounds.minX + 8, min(sel.midX - totalW / 2, bounds.maxX - totalW - 8))
    let avoidLocal: NSRect? = {
      guard let global = ocr.avoidToolbarGlobalRect, let win = window else { return nil }
      return NSRect(
        x: global.minX - win.frame.minX,
        y: global.minY - win.frame.minY,
        width: global.width,
        height: global.height
      ).insetBy(dx: -4, dy: -4)
    }()

    // 候选顺序：上外缘 -> 下外缘 -> 内侧顶(高足够时) -> 内侧底
    var candidates: [CGFloat] = [sel.maxY + 10, sel.minY - barH - 10]
    if sel.height >= barH + 18 {
      candidates.append(sel.maxY - barH - 10)
      candidates.append(sel.minY + 10)
    }

    let safeTop = bounds.maxY - barH - 8
    let safeBottom = bounds.minY + 8
    var chosenY: CGFloat?
    for cy in candidates {
      guard cy >= safeBottom && cy <= safeTop else { continue }
      let rect = NSRect(x: barX.rounded(), y: cy.rounded(), width: totalW.rounded(), height: barH)
      if let avoidLocal, rect.intersects(avoidLocal) {
        continue
      }
      chosenY = cy
      break
    }
    let barY = chosenY ?? max(safeBottom, min(sel.maxY + 10, safeTop))
    let barRect = NSRect(x: barX.rounded(), y: barY.rounded(), width: totalW.rounded(), height: barH)
    let copyRect = NSRect(x: barRect.minX + 14 + statusW + 10, y: barRect.minY + 4, width: copyW, height: barH - 8)
    let exitRect = NSRect(x: copyRect.maxX + 6, y: barRect.minY + 4, width: exitW, height: barH - 8)

    ocr.pillBarRect = barRect
    ocr.copyButtonRect = copyRect
    ocr.exitButtonRect = exitRect
    return OCRMiniBarLayout(
      barRect: barRect,
      copyRect: copyRect,
      exitRect: exitRect,
      statusStr: statusStr,
      copyStr: copyStr,
      exitStr: exitStr
    )
  }

  private func drawOCRMiniActionBar(in sel: NSRect) {
    let layout = computeAndSyncOCRMiniBarLayout(in: sel)
    let barRect = layout.barRect
    let barH = barRect.height

    let barPath = NSBezierPath(roundedRect: barRect, xRadius: barH / 2, yRadius: barH / 2)
    NSColor(srgbRed: 0.086, green: 0.086, blue: 0.114, alpha: 0.90).setFill()
    barPath.fill()
    NSColor(srgbRed: 0.39, green: 0.82, blue: 1.0, alpha: 0.42).setStroke()
    barPath.lineWidth = 0.9
    barPath.stroke()

    let textMaxW = max(40, layout.copyRect.minX - (barRect.minX + 14) - 8)
    layout.statusStr.draw(in: NSRect(
      x: barRect.minX + 14,
      y: barRect.midY - layout.statusStr.size().height / 2,
      width: textMaxW,
      height: layout.statusStr.size().height + 2
    ))

    let copyRect = layout.copyRect
    let copyPath = NSBezierPath(roundedRect: copyRect, xRadius: (barH - 8) / 2, yRadius: (barH - 8) / 2)
    NSColor(srgbRed: 0.04, green: 0.52, blue: 1.0, alpha: 0.85).setFill()
    copyPath.fill()
    layout.copyStr.draw(at: NSPoint(x: copyRect.midX - layout.copyStr.size().width / 2, y: copyRect.midY - layout.copyStr.size().height / 2))

    let exitRect = layout.exitRect
    let exitPath = NSBezierPath(roundedRect: exitRect, xRadius: (barH - 8) / 2, yRadius: (barH - 8) / 2)
    NSColor.white.withAlphaComponent(0.14).setFill()
    exitPath.fill()
    layout.exitStr.draw(at: NSPoint(x: exitRect.midX - layout.exitStr.size().width / 2, y: exitRect.midY - layout.exitStr.size().height / 2))
  }
}
