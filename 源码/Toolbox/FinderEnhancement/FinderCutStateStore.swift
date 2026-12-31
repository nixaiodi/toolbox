// Copyright 2026 Toolbox. All rights reserved.
//
// FinderCutStateStore.swift
// 访达剪切状态与配置跨进程协同桥（主应用 <-> 沙盒化 ToolboxFinderSync 扩展共用）
//
// 采用 WindowServer 托管的命名剪贴板（NSPasteboard(name:)）作为主通道：
// - 无需 App Group entitlement，完全穿透 App Sandbox 与非沙盒主应用边界
// - 同步 O(1) 读取，扩展被 Finder 唤醒时也能立即读到最新状态与开关
// - 同时与 NSPasteboard.general.changeCount 校验一致性，外部复制自动失效

import AppKit
import Foundation

enum FinderCutStateStore {

  static let sharedSuiteName = "com.toolbox.app"
  private static let cutStatePasteboardName = NSPasteboard.Name("com.toolbox.finder.cut-state")
  private static let prefsPasteboardName = NSPasteboard.Name("com.toolbox.finder.prefs")
  private static let createFilePasteboardName = NSPasteboard.Name("com.toolbox.finder.create-file")
  private static let movePastePasteboardName = NSPasteboard.Name("com.toolbox.finder.move-paste")
  private static let copyPathsPasteboardName = NSPasteboard.Name("com.toolbox.finder.copy-paths")
  private static let jsonPasteboardType = NSPasteboard.PasteboardType("com.toolbox.finder.json")
  private static let prefsPasteboardType = NSPasteboard.PasteboardType("com.toolbox.finder.active")

  /// 主应用同步更新「访达增强是否活跃」到命名剪贴板（供沙盒扩展瞬时读取）
  static func publishEnhancementActive(_ active: Bool) {
    let pb = NSPasteboard(name: prefsPasteboardName)
    pb.clearContents()
    pb.setString(active ? "1" : "0", forType: prefsPasteboardType)
  }

  /// 判断访达增强是否处于活跃状态（优先读命名剪贴板，回退 UserDefaults）
  static func isEnhancementActiveInSharedDefaults() -> Bool {
    let pb = NSPasteboard(name: prefsPasteboardName)
    if let flag = pb.string(forType: prefsPasteboardType) {
      return flag == "1"
    }
    guard let defaults = UserDefaults(suiteName: sharedSuiteName) else { return true }
    let enabled = defaults.object(forKey: "enableFinderEnhancement") as? Bool ?? true
    let paused = defaults.object(forKey: "isPaused") as? Bool ?? false
    return enabled && !paused
  }

  /// 保存当前剪切状态到命名剪贴板，并广播分布式通知
  static func save(_ state: FinderCutState) {
    guard let data = try? JSONEncoder().encode(state) else { return }
    let pb = NSPasteboard(name: cutStatePasteboardName)
    pb.clearContents()
    pb.setData(data, forType: jsonPasteboardType)
    DistributedNotificationCenter.default().postNotificationName(
      Notification.Name(FinderEnhancementPolicy.cutStateDidChangeNotification),
      object: nil,
      userInfo: nil,
      deliverImmediately: true
    )
  }

  /// 清空剪切状态（移动完成或失效时调用）
  static func clear() {
    let pb = NSPasteboard(name: cutStatePasteboardName)
    pb.clearContents()
    DistributedNotificationCenter.default().postNotificationName(
      Notification.Name(FinderEnhancementPolicy.cutStateDidChangeNotification),
      object: nil,
      userInfo: nil,
      deliverImmediately: true
    )
  }

  /// 读取当前有效的剪切状态；若剪贴板已变更、或已超时，返回 nil 并自动清理
  static func loadValidState(currentChangeCount: Int = NSPasteboard.general.changeCount) -> FinderCutState? {
    let pb = NSPasteboard(name: cutStatePasteboardName)
    guard let data = pb.data(forType: jsonPasteboardType),
          let state = try? JSONDecoder().decode(FinderCutState.self, from: data) else {
      return nil
    }
    let now = Date().timeIntervalSince1970
    guard state.isValid(currentChangeCount: currentChangeCount, now: now) else {
      pb.clearContents()
      return nil
    }
    return state
  }

  /// 发送「新建文件」跨进程请求（负载写入命名剪贴板，分布式通知不带 userInfo 以免被 App Sandbox 拦截）
  static func postCreateFileRequest(
    template: FinderNewFileTemplate,
    directoryPath: String,
    now: TimeInterval = Date().timeIntervalSince1970
  ) {
    let request = FinderCreateFileRequest(
      templateRawValue: template.rawValue,
      directoryPath: directoryPath,
      createdAt: now
    )
    postBridgePayload(
      request,
      pasteboardName: createFilePasteboardName,
      notificationName: FinderEnhancementPolicy.requestCreateNewFileNotification
    )
  }

  /// 读取并消费最新的「新建文件」跨进程请求
  static func consumeCreateFileRequest(now: TimeInterval = Date().timeIntervalSince1970) -> FinderCreateFileRequest? {
    guard let request = consumeBridgePayload(FinderCreateFileRequest.self, pasteboardName: createFilePasteboardName),
          request.isValid(now: now) else {
      return nil
    }
    return request
  }

  /// 发送「移动粘贴到此」跨进程请求（负载写入命名剪贴板，分布式通知不带 object/userInfo 以免被 App Sandbox 拦截）
  static func postMovePasteRequest(
    directoryPath: String,
    now: TimeInterval = Date().timeIntervalSince1970
  ) {
    let request = FinderMovePasteRequest(directoryPath: directoryPath, createdAt: now)
    postBridgePayload(
      request,
      pasteboardName: movePastePasteboardName,
      notificationName: FinderEnhancementPolicy.requestExecuteCutMoveNotification
    )
  }

  /// 读取并消费最新的「移动粘贴到此」跨进程请求
  static func consumeMovePasteRequest(now: TimeInterval = Date().timeIntervalSince1970) -> FinderMovePasteRequest? {
    guard let request = consumeBridgePayload(FinderMovePasteRequest.self, pasteboardName: movePastePasteboardName),
          request.isValid(now: now) else {
      return nil
    }
    return request
  }

  /// 发送「已复制路径」跨进程轻提示请求（负载写入命名剪贴板，分布式通知不带 userInfo）
  static func postCopyPathsFeedback(
    count: Int,
    firstName: String,
    now: TimeInterval = Date().timeIntervalSince1970
  ) {
    let feedback = FinderCopyPathsFeedback(
      count: count,
      firstName: firstName,
      createdAt: now
    )
    postBridgePayload(
      feedback,
      pasteboardName: copyPathsPasteboardName,
      notificationName: FinderEnhancementPolicy.didCopyPathsNotification
    )
  }

  /// 读取并消费最新的「已复制路径」反馈负载
  static func consumeCopyPathsFeedback(now: TimeInterval = Date().timeIntervalSince1970) -> FinderCopyPathsFeedback? {
    guard let feedback = consumeBridgePayload(FinderCopyPathsFeedback.self, pasteboardName: copyPathsPasteboardName),
          feedback.isValid(now: now) else {
      return nil
    }
    return feedback
  }

  /// 沙盒扩展发送的分布式通知必须保持 object/userInfo 为 nil（否则 macOS _CFXNotificationPostXPC 会静默丢弃）
  private static func postBridgePayload<T: Encodable>(
    _ payload: T,
    pasteboardName: NSPasteboard.Name,
    notificationName: String
  ) {
    guard let data = try? JSONEncoder().encode(payload) else { return }
    let pb = NSPasteboard(name: pasteboardName)
    pb.clearContents()
    pb.setData(data, forType: jsonPasteboardType)
    DistributedNotificationCenter.default().postNotificationName(
      Notification.Name(notificationName),
      object: nil,
      userInfo: nil,
      deliverImmediately: true
    )
  }

  private static func consumeBridgePayload<T: Decodable>(
    _ type: T.Type,
    pasteboardName: NSPasteboard.Name
  ) -> T? {
    let pb = NSPasteboard(name: pasteboardName)
    let data = pb.data(forType: jsonPasteboardType)
    pb.clearContents()
    guard let data else { return nil }
    return try? JSONDecoder().decode(type, from: data)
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
