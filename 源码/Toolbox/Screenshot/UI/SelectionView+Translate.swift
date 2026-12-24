// Copyright 2026 Toolbox. All rights reserved.
//
// SelectionView+Translate.swift
// 截图选区方案 A 升级版：原图底色融合、按行紧贴擦除、顺次贴回中文（无黑框、无割裂感）
// - 背景主色自适应：浅底配深墨字、深底配柔白字、彩色按钮配按钮原底色；复杂纹理用局部模糊融合
// - 整段语义翻译 + 按行紧贴原文位置顺次排布，保留行间空白与表格分隔线
// - 默认隐藏边框，仅悬停整段高亮提示点击复制；Space 一键切换英文原图对照

import AppKit
import CoreImage

enum SelectionTranslateMode: Equatable {
  case inactive
  case loading
  case active
}

struct TranslateLineRenderPiece {
  let cacheKey: String
  let normBox: CGRect
  let eraseRect: NSRect
  let textRect: NSRect
  let attributedText: NSAttributedString?
  let style: ScreenshotTranslateStyle
}

struct TranslateBlockRenderLayout {
  let hitRect: NSRect
  let pieces: [TranslateLineRenderPiece]
}

final class SelectionTranslateController {
  var mode: SelectionTranslateMode = .inactive
  var blocks: [ScreenshotTranslatedBlock] = []
  var showOriginal: Bool = false
  var hoveredBlockIndex: Int?
  var blockRects: [NSRect] = []
  /// 流式翻译进度（nil 表示已完成）
  var streamingProgress: (completed: Int, total: Int)?
  /// 首次冷启动预热超过 0.6s 时的友好提示文案（一次性 DispatchWorkItem，零常驻 Timer）
  var loadingMessage: String = "正在本地识别并英译中…"
  /// 渲染布局缓存（仅在 blocksVersion/sel/exactRect 变化时重算，消除悬停重绘卡顿）
  var blocksVersion: UInt64 = 0
  var cachedLayoutKey: (version: UInt64, sel: NSRect, exact: NSRect)?
  var cachedRenderLayouts: [TranslateBlockRenderLayout] = []
  /// 复杂纹理背景的局部模糊贴图缓存（仅按需为复杂行生成几十 KB 小图，exit/reset 立即全清）
  var blurredPatchCache: [String: NSImage] = [:]
  var statusToast: String?
  var toggleOriginalButtonRect: NSRect = .zero
  var copyButtonRect: NSRect = .zero
  var exitButtonRect: NSRect = .zero
  var pillBarRect: NSRect = .zero
  var requestGeneration: UInt64 = 0
  var avoidToolbarGlobalRect: NSRect?
  private var toastClearWork: DispatchWorkItem?
  private var slowLoadingHintWork: DispatchWorkItem?

  var isActiveOrLoading: Bool { mode != .inactive }

  func invalidateRenderLayoutCache() {
    cachedLayoutKey = nil
    cachedRenderLayouts.removeAll()
  }

  func cancelSlowLoadingHint() {
    slowLoadingHintWork?.cancel()
    slowLoadingHintWork = nil
  }

  func scheduleSlowLoadingHintIfNeeded(on owner: NSView) {
    cancelSlowLoadingHint()
    guard !ScreenshotOCRService.isWarmedUp || ScreenshotOCRService.isWarmingUp else {
      loadingMessage = "正在本地识别并英译中…"
      return
    }
    loadingMessage = ScreenshotOCRService.isWarmingUp
      ? "首次加载本地识别引擎（约 10–15 秒，后续秒开）…"
      : "正在本地识别并英译中…"
    if !ScreenshotOCRService.isWarmingUp {
      let work = DispatchWorkItem { [weak self, weak owner] in
        guard let self, self.mode == .loading else { return }
        self.loadingMessage = "首次加载本地识别引擎（约 10–15 秒，后续秒开）…"
        owner?.needsDisplay = true
      }
      slowLoadingHintWork = work
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
    }
  }

  func reset() {
    toastClearWork?.cancel()
    toastClearWork = nil
    cancelSlowLoadingHint()
    requestGeneration &+= 1
    mode = .inactive
    blocks = []
    showOriginal = false
    hoveredBlockIndex = nil
    blockRects = []
    streamingProgress = nil
    loadingMessage = "正在本地识别并英译中…"
    blocksVersion &+= 1
    invalidateRenderLayoutCache()
    blurredPatchCache.removeAll()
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

  private static let translateBlurContext = CIContext(options: [.useSoftwareRenderer: false])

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
    translate.scheduleSlowLoadingHintIfNeeded(on: self)
    window?.invalidateCursorRects(for: self)
    onStateChanged?()
    needsDisplay = true
    return translate.requestGeneration
  }

  /// 流式渐进应用已完成的译文块：首段到达即从 loading 切到原地中文显示，不等待全部段落完成
  func applyPartialTranslatedBlocks(
    _ blocks: [ScreenshotTranslatedBlock],
    completedCount: Int,
    totalCount: Int
  ) {
    guard translate.isActiveOrLoading, !blocks.isEmpty else { return }
    let wasLoading = (translate.mode == .loading)
    translate.cancelSlowLoadingHint()
    translate.blocks = blocks
    translate.blocksVersion &+= 1
    translate.invalidateRenderLayoutCache()
    translate.streamingProgress = (completedCount < totalCount)
      ? (completed: completedCount, total: totalCount)
      : nil
    if wasLoading {
      translate.showOriginal = false
      translate.hoveredBlockIndex = nil
      translate.blurredPatchCache.removeAll()
      translate.mode = .active
      window?.invalidateCursorRects(for: self)
      onStateChanged?()
    }
    if let sel = confirmedRect {
      syncTranslateRenderLayout(in: sel)
      _ = computeAndSyncTranslateMiniBarLayout(in: sel)
    }
    needsDisplay = true
  }

  func applyTranslatedBlocks(_ blocks: [ScreenshotTranslatedBlock]) {
    guard translate.isActiveOrLoading else { return }
    translate.cancelSlowLoadingHint()
    translate.streamingProgress = nil
    if blocks.isEmpty {
      translate.reset()
      translate.showToast("未在选区中检测到英文内容", on: self)
      window?.invalidateCursorRects(for: self)
      onStateChanged?()
      needsDisplay = true
      return
    }
    let wasLoading = (translate.mode == .loading)
    translate.blocks = blocks
    translate.blocksVersion &+= 1
    translate.invalidateRenderLayoutCache()
    if wasLoading {
      translate.showOriginal = false
      translate.hoveredBlockIndex = nil
      translate.blurredPatchCache.removeAll()
      translate.mode = .active
      window?.invalidateCursorRects(for: self)
      onStateChanged?()
    }
    if let sel = confirmedRect {
      syncTranslateRenderLayout(in: sel)
      _ = computeAndSyncTranslateMiniBarLayout(in: sel)
    }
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

  // MARK: - 原位融色与按行排版计算

  private func defaultFallbackStyle() -> ScreenshotTranslateStyle {
    ScreenshotTranslateStyle(
      background: ScreenshotTranslateRGB(r: 0.10, g: 0.10, b: 0.12),
      foreground: ScreenshotTranslateRGB(r: 0.96, g: 0.96, b: 0.98),
      isComplexBackground: false
    )
  }

  private func computeBlockRenderLayouts(in sel: NSRect) -> [TranslateBlockRenderLayout] {
    guard let exactRect = translateExactRect() else { return [] }
    if let key = translate.cachedLayoutKey,
       key.version == translate.blocksVersion,
       key.sel == sel,
       key.exact == exactRect,
       !translate.cachedRenderLayouts.isEmpty {
      return translate.cachedRenderLayouts
    }

    let layouts = translate.blocks.map { block in
      let anchors: [ScreenshotTranslateLineAnchor]
      if block.lineAnchors.isEmpty {
        anchors = [
          ScreenshotTranslateLineAnchor(
            text: block.sourceText,
            boundingBox: block.boundingBox,
            style: block.blockStyle
          )
        ]
      } else {
        anchors = block.lineAnchors
      }

      // 每行紧贴原英文矩形微扩 2pt/1.5pt 以盖住边缘抗锯齿，保留行间原图留白与表格分割线
      let rawEraseRects: [NSRect] = anchors.map { anchor in
        let r = translateViewRect(fromNorm: anchor.boundingBox, in: exactRect)
        let expanded = NSRect(
          x: r.minX - 2.0,
          y: r.minY - 1.5,
          width: r.width + 4.0,
          height: r.height + 3.0
        )
        return expanded.intersection(sel)
      }

      let minLineH = anchors.map { $0.boundingBox.height * exactRect.height }.min() ?? 14
      let idealFont = max(9.5, min(22.0, minLineH * 0.78))
      let minFont: CGFloat = 9.0

      var chosenFontSize = idealFont
      var distributedTexts: [String] = []
      var needsSingleLineExpand = false

      if anchors.count > 1 {
        let lineAvailWidths = rawEraseRects.map { max(16.0, $0.width - 4.0) }
        var candidate = idealFont
        var fitted = false
        while candidate >= minFont - 0.01 {
          let font = NSFont.systemFont(ofSize: candidate, weight: .regular)
          let measure: (String) -> CGFloat = { s in
            (s as NSString).size(withAttributes: [.font: font]).width
          }
          let parts = ScreenshotTranslatePolicy.distributeTextByLineWidths(
            block.translatedText,
            lineWidths: lineAvailWidths,
            measureWidth: measure
          )
          if let lastText = parts.last,
             lastText.isEmpty || measure(lastText) <= lineAvailWidths[lineAvailWidths.count - 1] + 2 {
            chosenFontSize = candidate
            distributedTexts = parts
            fitted = true
            break
          }
          candidate -= 0.5
        }
        if !fitted {
          chosenFontSize = minFont
          let font = NSFont.systemFont(ofSize: minFont, weight: .regular)
          distributedTexts = ScreenshotTranslatePolicy.distributeTextByLineWidths(
            block.translatedText,
            lineWidths: lineAvailWidths,
            measureWidth: { ($0 as NSString).size(withAttributes: [.font: font]).width }
          )
          needsSingleLineExpand = true
        }
      } else {
        // 单行锚点：优先缩小字号以适配原宽；若还是略宽，允许水平微扩或双行排布
        let singleRect = rawEraseRects[0]
        let availW = max(16.0, singleRect.width - 4.0)
        var candidate = idealFont
        var fitted = false
        while candidate >= minFont - 0.01 {
          let font = NSFont.systemFont(ofSize: candidate, weight: .regular)
          let w = (block.translatedText as NSString).size(withAttributes: [.font: font]).width
          if w <= availW + 2 {
            chosenFontSize = candidate
            fitted = true
            break
          }
          candidate -= 0.5
        }
        if !fitted {
          chosenFontSize = minFont
          needsSingleLineExpand = true
        }
        distributedTexts = [block.translatedText]
      }

      var pieces: [TranslateLineRenderPiece] = []
      var unionRect = NSRect.null

      for idx in anchors.indices {
        let anchor = anchors[idx]
        let style = anchor.style ?? block.blockStyle ?? defaultFallbackStyle()
        let pieceText = distributedTexts.indices.contains(idx) ? distributedTexts[idx] : ""
        var eraseRect = rawEraseRects[idx]

        let font = NSFont.systemFont(ofSize: chosenFontSize, weight: .regular)
        let fgColor = NSColor(
          srgbRed: style.foreground.r,
          green: style.foreground.g,
          blue: style.foreground.b,
          alpha: 1.0
        )

        var attrText: NSAttributedString?
        var textRect = NSRect.zero

        if !pieceText.isEmpty {
          let para = NSMutableParagraphStyle()
          para.lineBreakMode = .byWordWrapping
          para.lineSpacing = 1.0
          let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: fgColor,
            .paragraphStyle: para,
          ]
          let attr = NSAttributedString(string: pieceText, attributes: attrs)
          let singleLineSize = attr.size()

          // 若单行或最后一行确实比原宽度长且需要微扩，优先在选区内向右适度放宽（绝不截断文字）
          let isLastPiece = (idx == anchors.count - 1)
          if isLastPiece && needsSingleLineExpand && singleLineSize.width + 6 > eraseRect.width {
            let maxExpandW = min(sel.width - 6, max(eraseRect.width * 1.85, singleLineSize.width + 8))
            let newX = max(sel.minX + 2, min(eraseRect.minX, sel.maxX - maxExpandW - 2))
            let measured = attr.boundingRect(
              with: NSSize(width: max(20, maxExpandW - 4), height: .greatestFiniteMagnitude),
              options: [.usesLineFragmentOrigin, .usesFontLeading]
            )
            let neededH = max(eraseRect.height, ceil(measured.height) + 4)
            let clampedH = min(sel.height - 4, neededH)
            let newY = max(sel.minY + 2, min(eraseRect.maxY - clampedH, sel.maxY - clampedH - 2))
            eraseRect = NSRect(x: newX, y: newY, width: maxExpandW, height: clampedH)
          }

          let innerW = max(14, eraseRect.width - 4)
          let measured = attr.boundingRect(
            with: NSSize(width: innerW, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
          )
          let textH = min(eraseRect.height - 2, ceil(measured.height) + 1)
          let textY = eraseRect.midY - textH / 2
          textRect = NSRect(
            x: eraseRect.minX + 2,
            y: max(eraseRect.minY + 1, textY),
            width: innerW,
            height: max(10, textH)
          )
          attrText = attr
        }

        if !eraseRect.isEmpty {
          unionRect = unionRect.union(eraseRect)
        }
        pieces.append(TranslateLineRenderPiece(
          cacheKey: "\(block.id)-\(idx)",
          normBox: anchor.boundingBox,
          eraseRect: eraseRect,
          textRect: textRect,
          attributedText: attrText,
          style: style
        ))
      }

      if unionRect.isNull {
        unionRect = translateViewRect(fromNorm: block.boundingBox, in: exactRect).intersection(sel)
      }
      return TranslateBlockRenderLayout(hitRect: unionRect, pieces: pieces)
    }

    translate.cachedLayoutKey = (version: translate.blocksVersion, sel: sel, exact: exactRect)
    translate.cachedRenderLayouts = layouts
    return layouts
  }

  private func syncTranslateRenderLayout(in sel: NSRect) {
    translate.blockRects = computeBlockRenderLayouts(in: sel).map(\.hitRect)
  }

  /// 针对复杂纹理背景（如渐变/写真上文字），裁剪选区对应小矩形做轻量高斯模糊贴图并缓存
  private func blurredPatchImage(for piece: TranslateLineRenderPiece, sel: NSRect) -> NSImage? {
    if let cached = translate.blurredPatchCache[piece.cacheKey] {
      return cached
    }
    guard let crop = cropImage(for: sel), piece.eraseRect.width >= 4, piece.eraseRect.height >= 4 else {
      return nil
    }
    let W = CGFloat(crop.width)
    let H = CGFloat(crop.height)
    // 像素坐标系：左上角原点
    let pxX = max(0, min(W - 2, (piece.normBox.minX * W).rounded(.down) - 4))
    let pxY = max(0, min(H - 2, ((1.0 - piece.normBox.maxY) * H).rounded(.down) - 4))
    let pxMaxX = max(pxX + 2, min(W, (piece.normBox.maxX * W).rounded(.up) + 4))
    let pxMaxY = max(pxY + 2, min(H, ((1.0 - piece.normBox.minY) * H).rounded(.up) + 4))
    let cropRect = CGRect(x: pxX, y: pxY, width: pxMaxX - pxX, height: pxMaxY - pxY)
    guard let subCG = crop.cropping(to: cropRect) else { return nil }

    let ciInput = CIImage(cgImage: subCG).clampedToExtent()
    guard let blur = CIFilter(name: "CIGaussianBlur") else { return nil }
    blur.setValue(ciInput, forKey: kCIInputImageKey)
    blur.setValue(7.0, forKey: kCIInputRadiusKey)
    guard let outCI = blur.outputImage?.cropped(to: CGRect(origin: .zero, size: cropRect.size)),
          let blurredCG = Self.translateBlurContext.createCGImage(outCI, from: CGRect(origin: .zero, size: cropRect.size)) else {
      return nil
    }
    let nsImg = NSImage(cgImage: blurredCG, size: piece.eraseRect.size)
    translate.blurredPatchCache[piece.cacheKey] = nsImg
    return nsImg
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

  // MARK: - 原位视觉绘制（原图融色原地替换）

  func drawTranslateOverlay(in sel: NSRect) {
    if let toast = translate.statusToast, translate.mode == .inactive {
      drawTranslateCenterPill(text: toast, accent: false, around: sel)
      return
    }
    guard translate.isActiveOrLoading else { return }

    if translate.mode == .loading {
      drawTranslateCenterPill(text: translate.loadingMessage, accent: true, around: sel)
      return
    }

    let layouts = computeBlockRenderLayouts(in: sel)
    translate.blockRects = layouts.map(\.hitRect)

    if translate.showOriginal {
      // 原图对照态：完全透出原英文，仅绘制极轻边框便于点选复制
      for (idx, layout) in layouts.enumerated() {
        let hovered = (idx == translate.hoveredBlockIndex)
        let path = NSBezierPath(roundedRect: layout.hitRect, xRadius: 4, yRadius: 4)
        NSColor(srgbRed: 0.39, green: 0.82, blue: 1.0, alpha: hovered ? 0.22 : 0.07).setFill()
        path.fill()
        NSColor(srgbRed: 0.39, green: 0.82, blue: 1.0, alpha: hovered ? 0.85 : 0.34).setStroke()
        path.lineWidth = hovered ? 1.2 : 0.75
        path.stroke()
      }
    } else {
      // 无框融色原地替换态：先绘所有普通段，再绘悬停段（悬停才显示淡高亮轮廓提示点击复制）
      for (idx, layout) in layouts.enumerated() where idx != translate.hoveredBlockIndex {
        drawTranslatedBlockInPlace(layout, hovered: false, in: sel)
      }
      if let hovered = translate.hoveredBlockIndex, layouts.indices.contains(hovered) {
        drawTranslatedBlockInPlace(layouts[hovered], hovered: true, in: sel)
      }
    }

    drawTranslateMiniActionBar(in: sel)
  }

  private func drawTranslatedBlockInPlace(_ layout: TranslateBlockRenderLayout, hovered: Bool, in sel: NSRect) {
    for piece in layout.pieces {
      guard !piece.eraseRect.isEmpty else { continue }
      let patchPath = NSBezierPath(roundedRect: piece.eraseRect, xRadius: 2.5, yRadius: 2.5)
      if piece.style.isComplexBackground, let blurred = blurredPatchImage(for: piece, sel: sel) {
        NSGraphicsContext.saveGraphicsState()
        patchPath.addClip()
        blurred.draw(in: piece.eraseRect, from: .zero, operation: .sourceOver, fraction: 1.0)
        NSColor(
          srgbRed: piece.style.background.r,
          green: piece.style.background.g,
          blue: piece.style.background.b,
          alpha: 0.42
        ).setFill()
        patchPath.fill()
        NSGraphicsContext.restoreGraphicsState()
      } else {
        NSColor(
          srgbRed: piece.style.background.r,
          green: piece.style.background.g,
          blue: piece.style.background.b,
          alpha: 0.99
        ).setFill()
        patchPath.fill()
      }

      if let attr = piece.attributedText {
        attr.draw(with: piece.textRect, options: [.usesLineFragmentOrigin, .usesFontLeading])
      }
    }

    // 平时完全无边框融入原图；仅鼠标悬停准备点击复制时才显现淡淡提示外框
    if hovered {
      let highlightRect = layout.hitRect.insetBy(dx: -1.5, dy: -1.5)
      let border = NSBezierPath(roundedRect: highlightRect, xRadius: 4, yRadius: 4)
      NSColor(srgbRed: 0.39, green: 0.82, blue: 1.0, alpha: 0.85).setStroke()
      border.lineWidth = 1.2
      border.stroke()
    }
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
    } else if let progress = translate.streamingProgress {
      rawStatusText = "正在翻译 \(progress.completed)/\(progress.total)…"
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
