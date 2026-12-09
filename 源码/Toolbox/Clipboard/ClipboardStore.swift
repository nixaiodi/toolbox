// Copyright 2026 Toolbox. All rights reserved.
//
// ClipboardStore.swift
// 晾衣绳剪贴板存储与写回引擎（文件载体 + 轻量 JSON 索引）
//
// 隐私与安全：
// - 独立目录 <root>/ClipboardLine（0o700），单文件 0o600，绝不触碰历史遗留库。
// - 写回剪贴板一律附带 ClipboardFilterPolicy.selfCopyTypeIdentifier 防止循环收录。

import AppKit
import CryptoKit
import Foundation

enum ClipboardItemKind: String, Codable {
  case text
  case link
  case image
}

struct ClipboardItem: Identifiable, Codable, Equatable {
  let id: UUID
  let kind: ClipboardItemKind
  var createdAt: Date
  let fileName: String
  var rtfFileName: String?
  var previewTitle: String
  var previewBody: String
  var isCode: Bool
  var isMarkdown: Bool
  var isPinned: Bool
  var pixelWidth: Int?
  var pixelHeight: Int?
  var contentHash: String
  /// 每张卡片挂上绳索的微小自然倾斜角
  var tiltDegrees: Double

  var linkURL: URL? {
    guard kind == .link else { return nil }
    return ClipboardFilterPolicy.extractWebURL(previewBody)
  }

  var linkPath: String {
    guard let url = linkURL else { return "" }
    let path = url.path
    return (path.isEmpty || path == "/") ? "" : path
  }

  private static let relativeFormatter: DateFormatter = {
    let f = DateFormatter()
    f.locale = Locale(identifier: "zh_Hans")
    f.dateStyle = .short
    f.timeStyle = .short
    f.doesRelativeDateFormatting = true
    return f
  }()

  var relativeTimeText: String {
    Self.relativeFormatter.string(from: createdAt)
  }
}

/// 晾衣绳存储管理器（主线程访问）
final class ClipboardStore: ObservableObject {

  @Published private(set) var items: [ClipboardItem] = []

  /// 内存缩略图缓存（仅缓存列表尺寸 480px，面板隐藏时释放）
  private var thumbCache: [UUID: NSImage] = [:]
  private var saveIndexWork: DispatchWorkItem?
  /// 串行索引落盘队列，消除防抖写与同步 flush 交叉覆盖竞态
  private let ioQueue = DispatchQueue(label: "com.toolbox.clipboard.io", qos: .utility)

  /// 条目被移除时的回调（联动关闭已打开的桌面悬浮参考窗）
  var onItemsRemoved: (([UUID]) -> Void)?

  /// 单步撤销记录（支持 ⌘Z 恢复刚删除的少批量卡片）
  private struct DeletedSnapshot {
    let item: ClipboardItem
    let rawData: Data
    let rtfData: Data?
  }
  private var undoBatch: [DeletedSnapshot] = []

  private var rootDir: URL { ToolboxStorage.clipboardDirectory }
  private var indexFile: URL { rootDir.appendingPathComponent("index.json") }

  var maxItems: Int = 50 {
    didSet {
      if maxItems != oldValue {
        enforceCapacityLimit()
      }
    }
  }

  init(maxItems: Int = 50) {
    self.maxItems = max(1, maxItems)
    loadIndex()
  }

  func fileURL(for item: ClipboardItem) -> URL {
    let safeName = URL(fileURLWithPath: item.fileName).lastPathComponent
    return rootDir.appendingPathComponent(safeName)
  }

  // MARK: - 收录新条目

  /// 新增文本或链接条目
  @discardableResult
  func addTextOrLink(_ rawText: String, rtfData: Data?, isLink: Bool) -> ClipboardItem? {
    let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }

    let canonical = isLink ? trimmed : rawText
    let hash = sha256Hex(Data(canonical.utf8))
    if promoteDuplicateIfExists(hash: hash) {
      return items.last(where: { $0.contentHash == hash })
    }

    let id = UUID()
    let ext = isLink ? "url.txt" : "txt"
    let fileName = "\(id.uuidString).\(ext)"
    var rtfName: String? = nil

    ToolboxStorage.ensureProtectedDirectory(rootDir)
    let fileURL = rootDir.appendingPathComponent(fileName)
    do {
      try Data(canonical.utf8).write(to: fileURL, options: .atomic)
      ToolboxStorage.protectPrivate(fileURL)

      if let rtfData {
        let rName = "\(id.uuidString).rtf"
        let rURL = rootDir.appendingPathComponent(rName)
        do {
          try rtfData.write(to: rURL, options: .atomic)
          ToolboxStorage.protectPrivate(rURL)
          rtfName = rName
        } catch {
          try? FileManager.default.removeItem(at: fileURL)
          throw error
        }
      }
    } catch {
      Logger.warning("保存剪贴板文本失败: \(error.localizedDescription)", module: "Clipboard")
      return nil
    }

    let snippet = String(canonical.prefix(4000))
    let (title, body, isCode, isMarkdown) = parseTextPresentation(snippet: snippet, isLink: isLink)

    let item = ClipboardItem(
      id: id,
      kind: isLink ? .link : .text,
      createdAt: Date(),
      fileName: fileName,
      rtfFileName: rtfName,
      previewTitle: title,
      previewBody: body,
      isCode: isCode,
      isMarkdown: isMarkdown,
      isPinned: false,
      pixelWidth: nil,
      pixelHeight: nil,
      contentHash: hash,
      tiltDegrees: Double.random(in: -2.4...2.4)
    )
    appendAndEnforceLimit(item)
    return item
  }

  /// 新增图片条目（PNG 二进制）
  @discardableResult
  func addImage(pngData: Data, pixelWidth: Int, pixelHeight: Int) -> ClipboardItem? {
    let hash = sha256Hex(pngData)
    if promoteDuplicateIfExists(hash: hash) {
      return items.last(where: { $0.contentHash == hash })
    }

    let id = UUID()
    let fileName = "\(id.uuidString).png"
    ToolboxStorage.ensureProtectedDirectory(rootDir)
    let fileURL = rootDir.appendingPathComponent(fileName)
    do {
      try pngData.write(to: fileURL, options: .atomic)
      ToolboxStorage.protectPrivate(fileURL)
    } catch {
      Logger.warning("保存剪贴板图片失败: \(error.localizedDescription)", module: "Clipboard")
      return nil
    }

    let item = ClipboardItem(
      id: id,
      kind: .image,
      createdAt: Date(),
      fileName: fileName,
      rtfFileName: nil,
      previewTitle: "图片 \(pixelWidth)×\(pixelHeight)",
      previewBody: "",
      isCode: false,
      isMarkdown: false,
      isPinned: false,
      pixelWidth: pixelWidth,
      pixelHeight: pixelHeight,
      contentHash: hash,
      tiltDegrees: Double.random(in: -2.4...2.4)
    )
    appendAndEnforceLimit(item)
    return item
  }

  // MARK: - Pin / 删除 / 撤销 / 清空

  func togglePin(_ id: UUID) {
    guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
    items[idx].isPinned.toggle()
    reorderAndPrune()
    scheduleSaveIndex()
  }

  func remove(_ ids: [UUID], recordUndo: Bool = true) {
    let idSet = Set(ids)
    let targets = items.filter { idSet.contains($0.id) }
    guard !targets.isEmpty else { return }

    // 仅小批量交互删卡时构建内存撤销快照；批量/清空场景直接释放避免读取多张大图 OOM 与敏感数据驻留
    if recordUndo && targets.count <= 20 {
      var batch: [DeletedSnapshot] = []
      for item in targets {
        let url = fileURL(for: item)
        let raw = (try? Data(contentsOf: url)) ?? Data()
        let rtfData = item.rtfFileName.flatMap {
          try? Data(contentsOf: rootDir.appendingPathComponent(URL(fileURLWithPath: $0).lastPathComponent))
        }
        batch.append(DeletedSnapshot(item: item, rawData: raw, rtfData: rtfData))
        deleteBackingFiles(for: item)
        thumbCache.removeValue(forKey: item.id)
      }
      undoBatch = batch
    } else {
      for item in targets {
        deleteBackingFiles(for: item)
        thumbCache.removeValue(forKey: item.id)
      }
      undoBatch.removeAll()
    }
    items.removeAll { idSet.contains($0.id) }
    onItemsRemoved?(targets.map(\.id))
    scheduleSaveIndex()
  }

  @discardableResult
  func undoLastDelete() -> Bool {
    guard !undoBatch.isEmpty else { return false }
    let snapshots = undoBatch
    undoBatch = []
    ToolboxStorage.ensureProtectedDirectory(rootDir)
    for snap in snapshots {
      let url = fileURL(for: snap.item)
      try? snap.rawData.write(to: url, options: .atomic)
      ToolboxStorage.protectPrivate(url)
      if let rtfName = snap.item.rtfFileName, let rtfData = snap.rtfData {
        let rtfURL = rootDir.appendingPathComponent(rtfName)
        try? rtfData.write(to: rtfURL, options: .atomic)
        ToolboxStorage.protectPrivate(rtfURL)
      }
      if !items.contains(where: { $0.id == snap.item.id }) {
        items.append(snap.item)
      }
    }
    reorderAndPrune()
    scheduleSaveIndex()
    return true
  }

  var canUndoDelete: Bool { !undoBatch.isEmpty }

  func clearAll(keepPinned: Bool = false) {
    let targets = keepPinned ? items.filter { !$0.isPinned } : items
    remove(targets.map(\.id), recordUndo: keepPinned && targets.count <= 20)
  }

  /// 按定时清理周期移除过期记录（按规则连同已 Pin 卡片一起清理）
  @discardableResult
  func pruneExpired(period: RetentionCleanupPeriod, now: Date = Date()) -> Int {
    guard period != .never else { return 0 }
    let entries = items.map { RetentionCleanupEntry(id: $0.id, timestamp: $0.createdAt) }
    let expiredIDs = RetentionCleanupPolicy.expiredIDs(entries: entries, period: period, now: now)
    guard !expiredIDs.isEmpty else { return 0 }
    remove(expiredIDs, recordUndo: false)
    Logger.info("剪贴板定时清理：已移除 \(expiredIDs.count) 条过期记录（策略：\(period.displayName)）", module: "Clipboard")
    return expiredIDs.count
  }

  // MARK: - 写回系统剪贴板

  func writeToPasteboard(_ itemIDs: [UUID], pasteboard: NSPasteboard = .general) -> Bool {
    let selected = items.filter { itemIDs.contains($0.id) }
    guard !selected.isEmpty else { return false }

    // 多个文本合并写回，便于直接粘贴
    if selected.count > 1, selected.allSatisfy({ $0.kind != .image }) {
      let texts: [String] = selected.compactMap { item in
        let url = fileURL(for: item)
        return (try? String(contentsOf: url, encoding: .utf8)) ?? item.previewBody
      }
      let entry = NSPasteboardItem()
      entry.setString(texts.joined(separator: "\n\n"), forType: .string)
      entry.setData(Data(), forType: NSPasteboard.PasteboardType(ClipboardFilterPolicy.selfCopyTypeIdentifier))
      pasteboard.clearContents()
      pasteboard.writeObjects([entry])
      return true
    }

    let entries: [NSPasteboardItem] = selected.compactMap { item in
      let entry = NSPasteboardItem()
      let url = fileURL(for: item)
      switch item.kind {
      case .text, .link:
        if let rtfName = item.rtfFileName,
           let rtfData = try? Data(contentsOf: rootDir.appendingPathComponent(rtfName)) {
          entry.setData(rtfData, forType: .rtf)
        }
        if let fullText = try? String(contentsOf: url, encoding: .utf8) {
          entry.setString(fullText, forType: .string)
        } else {
          entry.setString(item.previewBody, forType: .string)
        }
        entry.setData(Data(), forType: NSPasteboard.PasteboardType(ClipboardFilterPolicy.selfCopyTypeIdentifier))
        return entry
      case .image:
        if let png = try? Data(contentsOf: url) {
          entry.setData(png, forType: .png)
        }
        entry.setData(Data(), forType: NSPasteboard.PasteboardType(ClipboardFilterPolicy.selfCopyTypeIdentifier))
        return entry
      }
    }

    guard !entries.isEmpty else { return false }
    pasteboard.clearContents()
    pasteboard.writeObjects(entries)
    return true
  }

  /// 释放内存图片缓存（收起晾衣绳时调用，控制内存驻留）
  func releaseImageCache() {
    thumbCache.removeAll()
  }

  /// 加载卡片展示缩略图（列表缓存仅保留 <=480px，高清悬浮请求直解不串用低清缓存）
  func thumbnail(for item: ClipboardItem, maxPixelDimension: CGFloat = 480) -> NSImage? {
    let isListThumb = maxPixelDimension <= 480
    if isListThumb, let cached = thumbCache[item.id] { return cached }
    guard item.kind == .image else { return nil }
    let url = fileURL(for: item)
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
    let opts: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: Int(maxPixelDimension),
    ]
    guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, opts as CFDictionary) else {
      return isListThumb ? nil : NSImage(contentsOf: url)
    }
    let image = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    if isListThumb {
      thumbCache[item.id] = image
    }
    return image
  }

  func fullText(for item: ClipboardItem) -> String {
    let url = fileURL(for: item)
    return (try? String(contentsOf: url, encoding: .utf8)) ?? item.previewBody
  }

  func matchesQuery(_ item: ClipboardItem, query: String) -> Bool {
    let words = query.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
      .split(whereSeparator: \.isWhitespace)
      .map(String.init)
    guard !words.isEmpty else { return true }
    let haystack = [item.previewTitle, item.previewBody, item.fileName]
      .joined(separator: "\n")
      .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    return words.allSatisfy { haystack.contains($0) }
  }

  // MARK: - Private Helpers

  private func promoteDuplicateIfExists(hash: String) -> Bool {
    guard let idx = items.firstIndex(where: { $0.contentHash == hash }) else { return false }
    items[idx].createdAt = Date()
    if !items[idx].isPinned {
      let moved = items.remove(at: idx)
      items.append(moved)
    }
    scheduleSaveIndex()
    return true
  }

  private func appendAndEnforceLimit(_ item: ClipboardItem) {
    items.append(item)
    reorderAndPrune()
    scheduleSaveIndex()
  }

  private func enforceCapacityLimit() {
    reorderAndPrune()
    scheduleSaveIndex()
  }

  private func reorderAndPrune() {
    let slots = items.map { ClotheslineSlotItem(id: $0.id, isPinned: $0.isPinned, createdAt: $0.createdAt) }
    let result = ClotheslineLayoutPolicy.normalizeAndPrune(items: slots, maxItems: maxItems)
    let byID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
    items = result.kept.compactMap { byID[$0.id] }
    for evictedID in result.evictedIDs {
      if let item = byID[evictedID] {
        deleteBackingFiles(for: item)
      }
      thumbCache.removeValue(forKey: evictedID)
    }
    if !result.evictedIDs.isEmpty {
      onItemsRemoved?(result.evictedIDs)
    }
  }

  private func deleteBackingFiles(for item: ClipboardItem) {
    try? FileManager.default.removeItem(at: fileURL(for: item))
    if let rtfName = item.rtfFileName {
      let safeRTF = URL(fileURLWithPath: rtfName).lastPathComponent
      try? FileManager.default.removeItem(at: rootDir.appendingPathComponent(safeRTF))
    }
  }

  private func parseTextPresentation(snippet: String, isLink: Bool) -> (title: String, body: String, isCode: Bool, isMarkdown: Bool) {
    let trimmed = snippet.trimmingCharacters(in: .whitespacesAndNewlines)
    if isLink, let url = ClipboardFilterPolicy.extractWebURL(trimmed), let host = url.host {
      let site = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
      return (site, trimmed, false, false)
    }
    if ClipboardFilterPolicy.looksLikeCode(trimmed) {
      return ("", trimmed, true, false)
    }
    let isMarkdown = ClipboardFilterPolicy.looksLikeMarkdown(trimmed)
    let lines = trimmed.components(separatedBy: .newlines)
    let first = lines.first?.trimmingCharacters(in: .whitespaces) ?? ""
    let rest = lines.dropFirst().joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    if first.count > 56 || first.isEmpty {
      return ("", trimmed, false, isMarkdown)
    }
    return (first, rest, false, isMarkdown)
  }

  private func sha256Hex(_ data: Data) -> String {
    let digest = SHA256.hash(data: data)
    return digest.map { String(format: "%02x", $0) }.joined()
  }

  private func loadIndex() {
    guard let data = try? Data(contentsOf: indexFile),
          let decoded = try? JSONDecoder().decode([ClipboardItem].self, from: data) else {
      items = []
      return
    }
    // 校验底层文件是否仍在，缺失文件自动剔除
    let fm = FileManager.default
    items = decoded.filter { fm.fileExists(atPath: fileURL(for: $0).path) }
    reorderAndPrune()
  }

  private func scheduleSaveIndex() {
    saveIndexWork?.cancel()
    let snapshot = items
    let dir = rootDir
    let dest = indexFile
    let work = DispatchWorkItem {
      Self.persistIndex(snapshot: snapshot, dir: dir, dest: dest)
    }
    saveIndexWork = work
    ioQueue.asyncAfter(deadline: .now() + 0.35, execute: work)
  }

  /// 同步落盘（退出/休眠前调用，在串行 ioQueue 上排空并写最新快照）
  func flushSync() {
    saveIndexWork?.cancel()
    saveIndexWork = nil
    let snapshot = items
    let dir = rootDir
    let dest = indexFile
    ioQueue.sync {
      Self.persistIndex(snapshot: snapshot, dir: dir, dest: dest)
    }
  }

  private static func persistIndex(snapshot: [ClipboardItem], dir: URL, dest: URL) {
    guard let data = try? JSONEncoder().encode(snapshot) else { return }
    ToolboxStorage.ensureProtectedDirectory(dir)
    try? data.write(to: dest, options: .atomic)
    ToolboxStorage.protectPrivate(dest)
  }
}
