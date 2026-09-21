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

// BUG-2c（2026-09-20）：旧键迁移必须改写库内绝对路径，否则老图片全部"丢失"。
// 库内 items.file_path 是绝对路径，搬库不改写 = 面板点开一律「图片已丢失」。
import SQLite3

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
  ///
  /// ⚠ BUG-2c（2026-09-20）修复三处：
  /// 1. **搬库必须同步改写 `items.file_path`**：库里存的是绝对路径，只 move 文件
  ///    不改写，历史图片点开全是「图片已丢失」（对比 `ClipboardStore.migrate(to:)`
  ///    的正确做法——它一直有这段 UPDATE）。
  /// 2. **改写必须发生在搬运之前**：若先 move 再改写而改写失败，库会停在新目录、
  ///    路径却指向旧目录，反而制造新损坏。
  /// 3. **旧键只在真正成功后才删**：原实现的 `defer` 无条件删除，搬运失败也删，
  ///    于是源数据还在、键已丢 → 下次启动不再重试，用户永久看不到历史。
  static func migrateLegacyClipboardKeyIfNeeded() {
    let defaults = UserDefaults.standard
    guard defaults.object(forKey: AppSettings.clipboardStoragePath) != nil else { return }
    let legacy = defaults.string(forKey: AppSettings.clipboardStoragePath) ?? ""

    let fm = FileManager.default
    let legacyURL = URL(fileURLWithPath: legacy, isDirectory: true)

    // 分支 A：旧值即剪切板目录，零搬运 —— 无数据搬迁，直接换算语义并清键
    if !legacy.isEmpty, legacyURL.lastPathComponent == "Clipboard" {
      defaults.set(legacyURL.deletingLastPathComponent().path, forKey: AppSettings.toolboxStorageRoot)
      defaults.removeObject(forKey: AppSettings.clipboardStoragePath)
      Logger.info("存储位置语义升级：根目录 = \(legacyURL.deletingLastPathComponent().path)", module: "ToolboxStorage")
      return
    }

    // 分支 B：旧值为任意自定义目录 → 该目录即新根，库文件下移一层到 Clipboard/
    // 分支 C：旧值为空（从未自定义）→ 只需清键，不动任何文件
    guard !legacy.isEmpty else {
      defaults.removeObject(forKey: AppSettings.clipboardStoragePath)
      return
    }

    let target = clipboardDirectory(inRoot: legacyURL)
    try? fm.createDirectory(at: target, withIntermediateDirectories: true)

    // 第 1 步：把库内绝对路径改写为目标目录（此刻库还在旧位置，开库、改写、关库）
    rewriteImagePathPrefix(inDatabase: legacyURL.appendingPathComponent("history.db").path,
                           from: legacyURL.path, to: target.path)

    // 第 2 步：搬运库文件与图片目录；任一失败即视为本次迁移未完成
    var allMoved = true
    for suffix in ["history.db", "history.db-wal", "history.db-shm"] {
      let source = legacyURL.appendingPathComponent(suffix)
      let dest = target.appendingPathComponent(suffix)
      if fm.fileExists(atPath: source.path) {
        if fm.fileExists(atPath: dest.path) {
          continue   // 已在目标位置（上次迁移已搬过）→ 视为完成
        }
        do {
          try fm.moveItem(at: source, to: dest)
        } catch {
          allMoved = false
          Logger.warning("剪切板库文件搬运失败 \(suffix): \(error.localizedDescription)", module: "ToolboxStorage")
        }
      }
    }
    let images = legacyURL.appendingPathComponent("Images", isDirectory: true)
    let destImages = target.appendingPathComponent("Images", isDirectory: true)
    if fm.fileExists(atPath: images.path), !fm.fileExists(atPath: destImages.path) {
      do {
        try fm.moveItem(at: images, to: destImages)
      } catch {
        allMoved = false
        Logger.warning("剪切板图片目录搬运失败: \(error.localizedDescription)", module: "ToolboxStorage")
      }
    }

    guard allMoved else {
      // 保留旧键：下次启动重试。宁可不升级语义，也不能让用户的历史静默消失。
      Logger.error("剪切板存储迁移未完成，保留旧键以便下次启动重试（用户数据未丢失）", module: "ToolboxStorage")
      return
    }

    defaults.set(legacyURL.path, forKey: AppSettings.toolboxStorageRoot)
    defaults.removeObject(forKey: AppSettings.clipboardStoragePath)
    Logger.info("存储位置语义升级：根目录 = \(legacyURL.path)，剪切板库已下移至 Clipboard/（库内图片路径已同步改写）", module: "ToolboxStorage")
  }

  /// 把 `items.file_path` 中以 `oldPrefix` 开头的绝对路径整体改写为 `newPrefix`。
  ///
  /// 只在库文件存在时动作；打开/改写失败一律只记日志不抛错——迁移是尽力而为的
  /// 兼容路径，绝不能因为库暂时打不开就让设置初始化失败。
  /// SQL 语义与 `ClipboardStore.migrate(to:)` 第 6 步保持完全一致（同一套写法）。
  private static func rewriteImagePathPrefix(inDatabase dbPath: String, from oldPrefix: String, to newPrefix: String) {
    guard FileManager.default.fileExists(atPath: dbPath) else { return }

    var handle: OpaquePointer?
    guard sqlite3_open(dbPath, &handle) == SQLITE_OK, let handle else {
      Logger.warning("旧键迁移：无法打开剪切板库以改写图片路径（跳过改写）", module: "ToolboxStorage")
      sqlite3_close(handle)
      return
    }
    defer { sqlite3_close(handle) }

    // 库可能来自更早的开发版：items 表不存在时 prepare 会失败，静默跳过即可
    let sql = "UPDATE items SET file_path = ?1 || substr(file_path, length(?2) + 1) "
      + "WHERE file_path IS NOT NULL AND substr(file_path, 1, length(?2)) = ?2"
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
      Logger.warning("旧键迁移：items 表改写语句预编译失败（跳过改写，库结构可能来自旧开发版）", module: "ToolboxStorage")
      sqlite3_finalize(stmt)
      return
    }
    defer { sqlite3_finalize(stmt) }

    let transient = unsafeBitCast(OpaquePointer(bitPattern: -1), to: sqlite3_destructor_type.self)
    sqlite3_bind_text(stmt, 1, newPrefix, -1, transient)
    sqlite3_bind_text(stmt, 2, oldPrefix, -1, transient)
    let rc = sqlite3_step(stmt)
    if rc != SQLITE_DONE {
      Logger.warning("旧键迁移：图片路径改写未成功（rc=\(rc)）", module: "ToolboxStorage")
    } else {
      let changed = sqlite3_changes(handle)
      if changed > 0 {
        Logger.info("旧键迁移：已改写 \(changed) 条记录的图片路径", module: "ToolboxStorage")
      }
    }
  }
}
