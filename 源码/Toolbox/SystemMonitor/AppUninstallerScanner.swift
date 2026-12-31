// Copyright 2026 Toolbox. All rights reserved.
//
// AppUninstallerScanner.swift
// 软件列表扫描、关联残留文件夹扫描与彻底删除引擎（按需运行，零后台驻留）

import AppKit
import Darwin
import Foundation

/// 已安装应用信息
struct InstalledAppInfo: Identifiable, Hashable {
  let id: String // bundle path
  let name: String
  let bundleIdentifier: String?
  let embeddedBundleIDs: [String]
  let version: String
  let executableName: String?
  let appBundlePath: String
  var sizeBytes: UInt64
  var isRunning: Bool
  let icon: NSImage?

  var allBundleIDs: [String] {
    var list: [String] = []
    if let bid = bundleIdentifier, !bid.isEmpty { list.append(bid) }
    for eid in embeddedBundleIDs where !eid.isEmpty && !list.contains(eid) {
      list.append(eid)
    }
    return list
  }

  func hash(into hasher: inout Hasher) {
    hasher.combine(id)
  }

  static func == (lhs: InstalledAppInfo, rhs: InstalledAppInfo) -> Bool {
    lhs.id == rhs.id &&
      lhs.sizeBytes == rhs.sizeBytes &&
      lhs.isRunning == rhs.isRunning &&
      lhs.name == rhs.name
  }
}

/// 单条关联文件/文件夹
struct UninstallRelatedItem: Identifiable, Equatable {
  let id: String // full path
  let path: String
  let displayName: String
  let category: UninstallItemCategory
  let sizeBytes: UInt64
  let isDirectory: Bool
  let requiresAdmin: Bool
  var isSelected: Bool
}

/// 扫描结果
struct UninstallScanResult {
  let items: [UninstallRelatedItem]
  let restrictedDirectories: [String]
}

/// 卸载执行结果
struct UninstallExecutionResult {
  let removedPaths: [String]
  let failedItems: [(path: String, reason: String)]
  let freedBytes: UInt64
}

/// 按需扫描与删除引擎
enum AppUninstallerScanner {

  /// 扫描 /Applications、/Applications/Utilities 与 ~/Applications 下的第三方应用
  static func scanInstalledApps() -> [InstalledAppInfo] {
    let fm = FileManager.default
    let home = fm.homeDirectoryForCurrentUser.path
    let searchDirs = [
      "/Applications",
      "/Applications/Utilities",
      "\(home)/Applications",
    ]
    let runningBundlePaths = Set(
      NSWorkspace.shared.runningApplications
        .compactMap { $0.bundleURL?.path }
    )

    var seenPaths: Set<String> = []
    var apps: [InstalledAppInfo] = []

    for dir in searchDirs {
      guard let entries = try? fm.contentsOfDirectory(atPath: dir) else { continue }
      for entry in entries {
        let fullPath = (dir as NSString).appendingPathComponent(entry)
        if entry.hasSuffix(".app") {
          if seenPaths.insert(fullPath).inserted,
             let info = readAppInfo(at: fullPath, runningPaths: runningBundlePaths) {
            apps.append(info)
          }
        } else {
          // 兼容 /Applications/JetBrains/ 或 /Applications/Adobe/ 等一层子目录
          var isDir: ObjCBool = false
          if fm.fileExists(atPath: fullPath, isDirectory: &isDir), isDir.boolValue,
             let subEntries = try? fm.contentsOfDirectory(atPath: fullPath) {
            for sub in subEntries where sub.hasSuffix(".app") {
              let subPath = (fullPath as NSString).appendingPathComponent(sub)
              if seenPaths.insert(subPath).inserted,
                 let info = readAppInfo(at: subPath, runningPaths: runningBundlePaths) {
                apps.append(info)
              }
            }
          }
        }
      }
    }

    return apps.sorted { $0.sizeBytes > $1.sizeBytes }
  }

  /// 扫描选中软件的全部关联文件夹与文件（主程序 + 用户域 + 系统域残留）
  static func scanRelatedItems(for app: InstalledAppInfo) -> UninstallScanResult {
    let fm = FileManager.default
    let home = fm.homeDirectoryForCurrentUser.path
    let bundleDisplayName = readLocalizedDisplayName(at: app.appBundlePath)
    let embedded = scanEmbeddedComponents(in: app.appBundlePath)
    var candidateNameSet = Set(AppUninstallerPolicy.normalizedCandidateNames(
      appName: app.name,
      executableName: app.executableName,
      bundleDisplayName: bundleDisplayName
    ))
    for name in embedded.names {
      candidateNameSet.formUnion(AppUninstallerPolicy.normalizedCandidateNames(appName: name, executableName: nil, bundleDisplayName: nil))
    }
    let candidateNames = candidateNameSet.sorted { $0.count > $1.count }
    var allBundleIDs = app.allBundleIDs
    for eid in embedded.bundleIDs where !allBundleIDs.contains(eid) {
      allBundleIDs.append(eid)
    }

    var items: [UninstallRelatedItem] = []
    var restrictedDirs: [String] = []
    var seenPaths: Set<String> = []

    // 1. 主程序本身放在最前
    let appSize = directoryOrFileSize(atPath: app.appBundlePath)
    let appWritable = fm.isDeletableFile(atPath: app.appBundlePath)
    items.append(
      UninstallRelatedItem(
        id: app.appBundlePath,
        path: app.appBundlePath,
        displayName: (app.appBundlePath as NSString).lastPathComponent,
        category: .appBundle,
        sizeBytes: appSize,
        isDirectory: true,
        requiresAdmin: !appWritable,
        isSelected: true
      )
    )
    seenPaths.insert(app.appBundlePath)

    // 2. 遍历全部标准残留根目录
    for root in AppUninstallerPolicy.scanRoots {
      let fullRoot = root.isUserDomain
        ? (home as NSString).appendingPathComponent(root.path)
        : root.path
      guard fm.fileExists(atPath: fullRoot) else { continue }

      let entries: [String]
      do {
        entries = try fm.contentsOfDirectory(atPath: fullRoot)
      } catch {
        let nsErr = error as NSError
        // macOS TCC 无权限通常返回 Cocoa 257 (No permission) 或 POSIX EPERM(1)/EACCES(13)
        if nsErr.code == NSFileReadNoPermissionError || nsErr.code == Int(EPERM) || nsErr.code == Int(EACCES) {
          restrictedDirs.append(fullRoot)
        }
        continue
      }

      for entry in entries {
        guard AppUninstallerPolicy.matchesEntry(
          entryName: entry,
          bundleIDs: allBundleIDs,
          candidateNames: candidateNames,
          category: root.category
        ) else {
          continue
        }

        let itemPath = (fullRoot as NSString).appendingPathComponent(entry)
        guard !seenPaths.contains(itemPath),
              AppUninstallerPolicy.isSafeDeletionPath(itemPath, homeDirectory: home) else {
          continue
        }
        seenPaths.insert(itemPath)

        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: itemPath, isDirectory: &isDir) else { continue }
        let size = directoryOrFileSize(atPath: itemPath)
        let deletable = fm.isDeletableFile(atPath: itemPath)
        let needsAdmin = root.requiresAdminByDefault && !deletable ? true : !deletable

        items.append(
          UninstallRelatedItem(
            id: itemPath,
            path: itemPath,
            displayName: entry,
            category: root.category,
            sizeBytes: size,
            isDirectory: isDir.boolValue,
            requiresAdmin: needsAdmin,
            isSelected: true
          )
        )
      }
    }

    // 排序：主程序固定置顶，其余按体积降序（方便用户一眼看到大文件）
    let sorted = items.sorted { lhs, rhs in
      if lhs.category == .appBundle { return true }
      if rhs.category == .appBundle { return false }
      if lhs.sizeBytes != rhs.sizeBytes { return lhs.sizeBytes > rhs.sizeBytes }
      return lhs.path < rhs.path
    }

    return UninstallScanResult(items: sorted, restrictedDirectories: restrictedDirs)
  }

  /// 卸载前停止指定应用及其全部内嵌 LoginItem / Helper / XPC 子进程与 launchd 服务
  static func stopAllRelatedProcesses(for app: InstalledAppInfo) {
    let uid = getuid()
    let bundleIDs = Set(app.allBundleIDs.map { $0.lowercased() })
    let appPrefix = app.appBundlePath.hasSuffix("/") ? app.appBundlePath : app.appBundlePath + "/"

    // 1. 先尝试从 launchctl 卸载同源 LoginItem / Agent，防止 KeepAlive 自动重启
    var matchedLabels: Set<String> = []
    for bid in app.allBundleIDs where !bid.isEmpty {
      matchedLabels.insert(bid)
    }
    if let output = runCommandOutput("/bin/launchctl", arguments: ["list"]) {
      for line in output.split(separator: "\n") {
        let cols = line.split(separator: "\t")
        guard cols.count >= 3 else { continue }
        let label = String(cols[2])
        let lowerLabel = label.lowercased()
        if bundleIDs.contains(lowerLabel) || bundleIDs.contains(where: { lowerLabel.hasPrefix($0) && (lowerLabel.count == $0.count || lowerLabel.dropFirst($0.count).hasPrefix(".") || lowerLabel.contains("monitor") || lowerLabel.contains("update")) }) {
          matchedLabels.insert(label)
        }
      }
    }
    for label in matchedLabels {
      _ = runCommandOutput("/bin/launchctl", arguments: ["bootout", "gui/\(uid)/\(label)"])
    }

    // 2. 收集全部主进程与内嵌可执行路径位于 .app 包内的 PID
    let selfPID = getpid()
    let targetPIDs = findPIDs(insideAppPrefix: appPrefix, matchingBundleIDs: bundleIDs, excludingPID: selfPID)
    for pid in targetPIDs {
      if let running = NSRunningApplication(processIdentifier: pid) {
        _ = running.terminate()
      }
      _ = kill(pid, SIGTERM)
    }

    // 3. 最多等待 0.6s，仍未退出的顽固进程直接 SIGKILL
    if !targetPIDs.isEmpty {
      var remaining = targetPIDs
      for _ in 0..<6 {
        usleep(100_000)
        remaining = remaining.filter { kill($0, 0) == 0 }
        if remaining.isEmpty { break }
      }
      for pid in remaining {
        if let running = NSRunningApplication(processIdentifier: pid) {
          _ = running.forceTerminate()
        }
        _ = kill(pid, SIGKILL)
      }
    }
  }

  /// 执行删除（permanent == true 永久删除；false 移入废纸篓）。删除主程序前自动停止关联进程与内嵌服务。
  static func deleteItems(_ items: [UninstallRelatedItem], forApp app: InstalledAppInfo? = nil, permanent: Bool) -> UninstallExecutionResult {
    let fm = FileManager.default
    let home = fm.homeDirectoryForCurrentUser.path
    let uid = getuid()

    // 若包含主程序或启动项，删除前先彻底停止该应用及内嵌 LoginItem / Helper 进程
    if let app, items.contains(where: { $0.category == .appBundle || $0.category == .launchItem }) {
      stopAllRelatedProcesses(for: app)
    }

    // 先卸载即将删除的用户域 LaunchAgents plist，防止继续拉起
    for item in items where item.category == .launchItem && item.path.hasSuffix(".plist") && item.path.hasPrefix(home) {
      _ = runCommandOutput("/bin/launchctl", arguments: ["bootout", "gui/\(uid)", item.path])
    }

    var removedPaths: [String] = []
    var failedItems: [(path: String, reason: String)] = []
    var freedBytes: UInt64 = 0
    var needAdminItems: [UninstallRelatedItem] = []

    for item in items {
      guard AppUninstallerPolicy.isSafeDeletionPath(item.path, homeDirectory: home) else {
        failedItems.append((item.path, "受保护路径，已阻止删除"))
        continue
      }
      guard fm.fileExists(atPath: item.path) else {
        removedPaths.append(item.path)
        continue
      }

      if item.requiresAdmin {
        needAdminItems.append(item)
        continue
      }

      do {
        if permanent {
          try fm.removeItem(atPath: item.path)
        } else {
          try fm.trashItem(at: URL(fileURLWithPath: item.path), resultingItemURL: nil)
        }
        removedPaths.append(item.path)
        freedBytes = freedBytes &+ item.sizeBytes
      } catch {
        // 如果普通权限失败且像权限拒绝，转入提权批次
        let nsErr = error as NSError
        if permanent && (nsErr.code == NSFileWriteNoPermissionError || nsErr.code == Int(EACCES) || nsErr.code == Int(EPERM)) {
          needAdminItems.append(item)
        } else {
          failedItems.append((item.path, error.localizedDescription))
        }
      }
    }

    // 对需要管理员权限的系统/root 项合并成一次授权弹框
    if !needAdminItems.isEmpty {
      let adminResult = deleteWithAdministratorPrivileges(needAdminItems, permanent: permanent, homeDirectory: home)
      removedPaths.append(contentsOf: adminResult.removed)
      failedItems.append(contentsOf: adminResult.failed)
      freedBytes = freedBytes &+ adminResult.freed
    }

    return UninstallExecutionResult(
      removedPaths: removedPaths,
      failedItems: failedItems,
      freedBytes: freedBytes
    )
  }

  /// 检查当前是否能读取系统受保护的沙盒容器目录（用于 UI 展示温和 FDA 提示）
  static func hasFullDiskAccessHint() -> Bool {
    let fm = FileManager.default
    let home = fm.homeDirectoryForCurrentUser.path
    let probePath = (home as NSString).appendingPathComponent("Library/Group Containers")
    guard fm.fileExists(atPath: probePath) else { return true }
    do {
      _ = try fm.contentsOfDirectory(atPath: probePath)
      return true
    } catch {
      return false
    }
  }

  /// 快速计算单个文件或目录的占用字节数（不跟随符号链接避免无限递归）
  static func directoryOrFileSize(atPath path: String) -> UInt64 {
    let fm = FileManager.default
    var isDir: ObjCBool = false
    guard fm.fileExists(atPath: path, isDirectory: &isDir) else { return 0 }
    if !isDir.boolValue {
      let attrs = try? fm.attributesOfItem(atPath: path)
      return (attrs?[.size] as? NSNumber)?.uint64Value ?? 0
    }

    let url = URL(fileURLWithPath: path, isDirectory: true)
    guard let enumerator = fm.enumerator(
      at: url,
      includingPropertiesForKeys: [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .fileSizeKey],
      options: [.skipsHiddenFiles]
    ) else {
      return 0
    }

    var total: UInt64 = 0
    for case let fileURL as URL in enumerator {
      guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .fileSizeKey]),
            values.isRegularFile == true else {
        continue
      }
      let bytes = values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? values.fileSize ?? 0
      if bytes > 0 {
        total = total &+ UInt64(bytes)
      }
    }
    return total
  }

  // MARK: - Private Helpers

  private static func readAppInfo(at path: String, runningPaths: Set<String>) -> InstalledAppInfo? {
    let plistPath = (path as NSString).appendingPathComponent("Contents/Info.plist")
    let dict = NSDictionary(contentsOfFile: plistPath)
    let bundleID = dict?["CFBundleIdentifier"] as? String
    guard AppUninstallerPolicy.shouldAllowUninstall(appPath: path, bundleID: bundleID) else {
      return nil
    }

    let displayName = (dict?["CFBundleDisplayName"] as? String)
      ?? (dict?["CFBundleName"] as? String)
      ?? URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
    let version = (dict?["CFBundleShortVersionString"] as? String) ?? ""
    let execName = dict?["CFBundleExecutable"] as? String
    let icon = NSWorkspace.shared.icon(forFile: path)
    let size = directoryOrFileSize(atPath: path)
    let embedded = scanEmbeddedComponents(in: path)
    let runningAppPrefix = path.hasSuffix("/") ? path : path + "/"
    let isRunning = runningPaths.contains { $0 == path || $0.hasPrefix(runningAppPrefix) }

    return InstalledAppInfo(
      id: path,
      name: displayName,
      bundleIdentifier: bundleID,
      embeddedBundleIDs: embedded.bundleIDs,
      version: version,
      executableName: execName,
      appBundlePath: path,
      sizeBytes: size,
      isRunning: isRunning,
      icon: icon
    )
  }

  /// 扫描 .app 包内嵌的 LoginItems / Helpers / XPCServices / PlugIns 组件的 Bundle ID 与名称
  private static func scanEmbeddedComponents(in appPath: String) -> (bundleIDs: [String], names: [String]) {
    let fm = FileManager.default
    let subDirs = [
      "Contents/Library/LoginItems",
      "Contents/Helpers",
      "Contents/XPCServices",
      "Contents/PlugIns",
    ]
    var ids: Set<String> = []
    var names: Set<String> = []

    for sub in subDirs {
      let fullDir = (appPath as NSString).appendingPathComponent(sub)
      guard let entries = try? fm.contentsOfDirectory(atPath: fullDir) else { continue }
      for entry in entries {
        let lower = entry.lowercased()
        guard lower.hasSuffix(".app") || lower.hasSuffix(".xpc") || lower.hasSuffix(".appex") else { continue }
        let compPath = (fullDir as NSString).appendingPathComponent(entry)
        let plistPath = (compPath as NSString).appendingPathComponent("Contents/Info.plist")
        if let dict = NSDictionary(contentsOfFile: plistPath) {
          if let bid = dict["CFBundleIdentifier"] as? String, !bid.isEmpty {
            ids.insert(bid)
          }
          if let cName = dict["CFBundleName"] as? String, !cName.isEmpty {
            names.insert(cName)
          }
        }
        names.insert(URL(fileURLWithPath: compPath).deletingPathExtension().lastPathComponent)
      }
    }
    return (ids.sorted(), names.sorted())
  }

  /// 查找所有可执行文件位于指定 .app 包内（含内嵌 LoginItems/Helpers）或匹配 Bundle ID 的活跃 PID
  private static func findPIDs(insideAppPrefix appPrefix: String, matchingBundleIDs bundleIDs: Set<String>, excludingPID: Int32) -> [Int32] {
    var result: Set<Int32> = []
    for running in NSWorkspace.shared.runningApplications {
      let pid = running.processIdentifier
      guard pid > 0, pid != excludingPID else { continue }
      if let path = running.bundleURL?.path, (path == String(appPrefix.dropLast()) || path.hasPrefix(appPrefix)) {
        result.insert(pid)
      } else if let bid = running.bundleIdentifier?.lowercased(), bundleIDs.contains(bid) {
        result.insert(pid)
      }
    }

    let estimated = proc_listallpids(nil, 0)
    guard estimated > 0 else { return Array(result) }
    var pids = [Int32](repeating: 0, count: Int(estimated) + 128)
    // proc_listallpids 返回的是 PID 个数（不是字节数！误除 stride 会漏扫后 3/4 关联进程）
    let actualCount = pids.withUnsafeMutableBufferPointer { buf -> Int32 in
      guard let base = buf.baseAddress else { return 0 }
      return proc_listallpids(base, Int32(buf.count * MemoryLayout<Int32>.stride))
    }
    let count = Int(actualCount)
    var pathBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
    for i in 0..<min(count, pids.count) {
      let pid = pids[i]
      guard pid > 0, pid != excludingPID else { continue }
      let len = pathBuf.withUnsafeMutableBufferPointer { buf -> Int32 in
        guard let base = buf.baseAddress else { return 0 }
        return proc_pidpath(pid, base, UInt32(buf.count))
      }
      guard len > 0 else { continue }
      let execPath = pathBuf.withUnsafeBufferPointer { buf -> String in
        guard let base = buf.baseAddress else { return "" }
        return String(cString: base)
      }
      if execPath.hasPrefix(appPrefix) {
        result.insert(pid)
      }
    }
    return Array(result)
  }

  /// 执行无提权的系统命令并读取标准输出（用于 launchctl list/bootout）
  private static func runCommandOutput(_ executable: String, arguments: [String]) -> String? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = Pipe()
    do {
      try process.run()
      let data = pipe.fileHandleForReading.readDataToEndOfFile()
      process.waitUntilExit()
      return String(data: data, encoding: .utf8)
    } catch {
      return nil
    }
  }

  private static func readLocalizedDisplayName(at appPath: String) -> String? {
    let bundle = Bundle(path: appPath)
    return bundle?.localizedInfoDictionary?["CFBundleDisplayName"] as? String
      ?? bundle?.localizedInfoDictionary?["CFBundleName"] as? String
      ?? bundle?.infoDictionary?["CFBundleDisplayName"] as? String
  }

  private static func deleteWithAdministratorPrivileges(
    _ items: [UninstallRelatedItem],
    permanent: Bool,
    homeDirectory: String
  ) -> (removed: [String], failed: [(String, String)], freed: UInt64) {
    let safeItems = items.filter { AppUninstallerPolicy.isSafeDeletionPath($0.path, homeDirectory: homeDirectory) }
    guard !safeItems.isEmpty else { return ([], [], 0) }

    // 提权项目无法通过普通废纸篓恢复：非永久模式下拒绝静默 rm -rf，提示用户明确选择彻底删除
    guard permanent else {
      return (
        [],
        safeItems.map { ($0.path, "系统目录项无法移入废纸篓，请确认后选择「彻底删除」") },
        0
      )
    }

    var commands: [String] = []
    var invalidItems: [(String, String)] = []
    var validItems: [UninstallRelatedItem] = []
    for item in safeItems {
      if item.path.contains("\n") || item.path.contains("\r") {
        invalidItems.append((item.path, "路径包含非法控制字符，已跳过"))
        continue
      }
      validItems.append(item)
      let quoted = AppUninstallerPolicy.shellSingleQuoted(item.path)
      if item.category == .launchItem && item.path.hasSuffix(".plist") {
        // 先尝试卸载后台服务（失败不中断后续删文件）
        commands.append("/bin/launchctl bootout system \(quoted) >/dev/null 2>&1 || true")
      }
      commands.append("/bin/rm -rf -- \(quoted)")
    }
    guard !validItems.isEmpty else { return ([], invalidItems, 0) }

    // 使用 `;` 逐项尝试，避免单项受保护中断后续合法项；完成后按 fileExists 核验真实结果
    let shellScript = commands.joined(separator: "; ")
    let escapedForAppleScript = shellScript
      .replacingOccurrences(of: "\\", with: "\\\\")
      .replacingOccurrences(of: "\"", with: "\\\"")
    let appleScriptSource = "do shell script \"\(escapedForAppleScript)\" with administrator privileges"

    let runScript: () -> NSDictionary? = {
      var errorDict: NSDictionary?
      guard let script = NSAppleScript(source: appleScriptSource) else {
        return [NSAppleScript.errorMessage: "无法构造管理员授权脚本"]
      }
      script.executeAndReturnError(&errorDict)
      return errorDict
    }
    let errorDict = Thread.isMainThread ? runScript() : DispatchQueue.main.sync(execute: runScript)
    if let err = errorDict {
      let msg = (err[NSAppleScript.errorMessage] as? String) ?? "管理员授权已取消或失败"
      let fm = FileManager.default
      var removed: [String] = []
      var failed: [(String, String)] = invalidItems
      var freed: UInt64 = 0
      for item in validItems {
        if !fm.fileExists(atPath: item.path) {
          removed.append(item.path)
          freed &+= item.sizeBytes
        } else {
          failed.append((item.path, msg))
        }
      }
      return (removed, failed, freed)
    }

    let fm = FileManager.default
    var removed: [String] = []
    var failed: [(String, String)] = invalidItems
    var freed: UInt64 = 0
    for item in validItems {
      if !fm.fileExists(atPath: item.path) {
        removed.append(item.path)
        freed &+= item.sizeBytes
      } else {
        failed.append((item.path, "项目仍存在，可能受系统保护或正在使用"))
      }
    }
    return (removed, failed, freed)
  }
}
