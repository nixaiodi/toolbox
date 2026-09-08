// Copyright 2026 Toolbox. All rights reserved.
//
// ToolboxStorage.swift
// 工具箱统一数据目录解析（F4-3，李工 2026-08-24「存储位置打通」）
//
// 单一存储位置设置（AppSettings.toolboxStorageRoot，空 = 默认）派生全部数据目录：
//   <root>/Clipboard          剪切板历史库（history.db + Images/）
//   <root>/Screenshots        截图保存文件（💾 导出 / 贴图另存）
//   <root>/ScreenshotHistory  截图历史库（index.json + 历史 PNG，F4-4）
// 设置入口唯一：剪切板 tab 的「存储位置」卡片。
// 本类型只做纯路径计算与一次性旧设置键迁移；无任何常驻资源（铁律①）。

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

  /// 剪切板数据目录（history.db 与 Images/ 所在层）
  static var clipboardDirectory: URL { clipboardDirectory(inRoot: root) }

  /// 指定根目录下的剪切板数据目录（迁移计算用）
  static func clipboardDirectory(inRoot rootURL: URL) -> URL {
    rootURL.appendingPathComponent("Clipboard", isDirectory: true)
  }

  /// 截图保存目录（💾 导出的 PNG）
  static var screenshotSaveDirectory: URL { root.appendingPathComponent("Screenshots", isDirectory: true) }

  /// 截图历史库目录（index.json 与历史 PNG）
  static var screenshotHistoryDirectory: URL { root.appendingPathComponent("ScreenshotHistory", isDirectory: true) }

  /// 展示用路径：家目录前缀缩写为 ~（超长时中段截断）
  static func displayPath(_ url: URL, maxCharacters: Int = 64) -> String {
    var path = url.path
    let home = NSHomeDirectory()
    if path.hasPrefix(home) { path = "~" + path.dropFirst(home.count) }
    guard path.count > maxCharacters else { return path }
    let head = maxCharacters / 2 - 1, tail = maxCharacters - head - 1
    return path.prefix(head) + "…" + path.suffix(tail)
  }

  /// 敏感数据目录是否落在常见云同步/网络盘（A-5：全量剪贴板含密码，上云即泄露面）
  static func looksLikeCloudSynced(_ url: URL) -> Bool {
    let path = url.path
    let markers = [
      "/Mobile Documents/",          // iCloud Drive
      "/Library/Mobile Documents/",
      "/CloudDocs/",
      "/Dropbox/",
      "/OneDrive/",
      "/Google Drive/",
      "/Box/",
      "/坚果云",
      "/Nutstore"
    ]
    return markers.contains { path.contains($0) }
  }

  /// 当前数据根是否在云同步路径
  static var rootLooksCloudSynced: Bool { looksLikeCloudSynced(root) }

  // MARK: - 敏感数据权限（A-2：仅属主可读，防多用户/备份旁路）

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

  // MARK: - 一次性旧设置键迁移（SettingsService.init 时调用，幂等）

  /// 旧键 clipboardStoragePath 指向「剪切板目录本身」；新键 toolboxStorageRoot
  /// 指向「工具箱数据根目录」。首次升级时换算语义并搬正物理布局，随后删除旧键。
  static func migrateLegacyClipboardKeyIfNeeded() {
    let defaults = UserDefaults.standard
    guard defaults.object(forKey: AppSettings.clipboardStoragePath) != nil else { return }
    let legacy = defaults.string(forKey: AppSettings.clipboardStoragePath) ?? ""
    defer { defaults.removeObject(forKey: AppSettings.clipboardStoragePath) }
    guard !legacy.isEmpty else { return }   // 旧值为空 = 从未自定义，直接清键

    let fm = FileManager.default
    let legacyURL = URL(fileURLWithPath: legacy, isDirectory: true)

    if legacyURL.lastPathComponent == "Clipboard" {
      // 旧值即剪切板目录：根取其父目录，物理布局不变，零搬运
      defaults.set(legacyURL.deletingLastPathComponent().path, forKey: AppSettings.toolboxStorageRoot)
      Logger.info("存储位置语义升级：根目录 = \(legacyURL.deletingLastPathComponent().path)", module: "ToolboxStorage")
      return
    }

    // 旧值为任意自定义目录：该目录即新根，库文件下移一层到 Clipboard/
    let target = clipboardDirectory(inRoot: legacyURL)
    try? fm.createDirectory(at: target, withIntermediateDirectories: true)
    for suffix in ["history.db", "history.db-wal", "history.db-shm"] {
      let source = legacyURL.appendingPathComponent(suffix)
      let dest = target.appendingPathComponent(suffix)
      if fm.fileExists(atPath: source.path), !fm.fileExists(atPath: dest.path) {
        try? fm.moveItem(at: source, to: dest)
      }
    }
    let images = legacyURL.appendingPathComponent("Images", isDirectory: true)
    let destImages = target.appendingPathComponent("Images", isDirectory: true)
    if fm.fileExists(atPath: images.path), !fm.fileExists(atPath: destImages.path) {
      try? fm.moveItem(at: images, to: destImages)
    }
    defaults.set(legacyURL.path, forKey: AppSettings.toolboxStorageRoot)
    Logger.info("存储位置语义升级：根目录 = \(legacyURL.path)，剪切板库已下移至 Clipboard/", module: "ToolboxStorage")
  }
}
