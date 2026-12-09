// Copyright 2026 Toolbox. All rights reserved.
//
// SelectionView+Translate.swift
// 截图选区方案 A 原位英译中（中文直接覆盖于原英文段落位置）：
// - 加载提示（保持截图覆盖层不退出）
// - 自适应字号与在选区内防截断微扩排版，清晰覆盖原英文段落
// - 支持点击单段复制译文、一键切换「显示原文 / 显示译文」对照、⌘C 复制全部译文、Esc 退出翻译态

import AppKit

enum SelectionTranslateMode: Equatable {
  case inactive
  case loading
  case active
}

final class SelectionTranslateController {
  var mode: SelectionTranslateMode = .inactive
  var blocks: [ScreenshotTranslatedBlock] = []
  var showOriginal: Bool = false
  var hoveredBlockIndex: Int?
  var blockRects: [NSRect] = []
  var statusToast: String?
  var toggleOriginalButtonRect: NSRect = .zero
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
    blocks = []
    showOriginal = false
    hoveredBlockIndex = nil
    blockRects = []
    statusToast = nil
    toggleOriginalButtonRect = .zero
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
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.8, execute: work)
  }
}

extension SelectionView {

  // MARK: - 状态控制

  @discardableResult
  func enterTranslateLoading() -> UInt64 {
    if ocr.isActiveOrLoading {
      ocr.reset()
    } else {
      ocr.clearToastOnly(on: self)
    }
    finishTextEditor(committing: true, announceSelection: false)
    finishCalloutEditor(committing: true, announceSelection: false)
    selectedIndex = nil
    selectionAutoSelected = false
    if tool != nil {
      tool = nil
      onToolActivated?(nil)
    }
    translate.reset()
    translate.mode = .loading
    window?.invalidateCursorRects(for: self)
    onStateChanged?()
    needsDisplay = true
    return translate.requestGeneration
  }

  func applyTranslatedBlocks(_ blocks: [ScreenshotTranslatedBlock]) {
    guard translate.mode == .loading else { return }
    if blocks.isEmpty {
      translate.reset()
      translate.showToast("未在选区中检测到英文内容", on: self)
      window?.invalidateCursorRects(for: self)
      onStateChanged?()
      needsDisplay = true
      return
    }
    translate.blocks = blocks
    translate.showOriginal = false
    translate.hoveredBlockIndex = nil
    translate.mode = .active
    if let sel = confirmedRect {
      syncTranslateRenderLayout(in: sel)
      _ = computeAndSyncTranslateMiniBarLayout(in: sel)
    }
    window?.invalidateCursorRects(for: self)
    onStateChanged?()
    needsDisplay = true
  }

  func failTranslate(message: String) {
    translate.reset()
    translate.showToast(message, on: self)
    window?.invalidateCursorRects(for: self)
    onStateChanged?()
    needsDisplay = true
  }

  func exitTranslateMode() {
    guard translate.isActiveOrLoading else { return }
    translate.reset()
    window?.invalidateCursorRects(for: self)
    onStateChanged?()
    needsDisplay = true
  }

  // MARK: - 坐标换算

  private func translateExactRect() -> NSRect? {
    guard let sel = confirmedRect else { return nil }
    if let cached = cachedCropPixel {
      return pixelExactRect(for: cached)
    }
    return sel
  }

  private func translateViewRect(fromNorm normRect: CGRect, in exactRect: NSRect) -> NSRect {
    CGRect(
      x: exactRect.minX + normRect.minX * exactRect.width,
      y: exactRect.minY + normRect.minY * exactRect.height,
      width: normRect.width * exactRect.width,
      height: normRect.height * exactRect.height
    )
  }

  // MARK: - 译文块自适应布局（确保中文完整展示、不溢出选区）

  private struct TranslatedBlockLayout {
    let rect: NSRect
    let textRect: NSRect
    let attributedText: NSAttributedString
  }

  private func computeBlockLayouts(in sel: NSRect) -> [TranslatedBlockLayout] {
    guard let exactRect = translateExactRect() else { return [] }
    let padX: CGFloat = 6
    let padY: CGFloat = 4

    return translate.blocks.map { block in
      let rawRect = translateViewRect(fromNorm: block.boundingBox, in: exactRect)
      let baseRect = NSRect(
        x: max(sel.minX + 2, rawRect.minX - 3),
        y: max(sel.minY + 2, rawRect.minY - 2),
        width: min(sel.width - 4, rawRect.width + 6),
        height: min(sel.height - 4, rawRect.height + 4)
      )

      let idealFont = max(10.5, min(20.0, block.lineHeight * exactRect.height * 0.72))
      let minFont: CGFloat = 9.5

      let makeAttrs: (CGFloat) -> [NSAttributedString.Key: Any] = { size in
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byWordWrapping
        para.lineSpacing = size <= 11 ? 1.0 : 2.0
        return [
          .font: NSFont.systemFont(ofSize: size, weight: .medium),
          .foregroundColor: NSColor.white,
          .paragraphStyle: para,
        ]
      }

      var chosenSize = minFont
      var chosenAttr = NSAttributedString(string: block.translatedText, attributes: makeAttrs(minFont))
      var boxRect = baseRect
      let targetInnerW = max(24, baseRect.width - padX * 2)
      let targetInnerH = max(14, baseRect.height - padY * 2)

      var candidate = idealFont
      var fitted = false
      while candidate >= minFont - 0.01 {
        let attr = NSAttributedString(string: block.translatedText, attributes: makeAttrs(candidate))
        let measured = attr.boundingRect(
          with: NSSize(width: targetInnerW, height: .greatestFiniteMagnitude),
          options: [.usesLineFragmentOrigin, .usesFontLeading]
        )
        if ceil(measured.height) <= targetInnerH + 2 {
          chosenSize = candidate
          chosenAttr = attr
          fitted = true
          break
        }
        candidate -= 0.5
      }

      if !fitted {
        // 窄框中文略长时，优先按最小字号在选区安全范围内适当放宽宽度、避免换行过多
        let attr = NSAttributedString(string: block.translatedText, attributes: makeAttrs(minFont))
        chosenSize = minFont
        chosenAttr = attr
        let singleLineW = ceil(attr.size().width)
        let maxExpandW = max(baseRect.width, min(sel.width - 8, max(baseRect.width * 1.9, 260)))
        let desiredW = min(maxExpandW, max(baseRect.width, singleLineW + padX * 2 + 4))
        let clampedX = max(sel.minX + 4, min(baseRect.minX, sel.maxX - desiredW - 4))
        let measured = attr.boundingRect(
          with: NSSize(width: max(24, desiredW - padX * 2), height: .greatestFiniteMagnitude),
          options: [.usesLineFragmentOrigin, .usesFontLeading]
        )
        let desiredH = min(sel.height - 8, max(baseRect.height, ceil(measured.height) + padY * 2 + 2))
        // 顶边尽量贴近原英文顶边，高度向下延展并钳制在选区内
        let desiredY = max(sel.minY + 4, min(baseRect.maxY - desiredH, sel.maxY - desiredH - 4))
        boxRect = NSRect(x: clampedX, y: desiredY, width: desiredW, height: desiredH)
      }

      let finalInnerW = max(20, boxRect.width - padX * 2)
      let measuredFinal = chosenAttr.boundingRect(
        with: NSSize(width: finalInnerW, height: .greatestFiniteMagnitude),
        options: [.usesLineFragmentOrigin, .usesFontLeading]
      )
      let textH = min(boxRect.height - padY * 2, ceil(measuredFinal.height) + 2)
      let textY = boxRect.midY - textH / 2
      let textRect = NSRect(
        x: boxRect.minX + padX,
        y: max(boxRect.minY + padY, textY),
        width: finalInnerW,
        height: max(12, textH)
      )
      _ = chosenSize
      return TranslatedBlockLayout(rect: boxRect, textRect: textRect, attributedText: chosenAttr)
    }
  }

  private func syncTranslateRenderLayout(in sel: NSRect) {
    translate.blockRects = computeBlockLayouts(in: sel).map(\.rect)
  }

  // MARK: - 复制逻辑（留在截图对照界面，不退出）

  @discardableResult
  func copyAllTranslatedText() -> Bool {
    guard translate.mode == .active else { return false }
    let text = ScreenshotTranslatePolicy.joinAllTranslations(from: translate.blocks)
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return false }
    if Clipboard.writeText(text) {
      translate.showToast("已复制全部译文 \(trimmed.count) 字", on: self)
      if let sel = confirmedRect { _ = computeAndSyncTranslateMiniBarLayout(in: sel) }
      return true
    }
    return false
  }

  @discardableResult
  private func copySingleTranslatedBlock(at index: Int, sourceText: Bool = false) -> Bool {
    guard translate.mode == .active, translate.blocks.indices.contains(index) else { return false }
    let block = translate.blocks[index]
    let content = sourceText ? block.sourceText : block.translatedText
    let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return false }
    if Clipboard.writeText(trimmed) {
      translate.showToast(sourceText ? "已复制该段原文 \(trimmed.count) 字" : "已复制该段译文 \(trimmed.count) 字", on: self)
      if let sel = confirmedRect { _ = computeAndSyncTranslateMiniBarLayout(in: sel) }
      return true
    }
    return false
  }

  private func hitTestTranslatedBlock(at p: NSPoint) -> Int? {
    // 若存在悬停块且仍包含该点，优先命中它（与置顶视觉顺序一致）
    if let hovered = translate.hoveredBlockIndex,
       translate.blockRects.indices.contains(hovered),
       translate.blockRects[hovered].contains(p) {
      return hovered
    }
    for idx in translate.blockRects.indices.reversed() {
      if translate.blockRects[idx].contains(p) {
        return idx
      }
    }
    return nil
  }

  // MARK: - 事件分发（仅 translate.isActiveOrLoading 时接管）

  func translateHandleMouseDown(with event: NSEvent, at p: NSPoint) -> Bool {
    guard translate.isActiveOrLoading else { return false }
    if let win = window, win.firstResponder !== self {
      win.makeFirstResponder(self)
    }

    if translate.mode == .loading {
      return true
    }

    if translate.toggleOriginalButtonRect.contains(p) {
      translate.showOriginal.toggle()
      if let sel = confirmedRect { _ = computeAndSyncTranslateMiniBarLayout(in: sel) }
      needsDisplay = true
      return true
    }
    if translate.copyButtonRect.contains(p) {
      _ = copyAllTranslatedText()
      return true
    }
    if translate.exitButtonRect.contains(p) {
      exitTranslateMode()
      return true
    }
    if translate.pillBarRect.contains(p) {
      return true
    }

    if let idx = hitTestTranslatedBlock(at: p) {
      _ = copySingleTranslatedBlock(at: idx, sourceText: translate.showOriginal)
      return true
    }

    return true
  }

  func translateHandleMouseDragged(at p: NSPoint) -> Bool {
    guard translate.isActiveOrLoading else { return false }
    return true
  }

  func translateHandleMouseUp() -> Bool {
    guard translate.isActiveOrLoading else { return false }
    return true
  }

  func translateHandleMouseMoved(at p: NSPoint) -> Bool {
    guard translate.isActiveOrLoading else { return false }
    if translate.mode == .loading {
      NSCursor.arrow.set()
      return true
    }
    if translate.pillBarRect.contains(p) {
      if translate.hoveredBlockIndex != nil {
        translate.hoveredBlockIndex = nil
        needsDisplay = true
      }
      NSCursor.pointingHand.set()
      return true
    }
    let hit = hitTestTranslatedBlock(at: p)
    if hit != translate.hoveredBlockIndex {
      translate.hoveredBlockIndex = hit
      needsDisplay = true
    }
    if hit != nil {
      NSCursor.pointingHand.set()
    } else {
      NSCursor.arrow.set()
    }
    return true
  }

  func translateHandleKeyDown(with event: NSEvent) -> Bool {
    guard translate.isActiveOrLoading else { return false }
    let chars = event.charactersIgnoringModifiers ?? ""
    let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])

    if mods == .command, chars == "c" || chars == "C" {
      _ = copyAllTranslatedText()
      return true
    }
    if event.keyCode == 53 { // Esc
      exitTranslateMode()
      return true
    }
    if mods.isEmpty, event.keyCode == 36 || event.keyCode == 76 { // Return
      _ = copyAllTranslatedText()
      return true
    }
    if mods.isEmpty, event.keyCode == 49, translate.mode == .active { // Space 快捷对照原图
      translate.showOriginal.toggle()
      if let sel = confirmedRect { _ = computeAndSyncTranslateMiniBarLayout(in: sel) }
      needsDisplay = true
      return true
    }
    return true
  }

  func translateContextMenu(at p: NSPoint) -> NSMenu? {
    guard translate.mode == .active, let sel = confirmedRect, sel.contains(p) else { return nil }
    let menu = NSMenu()
    if let hit = hitTestTranslatedBlock(at: p) {
      menu.addItem(ClosureMenuItem(title: "复制此段译文") { [weak self] in
        _ = self?.copySingleTranslatedBlock(at: hit, sourceText: false)
      })
      menu.addItem(ClosureMenuItem(title: "复制此段原文") { [weak self] in
        _ = self?.copySingleTranslatedBlock(at: hit, sourceText: true)
      })
      menu.addItem(.separator())
    }
    menu.addItem(ClosureMenuItem(title: "复制全部译文") { [weak self] in
      _ = self?.copyAllTranslatedText()
    })
    let toggleTitle = translate.showOriginal ? "切回中文覆盖" : "显示英文原图"
    menu.addItem(ClosureMenuItem(title: toggleTitle) { [weak self] in
      guard let self else { return }
      self.translate.showOriginal.toggle()
      if let sel = self.confirmedRect { _ = self.computeAndSyncTranslateMiniBarLayout(in: sel) }
      self.needsDisplay = true
    })
    menu.addItem(.separator())
    menu.addItem(ClosureMenuItem(title: "退出翻译") { [weak self] in
      self?.exitTranslateMode()
    })
    return menu
  }

  // MARK: - 原位视觉绘制（方案 A）

  func drawTranslateOverlay(in sel: NSRect) {
    if let toast = translate.statusToast, translate.mode == .inactive {
      drawTranslateCenterPill(text: toast, accent: false, around: sel)
      return
    }
    guard translate.isActiveOrLoading else { return }

    if translate.mode == .loading {
      drawTranslateCenterPill(text: "正在本地识别并英译中…", accent: true, around: sel)
      return
    }

    let layouts = computeBlockLayouts(in: sel)
    translate.blockRects = layouts.map(\.rect)

    if translate.showOriginal {
      // 原图对照态：透出原英文，仅绘制极轻边框便于点选复制
      for (idx, layout) in layouts.enumerated() {
        let hovered = (idx == translate.hoveredBlockIndex)
        let path = NSBezierPath(roundedRect: layout.rect, xRadius: 4, yRadius: 4)
        NSColor(srgbRed: 0.39, green: 0.82, blue: 1.0, alpha: hovered ? 0.22 : 0.08).setFill()
        path.fill()
        NSColor(srgbRed: 0.39, green: 0.82, blue: 1.0, alpha: hovered ? 0.85 : 0.38).setStroke()
        path.lineWidth = hovered ? 1.2 : 0.8
        path.stroke()
      }
    } else {
      // 中文覆盖态：先绘普通块，再把悬停块置顶高亮绘制，防止叠区遮字
      for (idx, layout) in layouts.enumerated() where idx != translate.hoveredBlockIndex {
        drawTranslatedBlockCard(layout, hovered: false)
      }
      if let hovered = translate.hoveredBlockIndex, layouts.indices.contains(hovered) {
        drawTranslatedBlockCard(layouts[hovered], hovered: true)
      }
    }

    drawTranslateMiniActionBar(in: sel)
  }

  private func drawTranslatedBlockCard(_ layout: TranslatedBlockLayout, hovered: Bool) {
    let path = NSBezierPath(roundedRect: layout.rect, xRadius: 5.5, yRadius: 5.5)
    NSColor(srgbRed: 0.086, green: 0.086, blue: 0.114, alpha: hovered ? 0.96 : 0.90).setFill()
    path.fill()
    let strokeColor = hovered
      ? NSColor(srgbRed: 0.39, green: 0.82, blue: 1.0, alpha: 0.92)
      : NSColor.white.withAlphaComponent(0.20)
    strokeColor.setStroke()
    path.lineWidth = hovered ? 1.3 : 0.8
    path.stroke()
    layout.attributedText.draw(with: layout.textRect, options: [.usesLineFragmentOrigin, .usesFontLeading])
  }

  private func drawTranslateCenterPill(text: String, accent: Bool, around sel: NSRect) {
    let font = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
    let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.white]
    let str = NSAttributedString(string: text, attributes: attrs)
    let textSize = str.size()
    let pillW = min(max(120, textSize.width + 32), max(120, bounds.width - 24))
    let pillH: CGFloat = 34
    let x = max(bounds.minX + 12, min(sel.midX - pillW / 2, bounds.maxX - pillW - 12))
    let y = max(bounds.minY + 12, min(sel.midY - pillH / 2, bounds.maxY - pillH - 12))
    let rect = NSRect(x: x, y: y, width: pillW, height: pillH)

    let path = NSBezierPath(roundedRect: rect, xRadius: pillH / 2, yRadius: pillH / 2)
    NSColor(srgbRed: 0.086, green: 0.086, blue: 0.114, alpha: 0.92).setFill()
    path.fill()
    (accent
      ? NSColor(srgbRed: 0.39, green: 0.82, blue: 1.0, alpha: 0.65)
      : NSColor.white.withAlphaComponent(0.28)).setStroke()
    path.lineWidth = 1.0
    path.stroke()

    str.draw(at: NSPoint(x: rect.minX + 16, y: rect.midY - textSize.height / 2))
  }

  private struct TranslateMiniBarLayout {
    let barRect: NSRect
    let toggleRect: NSRect
    let copyRect: NSRect
    let exitRect: NSRect
    let statusStr: NSAttributedString
    let toggleStr: NSAttributedString
    let copyStr: NSAttributedString
    let exitStr: NSAttributedString
  }

  @discardableResult
  private func computeAndSyncTranslateMiniBarLayout(in sel: NSRect) -> TranslateMiniBarLayout {
    let rawStatusText: String
    if let toast = translate.statusToast {
      rawStatusText = toast
    } else if let hovered = translate.hoveredBlockIndex, translate.blocks.indices.contains(hovered) {
      let src = translate.blocks[hovered].sourceText
      rawStatusText = "点击复制 · \(src)"
    } else {
      rawStatusText = "已译 \(translate.blocks.count) 段 · 点击可单段复制"
    }
    let statusText = rawStatusText.count > 22 ? String(rawStatusText.prefix(21)) + "…" : rawStatusText

    let toggleTitle = translate.showOriginal ? "看译文" : "看原文"
    let copyTitle = "复制译文"
    let exitTitle = "退出"

    let labelFont = NSFont.systemFont(ofSize: 11.5, weight: .medium)
    let btnFont = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
    let statusStr = NSAttributedString(string: statusText, attributes: [.font: labelFont, .foregroundColor: NSColor.white.withAlphaComponent(0.88)])
    let toggleStr = NSAttributedString(string: toggleTitle, attributes: [.font: labelFont, .foregroundColor: NSColor.white.withAlphaComponent(0.92)])
    let copyStr = NSAttributedString(string: copyTitle, attributes: [.font: btnFont, .foregroundColor: NSColor.white])
    let exitStr = NSAttributedString(string: exitTitle, attributes: [.font: labelFont, .foregroundColor: NSColor.white.withAlphaComponent(0.82)])

    let maxAvailableW = max(280, bounds.width - 16)
    let toggleW = toggleStr.size().width + 16
    let copyW = copyStr.size().width + 18
    let exitW = exitStr.size().width + 16
    let fixedOverhead = 14 + 10 + toggleW + 6 + copyW + 6 + exitW + 8
    let statusW = min(statusStr.size().width, max(60, maxAvailableW - fixedOverhead))
    let totalW = min(maxAvailableW, fixedOverhead + statusW)
    let barH: CGFloat = 32

    let barX = max(bounds.minX + 8, min(sel.midX - totalW / 2, bounds.maxX - totalW - 8))
    let avoidLocal: NSRect? = {
      guard let global = translate.avoidToolbarGlobalRect, let win = window else { return nil }
      return NSRect(
        x: global.minX - win.frame.minX,
        y: global.minY - win.frame.minY,
        width: global.width,
        height: global.height
      ).insetBy(dx: -4, dy: -4)
    }()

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
    let toggleRect = NSRect(x: barRect.minX + 14 + statusW + 10, y: barRect.minY + 4, width: toggleW, height: barH - 8)
    let copyRect = NSRect(x: toggleRect.maxX + 6, y: barRect.minY + 4, width: copyW, height: barH - 8)
    let exitRect = NSRect(x: copyRect.maxX + 6, y: barRect.minY + 4, width: exitW, height: barH - 8)

    translate.pillBarRect = barRect
    translate.toggleOriginalButtonRect = toggleRect
    translate.copyButtonRect = copyRect
    translate.exitButtonRect = exitRect
    return TranslateMiniBarLayout(
      barRect: barRect,
      toggleRect: toggleRect,
      copyRect: copyRect,
      exitRect: exitRect,
      statusStr: statusStr,
      toggleStr: toggleStr,
      copyStr: copyStr,
      exitStr: exitStr
    )
  }

  private func drawTranslateMiniActionBar(in sel: NSRect) {
    let layout = computeAndSyncTranslateMiniBarLayout(in: sel)
    let barRect = layout.barRect
    let barH = barRect.height

    let barPath = NSBezierPath(roundedRect: barRect, xRadius: barH / 2, yRadius: barH / 2)
    NSColor(srgbRed: 0.086, green: 0.086, blue: 0.114, alpha: 0.92).setFill()
    barPath.fill()
    NSColor(srgbRed: 0.39, green: 0.82, blue: 1.0, alpha: 0.42).setStroke()
    barPath.lineWidth = 0.9
    barPath.stroke()

    let textMaxW = max(40, layout.toggleRect.minX - (barRect.minX + 14) - 8)
    layout.statusStr.draw(in: NSRect(
      x: barRect.minX + 14,
      y: barRect.midY - layout.statusStr.size().height / 2,
      width: textMaxW,
      height: layout.statusStr.size().height + 2
    ))

    let toggleRect = layout.toggleRect
    let togglePath = NSBezierPath(roundedRect: toggleRect, xRadius: (barH - 8) / 2, yRadius: (barH - 8) / 2)
    (translate.showOriginal
      ? NSColor(srgbRed: 0.39, green: 0.82, blue: 1.0, alpha: 0.30)
      : NSColor.white.withAlphaComponent(0.14)).setFill()
    togglePath.fill()
    layout.toggleStr.draw(at: NSPoint(x: toggleRect.midX - layout.toggleStr.size().width / 2, y: toggleRect.midY - layout.toggleStr.size().height / 2))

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
