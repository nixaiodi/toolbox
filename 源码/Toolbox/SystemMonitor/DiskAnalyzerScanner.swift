// Copyright 2026 Toolbox. All rights reserved.
//
// DiskAnalyzerScanner.swift
// 多核 APFS 高速磁盘空间扫描引擎（预取 URLResourceKey + 真实物理块大小 + 可随时取消）

import Foundation

/// 实时扫描进度快照
struct DiskScanProgress {
  let scannedFiles: Int
  let scannedBytes: UInt64
  let currentPath: String
  let skippedRestrictedCount: Int
}

/// 扫描结果
struct DiskScanResult {
  let rootNode: DiskNode
  let elapsedSeconds: Double
  let skippedRestrictedCount: Int
  let wasCancelled: Bool
}

/// 磁盘空间高速并发扫描器（按需创建，关闭即释放，0 后台常驻）
final class DiskAnalyzerScanner {

  private let lock = NSLock()
  private var isCancelledFlag = false
  private var totalFilesCounter: Int = 0
  private var totalBytesCounter: UInt64 = 0
  private var restrictedCounter: Int = 0
  private var latestPath: String = ""
  private var lastProgressPushTime: CFAbsoluteTime = 0

  /// 控制树深与单层节点上限，确保扫描百万级文件仍丝滑且内存极低
  private let maxRetainedDepth = 5
  private let maxDirectFilesPerFolder = 35
  private let minDirectFileBytes: UInt64 = 512 * 1024 // < 512KB 的零散文件聚合展示

  func cancel() {
    lock.lock()
    isCancelledFlag = true
    lock.unlock()
  }

  private var isCancelled: Bool {
    lock.lock()
    defer { lock.unlock() }
    return isCancelledFlag
  }

  /// 执行扫描（必须在后台线程调用）
  func scan(rootPath: String, onProgress: @escaping (DiskScanProgress) -> Void) -> DiskScanResult {
    let startTime = CFAbsoluteTimeGetCurrent()
    let normalizedRoot = (rootPath as NSString).standardizingPath
    let rootURL = URL(fileURLWithPath: normalizedRoot, isDirectory: true)
    let rootName = normalizedRoot == "/" ? "启动盘" : rootURL.lastPathComponent

    let rootNode = DiskNode(path: normalizedRoot, name: rootName, isDirectory: true)
    let fm = FileManager.default
    let rootVolumeID = try? rootURL.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier as? NSObject

    // 1. 先列出顶层子项，利用 Apple Silicon 多核并发扫描！
    let topEntries: [String]
    do {
      topEntries = try fm.contentsOfDirectory(atPath: normalizedRoot)
    } catch {
      return DiskScanResult(
        rootNode: rootNode,
        elapsedSeconds: CFAbsoluteTimeGetCurrent() - startTime,
        skippedRestrictedCount: 1,
        wasCancelled: false
      )
    }

    var candidateURLs: [URL] = []
    for name in topEntries {
      let childPath = (normalizedRoot as NSString).appendingPathComponent(name)
      if DiskAnalyzerPolicy.shouldSkipPath(childPath, scanRoot: normalizedRoot) { continue }
      candidateURLs.append(URL(fileURLWithPath: childPath))
    }

    // 2. 多核并发扫描一级子项（最多按核心数并发，防止 I/O 过度竞争）
    let resultLock = NSLock()
    var topNodes: [DiskNode] = []
    var looseSmallFilesBytes: UInt64 = 0
    var looseSmallFilesCount = 0

    let maxWorkers = min(max(2, ProcessInfo.processInfo.activeProcessorCount), 6)
    let semaphore = DispatchSemaphore(value: maxWorkers)
    let group = DispatchGroup()
    let queue = DispatchQueue(label: "com.toolbox.diskAnalyzer.workers", qos: .userInitiated, attributes: .concurrent)

    for childURL in candidateURLs {
      if isCancelled { break }
      semaphore.wait()
      group.enter()
      queue.async { [weak self] in
        defer {
          semaphore.signal()
          group.leave()
        }
        guard let self, !self.isCancelled else { return }
        let node = self.scanTopEntry(
          url: childURL,
          scanRoot: normalizedRoot,
          rootVolumeID: rootVolumeID,
          onProgress: onProgress
        )
        resultLock.lock()
        if let node {
          if !node.isDirectory && node.sizeBytes < self.minDirectFileBytes {
            looseSmallFilesBytes = looseSmallFilesBytes &+ node.sizeBytes
            looseSmallFilesCount += 1
          } else {
            node.parent = rootNode
            topNodes.append(node)
          }
        }
        resultLock.unlock()
      }
    }

    group.wait()

    if looseSmallFilesBytes > 0 {
      let smallGroup = DiskNode(
        path: "\(normalizedRoot)#small-files",
        name: "零散小文件（\(looseSmallFilesCount) 项）",
        isDirectory: false,
        isSyntheticGroup: true,
        sizeBytes: looseSmallFilesBytes,
        fileCount: looseSmallFilesCount
      )
      smallGroup.parent = rootNode
      topNodes.append(smallGroup)
    }

    rootNode.children = topNodes.sorted { $0.sizeBytes > $1.sizeBytes }
    rootNode.sizeBytes = rootNode.children.reduce(0) { $0 &+ $1.sizeBytes }
    rootNode.fileCount = rootNode.children.reduce(0) { $0 + $1.fileCount }

    let finalRestricted: Int
    lock.lock()
    finalRestricted = restrictedCounter
    lock.unlock()

    return DiskScanResult(
      rootNode: rootNode,
      elapsedSeconds: CFAbsoluteTimeGetCurrent() - startTime,
      skippedRestrictedCount: finalRestricted,
      wasCancelled: isCancelled
    )
  }

  // MARK: - Recursive Subtree Scan

  private func scanTopEntry(
    url: URL,
    scanRoot: String,
    rootVolumeID: NSObject?,
    onProgress: @escaping (DiskScanProgress) -> Void
  ) -> DiskNode? {
    let keys: Set<URLResourceKey> = [
      .isRegularFileKey,
      .isDirectoryKey,
      .isSymbolicLinkKey,
      .totalFileAllocatedSizeKey,
      .fileAllocatedSizeKey,
      .fileSizeKey,
      .volumeIdentifierKey,
    ]
    guard let values = try? url.resourceValues(forKeys: keys) else {
      recordRestricted()
      return nil
    }
    if values.isSymbolicLink == true { return nil }
    if let rootVol = rootVolumeID, let curVol = values.volumeIdentifier as? NSObject, curVol != rootVol {
      return nil
    }

    if values.isDirectory == true {
      return scanDirectory(
        url: url,
        depth: 1,
        scanRoot: scanRoot,
        rootVolumeID: rootVolumeID,
        onProgress: onProgress
      )
    } else if values.isRegularFile == true {
      let bytes = UInt64(max(0, values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? values.fileSize ?? 0))
      recordFile(bytes: bytes, path: url.path, onProgress: onProgress)
      return DiskNode(
        path: url.path,
        name: url.lastPathComponent,
        isDirectory: false,
        sizeBytes: bytes,
        fileCount: 1
      )
    }
    return nil
  }

  private func scanDirectory(
    url: URL,
    depth: Int,
    scanRoot: String,
    rootVolumeID: NSObject?,
    onProgress: @escaping (DiskScanProgress) -> Void
  ) -> DiskNode {
    let node = DiskNode(path: url.path, name: url.lastPathComponent, isDirectory: true)
    if isCancelled { return node }

    let fm = FileManager.default
    let keys: [URLResourceKey] = [
      .isRegularFileKey,
      .isDirectoryKey,
      .isSymbolicLinkKey,
      .totalFileAllocatedSizeKey,
      .fileAllocatedSizeKey,
      .fileSizeKey,
      .volumeIdentifierKey,
    ]

    // 超过保留深度后使用扁平 enumerator 高速累计体积，不再建深层子节点（省内存 + 提速！）
    if depth >= maxRetainedDepth {
      let summary = fastAggregateSubtree(url: url, scanRoot: scanRoot, rootVolumeID: rootVolumeID, keys: keys, onProgress: onProgress)
      node.sizeBytes = summary.bytes
      node.fileCount = summary.files
      return node
    }

    let entries: [URL]
    do {
      entries = try fm.contentsOfDirectory(
        at: url,
        includingPropertiesForKeys: keys,
        options: []
      )
    } catch {
      recordRestricted()
      return node
    }

    let keySet = Set(keys)
    var childDirs: [DiskNode] = []
    var directFiles: [DiskNode] = []
    var smallBytes: UInt64 = 0
    var smallCount = 0

    for entryURL in entries {
      if isCancelled { break }
      if DiskAnalyzerPolicy.shouldSkipPath(entryURL.path, scanRoot: scanRoot) { continue }
      guard let values = try? entryURL.resourceValues(forKeys: keySet) else {
        recordRestricted()
        continue
      }
      if values.isSymbolicLink == true { continue }
      if let rootVol = rootVolumeID, let curVol = values.volumeIdentifier as? NSObject, curVol != rootVol {
        continue
      }

      if values.isDirectory == true {
        let sub = scanDirectory(
          url: entryURL,
          depth: depth + 1,
          scanRoot: scanRoot,
          rootVolumeID: rootVolumeID,
          onProgress: onProgress
        )
        if sub.sizeBytes > 0 {
          sub.parent = node
          childDirs.append(sub)
        }
      } else if values.isRegularFile == true {
        let bytes = UInt64(max(0, values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? values.fileSize ?? 0))
        recordFile(bytes: bytes, path: entryURL.path, onProgress: onProgress)
        if bytes >= minDirectFileBytes {
          let fNode = DiskNode(
            path: entryURL.path,
            name: entryURL.lastPathComponent,
            isDirectory: false,
            sizeBytes: bytes,
            fileCount: 1
          )
          fNode.parent = node
          directFiles.append(fNode)
        } else {
          smallBytes = smallBytes &+ bytes
          smallCount += 1
        }
      }
    }

    // 仅保留最大的前 maxDirectFilesPerFolder 个直属文件，其余聚合防止前端卡顿
    directFiles.sort { $0.sizeBytes > $1.sizeBytes }
    if directFiles.count > maxDirectFilesPerFolder {
      let overflow = directFiles[maxDirectFilesPerFolder...]
      for extra in overflow {
        smallBytes = smallBytes &+ extra.sizeBytes
        smallCount += extra.fileCount
      }
      directFiles = Array(directFiles.prefix(maxDirectFilesPerFolder))
    }

    var allChildren = childDirs + directFiles
    if smallBytes > 0 {
      let groupNode = DiskNode(
        path: "\(url.path)#small-files",
        name: "零散小文件（\(smallCount) 项）",
        isDirectory: false,
        isSyntheticGroup: true,
        sizeBytes: smallBytes,
        fileCount: smallCount
      )
      groupNode.parent = node
      allChildren.append(groupNode)
    }

    allChildren.sort { $0.sizeBytes > $1.sizeBytes }
    node.children = allChildren
    node.sizeBytes = allChildren.reduce(0) { $0 &+ $1.sizeBytes }
    node.fileCount = allChildren.reduce(0) { $0 + $1.fileCount }
    return node
  }

  /// 深层目录高速聚合（使用预取 enumerator，零多余节点分配）
  private func fastAggregateSubtree(
    url: URL,
    scanRoot: String,
    rootVolumeID: NSObject?,
    keys: [URLResourceKey],
    onProgress: @escaping (DiskScanProgress) -> Void
  ) -> (bytes: UInt64, files: Int) {
    let fm = FileManager.default
    let keySet = Set(keys)
    var totalBytes: UInt64 = 0
    var totalFiles = 0

    guard let enumerator = fm.enumerator(
      at: url,
      includingPropertiesForKeys: keys,
      options: [],
      errorHandler: { [weak self] _, _ in
        self?.recordRestricted()
        return true
      }
    ) else {
      recordRestricted()
      return (0, 0)
    }

    for case let fileURL as URL in enumerator {
      if isCancelled { break }
      if DiskAnalyzerPolicy.shouldSkipPath(fileURL.path, scanRoot: scanRoot) {
        enumerator.skipDescendants()
        continue
      }
      guard let values = try? fileURL.resourceValues(forKeys: keySet) else { continue }
      if values.isSymbolicLink == true { continue }
      if let rootVol = rootVolumeID, let curVol = values.volumeIdentifier as? NSObject, curVol != rootVol {
        enumerator.skipDescendants()
        continue
      }
      if values.isRegularFile == true {
        let bytes = UInt64(max(0, values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? values.fileSize ?? 0))
        totalBytes = totalBytes &+ bytes
        totalFiles += 1
        recordFile(bytes: bytes, path: url.path, onProgress: onProgress)
      }
    }

    return (totalBytes, totalFiles)
  }

  private func recordRestricted() {
    lock.lock()
    restrictedCounter += 1
    lock.unlock()
  }

  private func recordFile(bytes: UInt64, path: String, onProgress: @escaping (DiskScanProgress) -> Void) {
    let shouldPush: Bool
    let snapshot: DiskScanProgress?
    lock.lock()
    totalFilesCounter += 1
    totalBytesCounter = totalBytesCounter &+ bytes
    latestPath = path
    let now = CFAbsoluteTimeGetCurrent()
    if now - lastProgressPushTime >= 0.14 {
      lastProgressPushTime = now
      shouldPush = true
      snapshot = DiskScanProgress(
        scannedFiles: totalFilesCounter,
        scannedBytes: totalBytesCounter,
        currentPath: latestPath,
        skippedRestrictedCount: restrictedCounter
      )
    } else {
      shouldPush = false
      snapshot = nil
    }
    lock.unlock()

    if shouldPush, let snapshot {
      DispatchQueue.main.async {
        onProgress(snapshot)
      }
    }
  }
}
