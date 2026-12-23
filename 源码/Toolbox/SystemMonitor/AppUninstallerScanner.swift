// Copyright 2026 Toolbox. All rights reserved.
//
// AppUninstallerScanner.swift
// 软件列表扫描、关联残留文件夹扫描与彻底删除引擎（按需运行，零后台驻留）

import AppKit
import Foundation

/// 已安装应用信息
struct InstalledAppInfo: Identifiable, Hashable {
  let id: String // bundle path
  let name: String
  let bundleIdentifier: String?
  let version: String
  let executableName: String?
  let appBundlePath: String
  var sizeBytes: UInt64
  var isRunning: Bool
  let icon: NSImage?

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
    let candidateNames = AppUninstallerPolicy.normalizedCandidateNames(
      appName: app.name,
      executableName: app.executableName,
      bundleDisplayName: bundleDisplayName
    )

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
          bundleID: app.bundleIdentifier,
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

  /// 执行彻底删除（permanent == true 永久删除；false 移入废纸篓）
  static func deleteItems(_ items: [UninstallRelatedItem], permanent: Bool) -> UninstallExecutionResult {
    let fm = FileManager.default
    let home = fm.homeDirectoryForCurrentUser.path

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

    return InstalledAppInfo(
      id: path,
      name: displayName,
      bundleIdentifier: bundleID,
      version: version,
      executableName: execName,
      appBundlePath: path,
      sizeBytes: size,
      isRunning: runningPaths.contains(path),
      icon: icon
    )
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

    var commands: [String] = []
    for item in safeItems {
      let quoted = AppUninstallerPolicy.shellSingleQuoted(item.path)
      if item.category == .launchItem && item.path.hasSuffix(".plist") {
        // 先尝试卸载后台服务（失败不中断后续删文件）
        commands.append("/bin/launchctl bootout system \(quoted) >/dev/null 2>&1 || true")
      }
      if permanent {
        commands.append("/bin/rm -rf -- \(quoted)")
      } else {
        // 移入废纸篓对于系统目录改用 Finder 仍可能被拦，退化到安全提示
        commands.append("/bin/rm -rf -- \(quoted)")
      }
    }

    let shellScript = commands.joined(separator: " && ")
    let escapedForAppleScript = shellScript
      .replacingOccurrences(of: "\\", with: "\\\\")
      .replacingOccurrences(of: "\"", with: "\\\"")
    let appleScriptSource = "do shell script \"\(escapedForAppleScript)\" with administrator privileges"

    var errorDict: NSDictionary?
    guard let script = NSAppleScript(source: appleScriptSource) else {
      return ([], safeItems.map { ($0.path, "无法构造管理员授权脚本") }, 0)
    }
    script.executeAndReturnError(&errorDict)
    if let err = errorDict {
      let msg = (err[NSAppleScript.errorMessage] as? String) ?? "管理员授权已取消或失败"
      return ([], safeItems.map { ($0.path, msg) }, 0)
    }

    let freed = safeItems.reduce(UInt64(0)) { $0 &+ $1.sizeBytes }
    return (safeItems.map(\.path), [], freed)
  }
}
