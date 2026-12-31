// Copyright 2026 Toolbox. All rights reserved.
//
// JunkCleanerPolicy.swift
// 垃圾清理纯逻辑分类、硬黑名单保护与删除路径校验（无 AppKit 依赖，独立门禁保护）

import Foundation

/// 垃圾清理一级分类
enum JunkCategory: String, CaseIterable, Identifiable, Equatable {
  case updater
  case appCache
  case logs
  case devCache
  case trash

  var id: String { rawValue }

  var title: String {
    switch self {
    case .updater: return "更新残留"
    case .appCache: return "应用缓存"
    case .logs: return "旧日志"
    case .devCache: return "开发缓存"
    case .trash: return "废纸篓"
    }
  }

  var riskLabel: String {
    switch self {
    case .updater, .logs: return "安全"
    case .appCache: return "缓存"
    case .devCache: return "开发缓存"
    case .trash: return "废纸篓"
    }
  }

  var subtitle: String {
    switch self {
    case .updater: return "软件升级后遗留的旧安装包与缓存"
    case .appCache: return "可再生的普通第三方应用临时缓存"
    case .logs: return "超过 7 天的应用诊断与运行日志"
    case .devCache: return "删除后下次构建/运行会重新下载"
    case .trash: return "清空后不可恢复，支持逐项勾选"
    }
  }
}

/// 垃圾清理纯逻辑规则
enum JunkCleanerPolicy {

  /// 绝对禁止扫描或清理的系统/社交/工具箱自身关键词（小写匹配）
  private static let forbiddenExactNames: Set<String> = [
    "com.toolbox.app",
    "toolbox",
    "geoservices",
    "cloudkit",
    "com.apple.safaridownload",
    "safari",
    "keychains",
    "knowledge",
    "passes",
    "callhistorydb",
  ]

  private static let forbiddenSubstrings: [String] = [
    "xinwechat",
    "wechat",
    "wework",
    "enterprisewechat",
    "wxwork",
    "keychain",
    "mobilesync",
    "timemachine",
    "coredata",
    "icloud",
    "familycircle",
    "homekit",
    "healthkit",
  ]

  /// 常见软件更新器下载残留特征（小写子串）
  private static let updaterMarkers: [String] = [
    "-updater",
    "_updater",
    ".shipit",
    "squirrel",
  ]

  /// 位于 ~/Library/Caches 下的开发者/自动化工具缓存（默认不勾选）
  private static let devCacheNames: Set<String> = [
    "ms-playwright",
    "pip",
    "homebrew",
    "cocoapods",
    "node-gyp",
    "typescript",
    "yarnpkg",
    "pnpm",
    "go-build",
    "uv",
    "cargo",
    "gradle",
    "maven",
    "huggingface",
    "torch",
    "whisper",
  ]

  /// 判断某个缓存/日志条目是否命中硬黑名单（宁可漏报，绝不误删核心数据）
  static func isProtectedEntryName(_ name: String) -> Bool {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed != ".", trimmed != ".." else { return true }
    let lower = trimmed.lowercased()

    // 跳过所有苹果系统级缓存（避免破坏系统索引、iCloud、Safari 等）
    if lower.hasPrefix("com.apple.") || lower.hasPrefix("apple.") || lower == "apple" {
      return true
    }
    if lower.hasPrefix("com.toolbox.") {
      return true
    }
    if forbiddenExactNames.contains(lower) {
      return true
    }
    for token in forbiddenSubstrings where lower.contains(token) {
      return true
    }
    return false
  }

  /// 是否识别为更新器下载残留
  static func isUpdaterResidueName(_ name: String) -> Bool {
    let lower = name.lowercased()
    for marker in updaterMarkers where lower.contains(marker) {
      return true
    }
    return false
  }

  /// 是否识别为 ~/Library/Caches 下的开发者缓存
  static func isDevCacheEntryName(_ name: String) -> Bool {
    let lower = name.lowercased()
    return devCacheNames.contains(lower) || lower.hasPrefix("com.apple.dt.")
  }

  /// 对 `~/Library/Caches/<name>` 进行安全分类；返回 nil 表示跳过不纳入扫描
  static func classifyLibraryCacheEntry(name: String) -> JunkCategory? {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed != ".", trimmed != ".." else { return nil }
    // Xcode DerivedData / 开发者工具缓存单独走开发路径逻辑；com.apple.dt.Xcode 不在硬排除内
    let lower = trimmed.lowercased()
    if devCacheNames.contains(lower) {
      return .devCache
    }
    if isProtectedEntryName(trimmed) {
      return nil
    }
    if isUpdaterResidueName(trimmed) {
      return .updater
    }
    return .appCache
  }

  /// 默认是否勾选：仅安全可再生的更新残留、旧日志以及非运行中应用缓存默认勾选
  static func shouldDefaultSelect(category: JunkCategory, isRunning: Bool) -> Bool {
    if isRunning { return false }
    switch category {
    case .updater, .logs, .appCache:
      return true
    case .devCache, .trash:
      return false
    }
  }

  /// 旧日志判定：超过 minAgeDays 天（默认 7 天）视为可清理
  static func isOldLog(modificationDate: Date?, now: Date = Date(), minAgeDays: Double = 7.0) -> Bool {
    guard let modificationDate else { return false }
    return now.timeIntervalSince(modificationDate) >= minAgeDays * 86_400.0
  }

  /// 判断缓存目录名称是否匹配某个正在运行应用的 bundleID 或名称
  static func isEntryMatchingRunningApp(
    entryName: String,
    runningBundleIDs: Set<String>,
    runningAppNames: Set<String>
  ) -> Bool {
    let lower = entryName.lowercased()
    if lower.isEmpty { return false }

    // 1. 直接匹配 bundleIdentifier（含 updater 后缀，如 com.foo.bar.ShipIt）
    for bid in runningBundleIDs {
      let lb = bid.lowercased()
      guard !lb.isEmpty else { continue }
      if lower == lb || lower.hasPrefix(lb + ".") || lower.hasPrefix(lb + "-") {
        return true
      }
      // 去掉常见后缀后匹配最后一个段（例如 com.google.antigravity -> antigravity）
      if let lastSeg = lb.split(separator: ".").last, lastSeg.count >= 4, lower.contains(lastSeg) {
        return true
      }
    }

    // 2. 归一化名字匹配（去空格/短横线/下划线，如 "Prism Browser" <-> "prism-browser"）
    let normEntry = normalizeMatchToken(lower)
    guard normEntry.count >= 3 else { return false }
    for appName in runningAppNames {
      let normApp = normalizeMatchToken(appName.lowercased())
      guard normApp.count >= 3 else { continue }
      if normEntry == normApp || normEntry.hasPrefix(normApp) || normApp.hasPrefix(normEntry) {
        return true
      }
    }
    return false
  }

  private static func normalizeMatchToken(_ text: String) -> String {
    let stripped = text
      .replacingOccurrences(of: "-updater", with: "")
      .replacingOccurrences(of: "_updater", with: "")
      .replacingOccurrences(of: ".shipit", with: "")
    return String(stripped.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
  }

  /// 最终删除前的硬路径白名单校验：仅允许删除允许根目录的**直接或合法子路径**
  static func isSafeDeletionPath(_ rawPath: String, homeDirectory: String) -> Bool {
    guard rawPath.hasPrefix("/"), !rawPath.contains("/../"), !rawPath.hasSuffix("/..") else {
      return false
    }
    let home = (homeDirectory as NSString).standardizingPath
    let path = (rawPath as NSString).standardizingPath
    guard path.hasPrefix("/") else { return false }

    // 允许的「整项可删」固定开发缓存根目录
    let allowedExactDevRoots: Set<String> = [
      home + "/.cache",
      home + "/.npm",
      home + "/Library/Developer/Xcode/DerivedData",
      home + "/Library/Developer/CoreSimulator/Caches",
    ]
    if allowedExactDevRoots.contains(path) {
      return true
    }

    // 允许删除其下子项的根目录（绝不允许删除这些根目录本身！）
    let allowedParentRoots: [String] = [
      home + "/Library/Caches",
      home + "/Library/Logs",
      home + "/.Trash",
      home + "/.cache",
      home + "/.npm",
      home + "/Library/Developer/Xcode/DerivedData",
      home + "/Library/Developer/CoreSimulator/Caches",
    ]

    for parent in allowedParentRoots {
      if path == parent {
        return false
      }
      if path.hasPrefix(parent + "/") {
        let relative = String(path.dropFirst(parent.count + 1))
        guard !relative.isEmpty else { return false }
        let firstComponent = relative.split(separator: "/").first.map(String.init) ?? relative
        // 对于 Caches 与 Logs，第一段仍需过硬黑名单
        if parent == home + "/Library/Caches" || parent == home + "/Library/Logs" {
          if isProtectedEntryName(firstComponent) {
            return false
          }
        }
        return true
      }
    }
    return false
  }

  /// 精简路径展示（把用户主目录前缀替换为 `~`）
  static func compactDisplayPath(_ path: String, homeDirectory: String) -> String {
    if path == homeDirectory { return "~" }
    if path.hasPrefix(homeDirectory + "/") {
      return "~" + path.dropFirst(homeDirectory.count)
    }
    return path
  }
}
