// Copyright 2026 Toolbox. All rights reserved.
//
// AppUninstallerPolicy.swift
// 软件卸载残留匹配与安全防护纯逻辑（无 AppKit 依赖，独立门禁保护）

import Foundation

/// 关联文件类别
enum UninstallItemCategory: String, CaseIterable, Hashable {
  case appBundle = "主程序"
  case appSupport = "应用数据"
  case caches = "缓存文件"
  case preferences = "偏好设置"
  case container = "沙盒容器"
  case groupContainer = "共享容器"
  case logs = "日志"
  case savedState = "窗口状态"
  case webData = "网页/网络缓存"
  case launchItem = "启动/后台项"
  case helperTool = "辅助组件"
  case other = "其他关联"
}

/// 扫描目标目录描述
struct UninstallScanRoot: Equatable {
  let category: UninstallItemCategory
  /// 相对于用户主目录（isUserDomain == true）或根目录的路径
  let path: String
  let isUserDomain: Bool
  let requiresAdminByDefault: Bool
}

/// 软件卸载匹配与安全规则
enum AppUninstallerPolicy {

  /// 所有待扫描的标准残留根目录
  static let scanRoots: [UninstallScanRoot] = [
    UninstallScanRoot(category: .appSupport, path: "Library/Application Support", isUserDomain: true, requiresAdminByDefault: false),
    UninstallScanRoot(category: .caches, path: "Library/Caches", isUserDomain: true, requiresAdminByDefault: false),
    UninstallScanRoot(category: .preferences, path: "Library/Preferences", isUserDomain: true, requiresAdminByDefault: false),
    UninstallScanRoot(category: .preferences, path: "Library/Preferences/ByHost", isUserDomain: true, requiresAdminByDefault: false),
    UninstallScanRoot(category: .container, path: "Library/Containers", isUserDomain: true, requiresAdminByDefault: false),
    UninstallScanRoot(category: .groupContainer, path: "Library/Group Containers", isUserDomain: true, requiresAdminByDefault: false),
    UninstallScanRoot(category: .container, path: "Library/Application Scripts", isUserDomain: true, requiresAdminByDefault: false),
    UninstallScanRoot(category: .logs, path: "Library/Logs", isUserDomain: true, requiresAdminByDefault: false),
    UninstallScanRoot(category: .logs, path: "Library/Application Support/CrashReporter", isUserDomain: true, requiresAdminByDefault: false),
    UninstallScanRoot(category: .savedState, path: "Library/Saved Application State", isUserDomain: true, requiresAdminByDefault: false),
    UninstallScanRoot(category: .webData, path: "Library/HTTPStorages", isUserDomain: true, requiresAdminByDefault: false),
    UninstallScanRoot(category: .webData, path: "Library/WebKit", isUserDomain: true, requiresAdminByDefault: false),
    UninstallScanRoot(category: .webData, path: "Library/Cookies", isUserDomain: true, requiresAdminByDefault: false),
    UninstallScanRoot(category: .launchItem, path: "Library/LaunchAgents", isUserDomain: true, requiresAdminByDefault: false),
    // 系统域（可能需要管理员授权删除）
    UninstallScanRoot(category: .appSupport, path: "/Library/Application Support", isUserDomain: false, requiresAdminByDefault: true),
    UninstallScanRoot(category: .caches, path: "/Library/Caches", isUserDomain: false, requiresAdminByDefault: true),
    UninstallScanRoot(category: .preferences, path: "/Library/Preferences", isUserDomain: false, requiresAdminByDefault: true),
    UninstallScanRoot(category: .logs, path: "/Library/Logs", isUserDomain: false, requiresAdminByDefault: true),
    UninstallScanRoot(category: .launchItem, path: "/Library/LaunchAgents", isUserDomain: false, requiresAdminByDefault: true),
    UninstallScanRoot(category: .launchItem, path: "/Library/LaunchDaemons", isUserDomain: false, requiresAdminByDefault: true),
    UninstallScanRoot(category: .helperTool, path: "/Library/PrivilegedHelperTools", isUserDomain: false, requiresAdminByDefault: true),
  ]

  /// 泛用禁用词：防止仅靠短/常见英文名误删其他软件的目录
  private static let genericNames: Set<String> = [
    "app", "apps", "application", "mac", "macos", "helper", "agent", "daemon",
    "service", "services", "client", "desktop", "player", "reader", "editor",
    "studio", "viewer", "browser", "music", "video", "photo", "photos", "notes",
    "mail", "chat", "cloud", "drive", "sync", "share", "tools", "toolbox", "pro",
    "lite", "plus", "mini", "home", "system", "apple", "google", "microsoft",
    "adobe", "tencent", "common", "shared", "default", "cache", "caches", "data",
    "logs", "temp", "tmp", "update", "updater", "installer", "uninstaller",
  ]

  /// 从 App 元信息提炼可安全用于目录匹配的候选名称
  static func normalizedCandidateNames(appName: String, executableName: String?, bundleDisplayName: String?) -> [String] {
    var result: Set<String> = []
    for raw in [appName, executableName, bundleDisplayName] {
      guard let raw else { continue }
      let trimmed = raw
        .replacingOccurrences(of: ".app", with: "", options: [.caseInsensitive])
        .trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { continue }
      let lower = trimmed.lowercased()
      if isSafeMatchName(lower) {
        result.insert(lower)
      }
      let compact = lower.replacingOccurrences(of: " ", with: "")
      if compact != lower && isSafeMatchName(compact) {
        result.insert(compact)
      }
    }
    return result.sorted { $0.count > $1.count }
  }

  /// 判断一个名称是否足够具体、可安全参与模糊边界匹配
  static func isSafeMatchName(_ lowerName: String) -> Bool {
    guard lowerName.count >= 2 else { return false }
    // 中文字符 >= 2 一般足够具体；纯 ASCII 需要 >= 3 且非泛用词
    let hasNonASCII = lowerName.unicodeScalars.contains { !$0.isASCII }
    if hasNonASCII {
      return lowerName.count >= 2 && !genericNames.contains(lowerName)
    }
    return lowerName.count >= 3 && !genericNames.contains(lowerName)
  }

  /// 常见同源后台/辅助组件后缀白名单（如 com.tencent.Lemon → com.tencent.LemonMonitor / LemonUpdate）
  private static let siblingSuffixes: [String] = [
    "monitor", "updater", "update", "helper", "helpers", "agent", "daemon",
    "launcher", "service", "services", "trash", "loginitem", "extension", "menubar",
  ]

  /// 判断目录/文件名是否归属于指定软件
  static func matchesEntry(
    entryName: String,
    bundleID: String?,
    candidateNames: [String],
    category: UninstallItemCategory
  ) -> Bool {
    let ids = bundleID.map { [$0] } ?? []
    return matchesEntry(
      entryName: entryName,
      bundleIDs: ids,
      candidateNames: candidateNames,
      category: category
    )
  }

  /// 判断目录/文件名是否归属于指定软件（支持传入主 App + 内嵌 LoginItems/Helpers 的多个 Bundle ID）
  static func matchesEntry(
    entryName: String,
    bundleIDs: [String],
    candidateNames: [String],
    category: UninstallItemCategory
  ) -> Bool {
    let lowerEntry = entryName.lowercased()
    if lowerEntry.isEmpty || lowerEntry == ".ds_store" { return false }

    // 1. 最可靠：Bundle ID 集合精确匹配 / 点号前缀匹配 / group. 前缀 / 常见同源兄弟后缀匹配
    for rawBid in bundleIDs {
      let bid = rawBid.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      guard !bid.isEmpty, !bid.hasPrefix("com.apple.") else { continue }
      if matchesBundleID(lowerEntry: lowerEntry, lowerBundleID: bid) {
        return true
      }
      // 某些软件带 group. 或团队 ID 前缀（如 group.com.tencent.xinWeChat）
      if let range = lowerEntry.range(of: ".\(bid)"), isBoundaryAtEnd(of: lowerEntry, after: range.upperBound) {
        return true
      }
      // 同源兄弟组件（例如 com.tencent.Lemon → com.tencent.LemonMonitor / com.tencent.LemonUpdate）
      if matchesSiblingBundleID(lowerEntry: lowerEntry, baseBundleID: bid) {
        return true
      }
    }

    // 2. 容器/共享容器/启动项对纯名称匹配收紧，避免同名公司目录或相似产品误勾
    let strictCategories: Set<UninstallItemCategory> = [.container, .groupContainer, .launchItem, .helperTool]
    if strictCategories.contains(category) {
      let stripped = stripKnownExtensions(lowerEntry)
      for name in candidateNames where stripped == name {
        return true
      }
      return false
    }

    // 3. 普通用户数据/缓存/日志/偏好/网页数据：支持严格相等、同源组件后缀或边界前缀
    let stripped = stripKnownExtensions(lowerEntry)
    for name in candidateNames {
      if stripped == name || lowerEntry == name {
        return true
      }
      // 允许 `<name>Monitor.log`、`<name>Update_packet.dat` 等明确同源辅助组件命名
      if name.count >= 4 {
        for suffix in siblingSuffixes {
          let combined = name + suffix
          if stripped == combined || (lowerEntry.hasPrefix(combined) && hasBoundaryAfter(lowerEntry, token: combined)) {
            return true
          }
        }
      }
      let allowPrefix = name.count >= 4 || name.unicodeScalars.contains { !$0.isASCII }
      if allowPrefix && lowerEntry.hasPrefix(name) && hasBoundaryAfter(lowerEntry, token: name) {
        return true
      }
    }
    return false
  }

  /// 是否允许在卸载界面显示该 App（排除系统组件与工具箱自身）
  static func shouldAllowUninstall(appPath: String, bundleID: String?) -> Bool {
    if appPath.hasPrefix("/System/") { return false }
    if let bid = bundleID?.lowercased() {
      if bid == "com.toolbox.app" { return false }
      if bid.hasPrefix("com.apple.") { return false }
    }
    return true
  }

  /// 绝不允许删除的危险路径黑名单校验（删除前强制二次防御）
  static func isSafeDeletionPath(_ path: String, homeDirectory: String) -> Bool {
    let normalized = (path as NSString).standardizingPath
    let home = (homeDirectory as NSString).standardizingPath
    guard normalized.hasPrefix("/") else { return false }

    // 严禁空路径、根路径、用户主目录以及系统核心目录
    let forbiddenExact: Set<String> = [
      "/", "/Applications", "/Applications/Utilities", "/Library", "/System",
      "/Users", "/usr", "/bin", "/sbin", "/var", "/etc", "/private",
      home,
      home + "/Applications",
      home + "/Desktop",
      home + "/Documents",
      home + "/Downloads",
      home + "/Library",
    ]
    if forbiddenExact.contains(normalized) { return false }

    // 严禁删除任何扫描根目录本身（必须是其子项）
    for root in scanRoots {
      let fullRoot = root.isUserDomain
        ? ((home + "/" + root.path) as NSString).standardizingPath
        : (root.path as NSString).standardizingPath
      if normalized == fullRoot { return false }
    }

    // 严禁碰 /System、/usr、/bin、/sbin 以及自身 App
    let forbiddenPrefixes = ["/System/", "/usr/", "/bin/", "/sbin/"]
    for prefix in forbiddenPrefixes where normalized.hasPrefix(prefix) {
      return false
    }
    return true
  }

  /// 对 shell 单引号参数做严格安全转义
  static func shellSingleQuoted(_ raw: String) -> String {
    "'" + raw.replacingOccurrences(of: "'", with: "'\\''") + "'"
  }

  // MARK: - Private Helpers

  private static func matchesBundleID(lowerEntry: String, lowerBundleID: String) -> Bool {
    if lowerEntry == lowerBundleID { return true }
    if lowerEntry.hasPrefix(lowerBundleID) && hasBoundaryAfter(lowerEntry, token: lowerBundleID) {
      return true
    }
    return false
  }

  /// 仅对至少 3 段（如 com.tencent.lemon）的 Bundle ID 匹配白名单同源组件后缀
  private static func matchesSiblingBundleID(lowerEntry: String, baseBundleID: String) -> Bool {
    guard baseBundleID.count >= 8, baseBundleID.split(separator: ".").count >= 3 else {
      return false
    }
    // 兼容可能带 group. / teamid. 前缀的同源组件名
    let candidateStarts: [String] = [baseBundleID]
    let stripped = stripKnownExtensions(lowerEntry)
    for start in candidateStarts {
      for suffix in siblingSuffixes {
        let token = start + suffix
        if stripped == token || (lowerEntry.hasPrefix(token) && hasBoundaryAfter(lowerEntry, token: token)) {
          return true
        }
      }
    }
    return false
  }

  private static func hasBoundaryAfter(_ text: String, token: String) -> Bool {
    guard text.count >= token.count else { return false }
    let idx = text.index(text.startIndex, offsetBy: token.count)
    return isBoundaryAtEnd(of: text, after: idx)
  }

  private static func isBoundaryAtEnd(of text: String, after index: String.Index) -> Bool {
    if index == text.endIndex { return true }
    let next = text[index]
    return [".", "-", "_", " ", "(", "+"].contains(next)
  }

  private static func stripKnownExtensions(_ lowerName: String) -> String {
    let exts = [".plist", ".savedstate", ".binarycookies", ".cookies", ".log", ".app", ".kext", ".plugin"]
    var out = lowerName
    for ext in exts where out.hasSuffix(ext) {
      out = String(out.dropLast(ext.count))
      break
    }
    return out
  }
}
