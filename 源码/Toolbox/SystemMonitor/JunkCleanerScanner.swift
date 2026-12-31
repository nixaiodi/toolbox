// Copyright 2026 Toolbox. All rights reserved.
//
// JunkCleanerScanner.swift
// 垃圾清理与废纸篓按需扫描引擎（纯公开 API、零新增权限、支持取消、关闭即释放）

import AppKit
import Foundation

/// 单条可清理项目
struct JunkItem: Identifiable, Equatable {
  let id: String // full path
  let path: String
  let displayName: String
  let category: JunkCategory
  let sizeBytes: UInt64
  let fileCount: Int
  let isDirectory: Bool
  let isRunningApp: Bool
  var isSelected: Bool
}

/// 扫描结果快照
struct JunkScanResult {
  let items: [JunkItem]
  let skippedRestrictedCount: Int
  let trashAccessDenied: Bool
  let wasCancelled: Bool
  let elapsedSeconds: Double
}

/// 清理执行结果
struct JunkCleanResult {
  let removedPaths: [String]
  let failedItems: [(path: String, reason: String)]
  let freedBytes: UInt64
  let movedToTrashCount: Int
  let permanentlyDeletedCount: Int
}

/// 按需垃圾扫描器（非单例，窗口关闭即销毁）
final class JunkCleanerScanner: @unchecked Sendable {

  private let lock = NSLock()
  private var cancelled = false

  func cancel() {
    lock.lock()
    cancelled = true
    lock.unlock()
  }

  private var isCancelled: Bool {
    lock.lock()
    let flag = cancelled
    lock.unlock()
    return flag
  }

  /// 执行全量按需扫描（应在后台队列调用）
  func scan(progress: @escaping (String) -> Void) -> JunkScanResult {
    let startTime = CFAbsoluteTimeGetCurrent()
    let fm = FileManager.default
    let home = (fm.homeDirectoryForCurrentUser.path as NSString).standardizingPath

    // 采集运行中的应用，避免默认勾选正在使用中的软件缓存
    let runningSnapshot = Self.collectRunningAppSnapshot()
    let runningBundleIDs = runningSnapshot.bundleIDs
    let runningAppNames = runningSnapshot.names

    var results: [JunkItem] = []
    var skippedRestricted = 0
    var trashAccessDenied = false

    // 1. ~/Library/Caches（更新残留 / 普通应用缓存 / 部分开发缓存）
    let cachesRoot = home + "/Library/Caches"
    if !isCancelled {
      DispatchQueue.main.async { progress("正在扫描应用缓存与更新残留…") }
      if let entries = try? fm.contentsOfDirectory(atPath: cachesRoot) {
        for name in entries {
          if isCancelled { break }
          guard let category = JunkCleanerPolicy.classifyLibraryCacheEntry(name: name) else { continue }
          let fullPath = cachesRoot + "/" + name
          guard JunkCleanerPolicy.isSafeDeletionPath(fullPath, homeDirectory: home) else { continue }
          guard !Self.isSymbolicLink(atPath: fullPath) else { continue }

          let measured = measurePhysicalSize(at: fullPath, skippedCounter: &skippedRestricted)
          guard measured.bytes > 0 else { continue }

          let isRunning = (category == .appCache || category == .updater)
            && JunkCleanerPolicy.isEntryMatchingRunningApp(
              entryName: name,
              runningBundleIDs: runningBundleIDs,
              runningAppNames: runningAppNames
            )
          results.append(
            JunkItem(
              id: fullPath,
              path: fullPath,
              displayName: name,
              category: category,
              sizeBytes: measured.bytes,
              fileCount: measured.fileCount,
              isDirectory: measured.isDirectory,
              isRunningApp: isRunning,
              isSelected: JunkCleanerPolicy.shouldDefaultSelect(category: category, isRunning: isRunning)
            )
          )
        }
      } else {
        skippedRestricted += 1
      }
    }

    // 2. ~/Library/Logs（超过 7 天的旧日志）
    let logsRoot = home + "/Library/Logs"
    if !isCancelled {
      DispatchQueue.main.async { progress("正在扫描 7 天以上旧日志…") }
      if let entries = try? fm.contentsOfDirectory(atPath: logsRoot) {
        let now = Date()
        for name in entries {
          if isCancelled { break }
          guard !JunkCleanerPolicy.isProtectedEntryName(name) else { continue }
          let fullPath = logsRoot + "/" + name
          guard JunkCleanerPolicy.isSafeDeletionPath(fullPath, homeDirectory: home) else { continue }
          guard !Self.isSymbolicLink(atPath: fullPath) else { continue }

          let attrs = try? fm.attributesOfItem(atPath: fullPath)
          let modDate = attrs?[.modificationDate] as? Date
          guard JunkCleanerPolicy.isOldLog(modificationDate: modDate, now: now, minAgeDays: 7.0) else {
            continue
          }
          let measured = measurePhysicalSize(at: fullPath, skippedCounter: &skippedRestricted)
          guard measured.bytes > 0 else { continue }

          results.append(
            JunkItem(
              id: fullPath,
              path: fullPath,
              displayName: name,
              category: .logs,
              sizeBytes: measured.bytes,
              fileCount: measured.fileCount,
              isDirectory: measured.isDirectory,
              isRunningApp: false,
              isSelected: JunkCleanerPolicy.shouldDefaultSelect(category: .logs, isRunning: false)
            )
          )
        }
      } else {
        skippedRestricted += 1
      }
    }

    // 3. 常见独立开发者缓存根目录（默认不勾）
    let fixedDevRoots: [(path: String, label: String)] = [
      (home + "/.cache", "通用开发缓存 (~/.cache)"),
      (home + "/.npm", "npm 下载缓存 (~/.npm)"),
      (home + "/Library/Developer/Xcode/DerivedData", "Xcode 编译缓存 (DerivedData)"),
      (home + "/Library/Developer/CoreSimulator/Caches", "Simulator 模拟器缓存"),
    ]
    if !isCancelled {
      DispatchQueue.main.async { progress("正在扫描开发者缓存…") }
      for target in fixedDevRoots {
        if isCancelled { break }
        guard fm.fileExists(atPath: target.path),
              !Self.isSymbolicLink(atPath: target.path),
              JunkCleanerPolicy.isSafeDeletionPath(target.path, homeDirectory: home) else {
          continue
        }
        let measured = measurePhysicalSize(at: target.path, skippedCounter: &skippedRestricted)
        guard measured.bytes > 0 else { continue }
        results.append(
          JunkItem(
            id: target.path,
            path: target.path,
            displayName: target.label,
            category: .devCache,
            sizeBytes: measured.bytes,
            fileCount: measured.fileCount,
            isDirectory: measured.isDirectory,
            isRunningApp: false,
            isSelected: false
          )
        )
      }
    }

    // 4. ~/.Trash 废纸篓（默认不勾；若未授权 FDA 导致 257，明确反馈而非静默忽略）
    let trashRoot = home + "/.Trash"
    if !isCancelled {
      DispatchQueue.main.async { progress("正在扫描废纸篓…") }
      do {
        let entries = try fm.contentsOfDirectory(atPath: trashRoot)
        for name in entries {
          if isCancelled { break }
          if name == ".DS_Store" { continue }
          let fullPath = trashRoot + "/" + name
          guard JunkCleanerPolicy.isSafeDeletionPath(fullPath, homeDirectory: home) else { continue }
          let measured = measurePhysicalSize(at: fullPath, skippedCounter: &skippedRestricted)
          // 废纸篓里即使 0B 空文件也列出来方便彻底清空
          results.append(
            JunkItem(
              id: fullPath,
              path: fullPath,
              displayName: name,
              category: .trash,
              sizeBytes: measured.bytes,
              fileCount: max(1, measured.fileCount),
              isDirectory: measured.isDirectory,
              isRunningApp: false,
              isSelected: false
            )
          )
        }
      } catch let error as NSError {
        if error.domain == NSCocoaErrorDomain && (error.code == NSFileReadNoPermissionError || error.code == 257) {
          trashAccessDenied = true
        } else if fm.fileExists(atPath: trashRoot) {
          skippedRestricted += 1
        }
      }
    }

    // 同分类内按体积降序排列
    results.sort { lhs, rhs in
      if lhs.sizeBytes != rhs.sizeBytes {
        return lhs.sizeBytes > rhs.sizeBytes
      }
      return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
    }

    return JunkScanResult(
      items: results,
      skippedRestrictedCount: skippedRestricted,
      trashAccessDenied: trashAccessDenied,
      wasCancelled: isCancelled,
      elapsedSeconds: max(0, CFAbsoluteTimeGetCurrent() - startTime)
    )
  }

  /// 执行清理：废纸篓项只能永久删除；其他项按 permanent 参数决定移入废纸篓或永久删除
  static func clean(items: [JunkItem], permanent: Bool) -> JunkCleanResult {
    let fm = FileManager.default
    let home = (fm.homeDirectoryForCurrentUser.path as NSString).standardizingPath

    var removedPaths: [String] = []
    var failedItems: [(path: String, reason: String)] = []
    var freedBytes: UInt64 = 0
    var movedToTrashCount = 0
    var permanentlyDeletedCount = 0

    for item in items {
      guard JunkCleanerPolicy.isSafeDeletionPath(item.path, homeDirectory: home) else {
        failedItems.append((item.path, "命中安全保护规则，已跳过"))
        continue
      }
      guard fm.fileExists(atPath: item.path) else {
        removedPaths.append(item.path)
        continue
      }
      let url = URL(fileURLWithPath: item.path)
      do {
        if item.category == .trash || permanent {
          try fm.removeItem(at: url)
          permanentlyDeletedCount += 1
        } else {
          try fm.trashItem(at: url, resultingItemURL: nil)
          movedToTrashCount += 1
        }
        removedPaths.append(item.path)
        freedBytes = freedBytes &+ item.sizeBytes
      } catch {
        failedItems.append((item.path, error.localizedDescription))
      }
    }

    return JunkCleanResult(
      removedPaths: removedPaths,
      failedItems: failedItems,
      freedBytes: freedBytes,
      movedToTrashCount: movedToTrashCount,
      permanentlyDeletedCount: permanentlyDeletedCount
    )
  }

  /// 通过 AppleScript 请求访达原生清空废纸篓（必须在主线程执行以安全弹出授权框）
  static func emptyTrashViaFinder() -> (ok: Bool, errorMessage: String?) {
    let run: () -> (ok: Bool, errorMessage: String?) = {
      let scriptSource = "tell application \"Finder\" to empty trash"
      guard let script = NSAppleScript(source: scriptSource) else {
        return (false, "无法调用访达清空废纸篓")
      }
      var errorDict: NSDictionary?
      script.executeAndReturnError(&errorDict)
      if let err = errorDict {
        let msg = (err[NSAppleScript.errorMessage] as? String) ?? "清空废纸篓失败或被取消"
        return (false, msg)
      }
      return (true, nil)
    }
    if Thread.isMainThread {
      return run()
    }
    return DispatchQueue.main.sync(execute: run)
  }

  // MARK: - Helpers

  private static func collectRunningAppSnapshot() -> (bundleIDs: Set<String>, names: Set<String>) {
    var bids: Set<String> = []
    var names: Set<String> = []
    let apps = NSWorkspace.shared.runningApplications
    for app in apps {
      if let bid = app.bundleIdentifier, !bid.isEmpty {
        bids.insert(bid)
      }
      if let name = app.localizedName, !name.isEmpty {
        names.insert(name)
      }
      if let execName = app.executableURL?.lastPathComponent, !execName.isEmpty {
        names.insert(execName)
      }
    }
    return (bids, names)
  }

  private static func isSymbolicLink(atPath path: String) -> Bool {
    guard let attrs = try? FileManager.default.attributesOfItem(atPath: path) else { return false }
    return (attrs[.type] as? FileAttributeType) == .typeSymbolicLink
  }

  private func measurePhysicalSize(
    at path: String,
    skippedCounter: inout Int
  ) -> (bytes: UInt64, fileCount: Int, isDirectory: Bool) {
    let fm = FileManager.default
    var isDirObj: ObjCBool = false
    guard fm.fileExists(atPath: path, isDirectory: &isDirObj) else {
      return (0, 0, false)
    }
    let rootURL = URL(fileURLWithPath: path)
    let keys: [URLResourceKey] = [
      .isDirectoryKey,
      .isSymbolicLinkKey,
      .totalFileAllocatedSizeKey,
      .fileAllocatedSizeKey,
      .fileSizeKey,
    ]

    if !isDirObj.boolValue {
      if let values = try? rootURL.resourceValues(forKeys: Set(keys)) {
        let sz = UInt64(max(0, values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? values.fileSize ?? 0))
        return (sz, 1, false)
      }
      return (0, 0, false)
    }

    var totalBytes: UInt64 = 0
    var fileCount = 0
    var restrictedSeen = false
    let enumerator = fm.enumerator(
      at: rootURL,
      includingPropertiesForKeys: keys,
      options: [.skipsPackageDescendants],
      errorHandler: { _, _ in
        restrictedSeen = true
        return true
      }
    )

    while let url = enumerator?.nextObject() as? URL {
      if isCancelled { break }
      guard let values = try? url.resourceValues(forKeys: Set(keys)) else { continue }
      if values.isSymbolicLink == true {
        enumerator?.skipDescendants()
        continue
      }
      if values.isDirectory == true {
        continue
      }
      let sz = UInt64(max(0, values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? values.fileSize ?? 0))
      totalBytes = totalBytes &+ sz
      fileCount += 1
    }

    if restrictedSeen {
      skippedCounter += 1
    }
    return (totalBytes, fileCount, true)
  }
}
