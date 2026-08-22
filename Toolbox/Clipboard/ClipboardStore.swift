// Copyright 2026 Toolbox. All rights reserved.
//
// ClipboardStore.swift
// 剪切板历史持久化存储（SQLite WAL，F1）
//
// 设计要点（源自 25 个开源项目调研结论）：
// - WAL + synchronous=NORMAL：写入只在用户复制瞬间发生，空闲零 IO
// - content_hash 去重：命中则更新时间戳置顶，不插新行
// - 图片按内容哈希落盘，库内只存路径
// - 清理不单独开定时器：由 ClipboardMonitor 轮询节拍车触发

import Foundation
import SQLite3
import CryptoKit

/// 剪切板历史存储
final class ClipboardStore {

  // MARK: - Errors

  enum StoreError: Error {
    case openFailed(String)
    case execFailed(String)
  }

  // MARK: - Private Properties

  private var db: OpaquePointer?
  private let queue = DispatchQueue(label: "com.toolbox.app.clipboard.store", qos: .utility)
  private static let transient = unsafeBitCast(OpaquePointer(bitPattern: -1), to: sqlite3_destructor_type.self)

  /// 图片落盘根目录
  private let imagesDirectory: URL

  /// 是否已成功打开（线程安全的同步读取）
  var isOpen: Bool {
    queue.sync { _isOpen }
  }
  private var _isOpen = false

  // MARK: - Initialization

  init() {
    let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
      .appendingPathComponent("Toolbox/Clipboard", isDirectory: true)
    let dbDir = base ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support/Toolbox/Clipboard")
    imagesDirectory = dbDir.appendingPathComponent("Images", isDirectory: true)

    try? FileManager.default.createDirectory(at: imagesDirectory, withIntermediateDirectories: true)

    open()
  }

  deinit {
    close()
  }

  /// 打开数据库（幂等：已打开时为空操作）。功能关闭会 close，重新开启必须重开。
  func open() {
    queue.sync {
      guard db == nil else { return }

      var handle: OpaquePointer?
      let path = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
        .appendingPathComponent("Toolbox/Clipboard/history.db").path ?? "history.db(路径解析失败)"
      let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
      guard sqlite3_open_v2(path, &handle, flags, nil) == SQLITE_OK, let opened = handle else {
        let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown"
        Logger.error("剪切板数据库打开失败: \(message)", module: "ClipboardStore")
        db = nil
        return
      }
      db = opened

      // 能耗与可靠性相关 PRAGMA：WAL 降低写放大；NORMAL 同步级别在 WAL 下安全且省 IO
      exec("PRAGMA journal_mode=WAL;")
      exec("PRAGMA synchronous=NORMAL;")
      exec("PRAGMA busy_timeout=3000;")
      exec("""
        CREATE TABLE IF NOT EXISTS items (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          category INTEGER NOT NULL,
          content_hash TEXT NOT NULL UNIQUE,
          preview TEXT NOT NULL,
          full_text TEXT,
          file_path TEXT,
          byte_size INTEGER NOT NULL DEFAULT 0,
          source_app TEXT,
          created_at REAL NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_items_created ON items(created_at DESC);
        CREATE INDEX IF NOT EXISTS idx_items_category ON items(category, created_at DESC);
      """)
      _isOpen = true
      Logger.info("剪切板数据库就绪: \(path)", module: "ClipboardStore")
    }
  }

  /// 关闭数据库连接（功能开关关闭时调用，释放资源）
  func close() {
    queue.sync {
      guard let handle = db else { return }
      sqlite3_close_v2(handle)
      db = nil
      _isOpen = false
    }
  }

  // MARK: - 写入（去重合并）

  /// 插入或合并一条记录。哈希命中时仅更新时间戳置顶。
  /// - Parameters:
  ///   - fullText: 完整文本内容（写回剪贴板用），非文本类传 nil
  ///   - completion: 主队列回调，返回合并后的条目（含最终 id/时间）
  func insert(
    category: ClipboardItem.Category,
    contentHash: String,
    preview: String,
    fullText: String?,
    imagePath: String?,
    byteSize: Int,
    sourceApp: String?,
    completion: ((ClipboardItem?) -> Void)? = nil
  ) {
    queue.async { [weak self] in
      guard let self, let handle = self.db else {
        self?.mainCallback(completion, with: nil)
        return
      }

      let now = Date().timeIntervalSince1970
      let sql = """
        INSERT INTO items (category, content_hash, preview, full_text, file_path, byte_size, source_app, created_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(content_hash) DO UPDATE SET
          created_at = excluded.created_at,
          preview = excluded.preview,
          full_text = excluded.full_text
      """
      var stmt: OpaquePointer?
      guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
        Logger.error("剪切板插入预编译失败: \(String(cString: sqlite3_errmsg(handle)))", module: "ClipboardStore")
        self.mainCallback(completion, with: nil)
        return
      }
      defer { sqlite3_finalize(stmt) }

      sqlite3_bind_int(stmt, 1, Int32(category.rawValue))
      sqlite3_bind_text(stmt, 2, contentHash, -1, Self.transient)
      sqlite3_bind_text(stmt, 3, preview, -1, Self.transient)
      if let fullText {
        sqlite3_bind_text(stmt, 4, fullText, -1, Self.transient)
      } else {
        sqlite3_bind_null(stmt, 4)
      }
      if let imagePath {
        sqlite3_bind_text(stmt, 5, imagePath, -1, Self.transient)
      } else {
        sqlite3_bind_null(stmt, 5)
      }
      sqlite3_bind_int64(stmt, 6, Int64(byteSize))
      if let sourceApp {
        sqlite3_bind_text(stmt, 7, sourceApp, -1, Self.transient)
      } else {
        sqlite3_bind_null(stmt, 7)
      }
      sqlite3_bind_double(stmt, 8, now)

      guard sqlite3_step(stmt) == SQLITE_DONE else {
        Logger.error("剪切板插入失败: \(String(cString: sqlite3_errmsg(handle)))", module: "ClipboardStore")
        self.mainCallback(completion, with: nil)
        return
      }

      // 取合并后的真实行（upsert 命中去重时 id 为旧行）
      var rowId: Int64 = 0
      var createdAt = now
      var selectStmt: OpaquePointer?
      if sqlite3_prepare_v2(handle, "SELECT id, created_at FROM items WHERE content_hash = ?", -1, &selectStmt, nil) == SQLITE_OK {
        sqlite3_bind_text(selectStmt, 1, contentHash, -1, Self.transient)
        if sqlite3_step(selectStmt) == SQLITE_ROW {
          rowId = sqlite3_column_int64(selectStmt, 0)
          createdAt = sqlite3_column_double(selectStmt, 1)
        }
        sqlite3_finalize(selectStmt)
      }

      let item = ClipboardItem(
        id: rowId,
        category: category,
        preview: preview,
        fullText: fullText,
        imagePath: imagePath,
        byteSize: byteSize,
        sourceApp: sourceApp,
        createdAt: Date(timeIntervalSince1970: createdAt),
        contentHash: contentHash
      )
      self.mainCallback(completion, with: item)
    }
  }

  // MARK: - 查询

  /// 按分类拉取历史（category 传 nil 表示全部）
  func fetch(category: ClipboardItem.Category?, limit: Int, completion: @escaping ([ClipboardItem]) -> Void) {
    queue.async { [weak self] in
      guard let self, let handle = self.db else {
        DispatchQueue.main.async { completion([]) }
        return
      }

      let sql: String
      if category != nil {
        sql = "SELECT id, category, preview, full_text, file_path, byte_size, source_app, created_at, content_hash FROM items WHERE category = ? ORDER BY created_at DESC LIMIT ?"
      } else {
        sql = "SELECT id, category, preview, full_text, file_path, byte_size, source_app, created_at, content_hash FROM items ORDER BY created_at DESC LIMIT ?"
      }

      var stmt: OpaquePointer?
      guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
        DispatchQueue.main.async { completion([]) }
        return
      }
      defer { sqlite3_finalize(stmt) }

      var index: Int32 = 1
      if let category {
        sqlite3_bind_int(stmt, index, Int32(category.rawValue))
        index += 1
      }
      sqlite3_bind_int(stmt, index, Int32(limit))

      var results: [ClipboardItem] = []
      while sqlite3_step(stmt) == SQLITE_ROW {
        let id = sqlite3_column_int64(stmt, 0)
        let rawCategory = sqlite3_column_int(stmt, 1)
        let preview = self.text(stmt, 2)
        let fullText = sqlite3_column_type(stmt, 3) == SQLITE_NULL ? nil : self.text(stmt, 3)
        let filePath = sqlite3_column_type(stmt, 4) == SQLITE_NULL ? nil : self.text(stmt, 4)
        let byteSize = Int(sqlite3_column_int64(stmt, 5))
        let sourceApp = sqlite3_column_type(stmt, 6) == SQLITE_NULL ? nil : self.text(stmt, 6)
        let createdAt = sqlite3_column_double(stmt, 7)
        let hash = self.text(stmt, 8)

        let resolvedCategory = ClipboardItem.Category(rawValue: Int(rawCategory)) ?? .text
        results.append(
          ClipboardItem(
            id: id,
            category: resolvedCategory,
            preview: preview,
            fullText: fullText,
            imagePath: filePath,
            byteSize: byteSize,
            sourceApp: sourceApp,
            createdAt: Date(timeIntervalSince1970: createdAt),
            contentHash: hash
          )
        )
      }

      DispatchQueue.main.async { completion(results) }
    }
  }

  // MARK: - 清理（由 Monitor 轮询节拍车驱动，无独立定时器）

  /// 执行保留期清理 + 条数上限裁剪 + WAL checkpoint。retentionDays=0 表示不按时间清理。
  func enforceRetention(retentionDays: Int, maxItems: Int) {
    queue.async { [weak self] in
      guard let self, let handle = self.db else { return }

      if retentionDays > 0 {
        let cutoff = Date().addingTimeInterval(-Double(retentionDays) * 86_400).timeIntervalSince1970
        self.collectAndDelete(handle: handle, whereSQL: "WHERE created_at < ?", bindCutoff: cutoff)
      }

      // 条数上限：只删最旧的未置顶记录（本版本无置顶，即直接按数量裁剪）
      var countStmt: OpaquePointer?
      var total = 0
      if sqlite3_prepare_v2(handle, "SELECT COUNT(*) FROM items", -1, &countStmt, nil) == SQLITE_OK {
        if sqlite3_step(countStmt) == SQLITE_ROW {
          total = Int(sqlite3_column_int64(countStmt, 0))
        }
        sqlite3_finalize(countStmt)
      }
      if total > maxItems {
        self.collectAndDelete(handle: handle, whereSQL: nil, keepNewest: maxItems)
      }

      // 空闲期顺手做 WAL checkpoint，把维护 IO 挪到低频路径（学 Deck）
      _ = Self.execSync(handle, "PRAGMA wal_checkpoint(TRUNCATE);")
    }
  }

  /// 立即清空全部历史（含图片文件）
  func clearAll(completion: (() -> Void)? = nil) {
    queue.async { [weak self] in
      guard let self else {
        DispatchQueue.main.async { completion?() }
        return
      }
      guard let handle = self.db else {
        DispatchQueue.main.async { completion?() }
        return
      }
      // 先收集图片路径再删行，最后删文件
      var imagePaths: [String] = []
      var stmt: OpaquePointer?
      if sqlite3_prepare_v2(handle, "SELECT file_path FROM items WHERE file_path IS NOT NULL", -1, &stmt, nil) == SQLITE_OK {
        while sqlite3_step(stmt) == SQLITE_ROW {
          imagePaths.append(self.text(stmt, 0))
        }
        sqlite3_finalize(stmt)
      }
      _ = Self.execSync(handle, "DELETE FROM items")
      for path in imagePaths {
        try? FileManager.default.removeItem(atPath: path)
      }
      Logger.info("剪切板历史已清空", module: "ClipboardStore")
      DispatchQueue.main.async { completion?() }
    }
  }

  // MARK: - 图片落盘

  /// 把图片字节以内容寻址方式写入磁盘（<hash前2位>/<hash>.png 分片目录），返回绝对路径
  func saveImage(_ data: Data, hash: String) -> String? {
    let prefix = String(hash.prefix(2))
    let dir = imagesDirectory.appendingPathComponent(prefix, isDirectory: true)
    do {
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      let url = dir.appendingPathComponent("\(hash).png")
      try data.write(to: url, options: .atomic)
      return url.path
    } catch {
      Logger.error("剪切板图片落盘失败: \(error.localizedDescription)", module: "ClipboardStore")
      return nil
    }
  }

  // MARK: - Private Helpers

  private func mainCallback<T>(_ completion: ((T) -> Void)?, with value: T) {
    guard let completion else { return }
    DispatchQueue.main.async { completion(value) }
  }

  private func text(_ stmt: OpaquePointer?, _ column: Int32) -> String {
    guard let cString = sqlite3_column_text(stmt, column) else { return "" }
    return String(cString: cString)
  }

  /// 删除语句执行：带条件删除（保留期）或保留最新 N 条的数量裁剪
  private func collectAndDelete(
    handle: OpaquePointer,
    whereSQL: String?,
    bindCutoff: Double? = nil,
    keepNewest: Int? = nil
  ) {
    var imagePaths: [String] = []
    var selectSQL: String
    if let whereSQL {
      selectSQL = "SELECT file_path FROM items WHERE file_path IS NOT NULL AND id IN (SELECT id FROM items \(whereSQL))"
    } else {
      selectSQL = "SELECT file_path FROM items WHERE file_path IS NOT NULL AND id IN (SELECT id FROM items ORDER BY created_at DESC LIMIT -1 OFFSET ?)"
    }
    var selectStmt: OpaquePointer?
    if sqlite3_prepare_v2(handle, selectSQL, -1, &selectStmt, nil) == SQLITE_OK {
      if let cutoff = bindCutoff {
        sqlite3_bind_double(selectStmt, 1, cutoff)
      } else if let keep = keepNewest {
        sqlite3_bind_int64(selectStmt, 1, Int64(keep))
      }
      while sqlite3_step(selectStmt) == SQLITE_ROW {
        imagePaths.append(text(selectStmt, 0))
      }
      sqlite3_finalize(selectStmt)
    }

    var deleteStmt: OpaquePointer?
    var deleteSQL: String
    if let whereSQL {
      deleteSQL = "DELETE FROM items WHERE id IN (SELECT id FROM items \(whereSQL))"
    } else {
      deleteSQL = "DELETE FROM items WHERE id IN (SELECT id FROM items ORDER BY created_at DESC LIMIT -1 OFFSET ?)"
    }
    if sqlite3_prepare_v2(handle, deleteSQL, -1, &deleteStmt, nil) == SQLITE_OK {
      if let cutoff = bindCutoff {
        sqlite3_bind_double(deleteStmt, 1, cutoff)
      } else if let keep = keepNewest {
        sqlite3_bind_int64(deleteStmt, 1, Int64(keep))
      }
      if sqlite3_step(deleteStmt) == SQLITE_DONE {
        for path in imagePaths {
          try? FileManager.default.removeItem(atPath: path)
        }
        if !imagePaths.isEmpty {
          Logger.info("剪切板清理: 删除 \(imagePaths.count) 条含图记录", module: "ClipboardStore")
        }
      }
      sqlite3_finalize(deleteStmt)
    }
  }

  @discardableResult
  private func exec(_ sql: String) -> Bool {
    guard let handle = db else { return false }
    return Self.execSync(handle, sql)
  }

  private static func execSync(_ handle: OpaquePointer, _ sql: String) -> Bool {
    var error: UnsafeMutablePointer<CChar>?
    guard sqlite3_exec(handle, sql, nil, nil, &error) == SQLITE_OK else {
      let message = error.map { String(cString: $0) } ?? "unknown"
      if let error { sqlite3_free(error) }
      Logger.error("剪切板 SQL 执行失败: \(message) (\(sql.prefix(60)))", module: "ClipboardStore")
      return false
    }
    return true
  }
}

/// 内容哈希工具（SHA-256 十六进制）
enum ClipboardHashing {
  static func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }
}
