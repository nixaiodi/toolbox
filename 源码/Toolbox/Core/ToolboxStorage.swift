// Copyright 2026 Toolbox. All rights reserved.
//
// ToolboxStorage.swift
// 工具箱统一数据目录解析（F4-3 起）
//
// 单一存储位置设置（AppSettings.toolboxStorageRoot，空 = 默认）派生数据目录：
//   <root>/Screenshots        截图保存文件（💾 导出）
// 设置入口：截图 tab 的「数据」卡片（只展示与打开，不再支持改路径）。
// 本类型只做纯路径计算；无任何常驻资源（铁律①）。
//
// 2026-10-19：剪切板模块整删，<root>/Clipboard 的路径派生与旧键迁移一并移除。

import Foundation

enum ToolboxStorage {

  // MARK: - 目录解析

  /// 默认数据根目录
  static var defaultRoot: URL {
    let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
      ?? URL(fileURLWithPath: NSHomeDirectory() + "/Library/Application Support", isDirectory: true)
    return base.appendingPathComponent("Toolbox", isDirectory: true)
  }

  /// 当前生效的数据根目录：设置值优先，空 = 默认
  static var root: URL {
    let custom = UserDefaults.standard.string(forKey: AppSettings.toolboxStorageRoot) ?? ""
    return custom.isEmpty ? defaultRoot : URL(fileURLWithPath: custom, isDirectory: true)
  }

  /// 截图保存目录（💾 导出的 PNG）
  static var screenshotSaveDirectory: URL { root.appendingPathComponent("Screenshots", isDirectory: true) }

  /// 晾衣绳剪贴板文件载体目录（独立子目录，不触碰历史遗留旧库）
  static var clipboardDirectory: URL { root.appendingPathComponent("ClipboardLine", isDirectory: true) }

  /// 展示用路径：家目录前缀缩写为 ~（超长时中段截断）
  static func displayPath(_ url: URL, maxCharacters: Int = 64) -> String {
    var path = url.path
    let home = NSHomeDirectory()
    if path.hasPrefix(home) { path = "~" + path.dropFirst(home.count) }
    guard path.count > maxCharacters else { return path }
    let head = maxCharacters / 2 - 1, tail = maxCharacters - head - 1
    return path.prefix(head) + "…" + path.suffix(tail)
  }

  // MARK: - 敏感数据权限（A-2：仅属主可读）

  /// 目录 700 / 文件 600。幂等；失败静默（权限收紧是尽力而为，不阻断业务）。
  static func protectPrivate(_ url: URL, isDirectory: Bool = false) {
    let perms: NSNumber = isDirectory ? 0o700 : 0o600
    try? FileManager.default.setAttributes([.posixPermissions: perms], ofItemAtPath: url.path)
  }

  /// 创建（若不存在）并收紧为 700 的数据目录。
  static func ensureProtectedDirectory(_ url: URL) {
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    protectPrivate(url, isDirectory: true)
  }
}
