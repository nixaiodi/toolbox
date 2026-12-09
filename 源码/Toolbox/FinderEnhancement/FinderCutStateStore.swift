// Copyright 2026 Toolbox. All rights reserved.
//
// FinderCutStateStore.swift
// 访达剪切状态持久化与跨进程同步桥（主应用 <-> ToolboxFinderSync 扩展共用）
//
// 职责：
// 1. 读写共享剪切状态文件（~/Library/Application Support/Toolbox/finder_cut_state.json）
// 2. 与 NSPasteboard.general.changeCount 校验一致性，剪贴板被覆写时自动失效
// 3. 安全执行文件/文件夹移动（重名自动递增防覆盖、跳过自身子目录）

import AppKit
import Foundation

enum FinderCutStateStore {

  /// 工具箱主应用 UserDefaults suite（扩展与主应用共用总开关与暂停状态）
  static let sharedSuiteName = "com.toolbox.app"

  /// 获取当前真实用户主目录（兼容普通进程与本地签名扩展）
  static var realHomeDirectoryURL: URL {
    if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir {
      return URL(fileURLWithPath: String(cString: dir), isDirectory: true)
    }
    return FileManager.default.homeDirectoryForCurrentUser
  }

  /// 状态文件路径（固定在 ~/Library/Application Support/Toolbox/finder_cut_state.json）
  static var stateFileURL: URL {
    realHomeDirectoryURL
      .appendingPathComponent("Library", isDirectory: true)
      .appendingPathComponent("Application Support", isDirectory: true)
      .appendingPathComponent("Toolbox", isDirectory: true)
      .appendingPathComponent(FinderEnhancementPolicy.cutStateFileName)
  }

  /// 判断访达增强是否处于活跃状态（总开关开启且未暂停）
  static func isEnhancementActiveInSharedDefaults() -> Bool {
    guard let defaults = UserDefaults(suiteName: sharedSuiteName) else { return true }
    let enabled = defaults.object(forKey: "enableFinderEnhancement") as? Bool ?? true
    let paused = defaults.object(forKey: "isPaused") as? Bool ?? false
    return enabled && !paused
  }

  /// 保存当前剪切状态并广播分布式通知
  static func save(_ state: FinderCutState) {
    let url = stateFileURL
    do {
      try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(),
        withIntermediateDirectories: true
      )
      let data = try JSONEncoder().encode(state)
      try data.write(to: url, options: .atomic)
      DistributedNotificationCenter.default().postNotificationName(
        Notification.Name(FinderEnhancementPolicy.cutStateDidChangeNotification),
        object: nil,
        userInfo: nil,
        deliverImmediately: true
      )
    } catch {
      NSLog("FinderCutStateStore save failed: \(error.localizedDescription)")
    }
  }

  /// 清空剪切状态（移动完成或失效时调用）
  static func clear() {
    let url = stateFileURL
    if FileManager.default.fileExists(atPath: url.path) {
      try? FileManager.default.removeItem(at: url)
    }
    DistributedNotificationCenter.default().postNotificationName(
      Notification.Name(FinderEnhancementPolicy.cutStateDidChangeNotification),
      object: nil,
      userInfo: nil,
      deliverImmediately: true
    )
  }

  /// 读取当前有效的剪切状态；若剪贴板已变更、文件全部不存在或已超时，返回 nil 并自动清理
  static func loadValidState(currentChangeCount: Int = NSPasteboard.general.changeCount) -> FinderCutState? {
    let url = stateFileURL
    guard let data = try? Data(contentsOf: url),
          let state = try? JSONDecoder().decode(FinderCutState.self, from: data) else {
      return nil
    }
    let now = Date().timeIntervalSince1970
    guard state.isValid(currentChangeCount: currentChangeCount, now: now) else {
      try? FileManager.default.removeItem(at: url)
      return nil
    }
    let fm = FileManager.default
    let existing = state.filePaths.filter { fm.fileExists(atPath: $0) }
    guard !existing.isEmpty else {
      try? fm.removeItem(at: url)
      return nil
    }
    if existing.count != state.filePaths.count {
      return FinderCutState(
        changeCount: state.changeCount,
        filePaths: existing,
        createdAt: state.createdAt,
        sourceKind: state.sourceKind
      )
    }
    return state
  }

  /// 将文件列表写入系统剪贴板并记录剪切状态（供 FinderSync 右键「剪切」调用）
  @discardableResult
  static func writeCutItemsToPasteboard(_ urls: [URL], sourceKind: FinderCutState.SourceKind) -> FinderCutState? {
    let fileURLs = urls.filter(\.isFileURL)
    guard !fileURLs.isEmpty else { return nil }
    let pb = NSPasteboard.general
    pb.clearContents()
    pb.writeObjects(fileURLs as [NSURL])
    let state = FinderCutState(
      changeCount: pb.changeCount,
      filePaths: fileURLs.map(\.path),
      createdAt: Date().timeIntervalSince1970,
      sourceKind: sourceKind
    )
    save(state)
    return state
  }

  /// 将剪切项安全移动到目标目录（自动处理重名递增，返回成功移动后的目标 URL 列表）
  @discardableResult
  static func moveItems(_ sourcePaths: [String], toDirectory targetDirectoryURL: URL) -> (moved: [URL], failedCount: Int) {
    let fm = FileManager.default
    let validSources = FinderEnhancementPolicy.movablePaths(
      sources: sourcePaths,
      toDirectory: targetDirectoryURL.path
    )
    guard !validSources.isEmpty else { return ([], 0) }

    var existingNames = Set((try? fm.contentsOfDirectory(atPath: targetDirectoryURL.path)) ?? [])
    var movedURLs: [URL] = []
    var failedCount = 0

    for sourcePath in validSources {
      let srcURL = URL(fileURLWithPath: sourcePath)
      guard fm.fileExists(atPath: srcURL.path) else {
        failedCount += 1
        continue
      }
      let ext = srcURL.pathExtension
      let baseName = srcURL.deletingPathExtension().lastPathComponent
      let uniqueName = FinderEnhancementPolicy.uniqueFilename(
        baseName: baseName,
        fileExtension: ext,
        existingNames: existingNames
      )
      let destURL = targetDirectoryURL.appendingPathComponent(uniqueName)
      do {
        try fm.moveItem(at: srcURL, to: destURL)
        existingNames.insert(uniqueName)
        movedURLs.append(destURL)
      } catch {
        failedCount += 1
        NSLog("FinderCutStateStore moveItem failed (\(srcURL.path) -> \(destURL.path)): \(error.localizedDescription)")
      }
    }

    return (movedURLs, failedCount)
  }
}
