// Copyright 2026 Toolbox. All rights reserved.
//
// Logger.swift
// 工具箱 统一日志系统
//
// 功能：
// - 双输出：os.Logger (Console.app) + 文件日志
// - 结构化格式：时间戳 | 级别 | 模块 | 消息，便于解析和过滤
// - 日志轮转：单文件超过 2MB 自动归档，保留最近 3 个归档
// - 会话分隔：每次启动写入分隔线，便于定位当次运行
// - 线程安全：串行队列 + 缓存 DateFormatter

import Foundation
import os.log

enum Logger {

  // MARK: - 日志级别

  enum Level: Int, Comparable {
    case debug = 0
    case info = 1
    case warning = 2
    case error = 3

    static func < (lhs: Level, rhs: Level) -> Bool {
      lhs.rawValue < rhs.rawValue
    }
  }

  // MARK: - 配置

  private static let subsystem = "com.toolbox.app"
  private static let osLogger = os.Logger(subsystem: subsystem, category: "General")

  /// 最低日志级别：Debug 构建记录所有级别，Release 构建只记录 INFO 及以上
  #if DEBUG
  static let minimumLevel: Level = .debug
  #else
  static let minimumLevel: Level = .info
  #endif

  /// 单文件最大字节数（2MB）
  private static let maxFileSize: UInt64 = 2 * 1024 * 1024
  /// 归档文件保留数量
  private static let maxArchives: Int = 3

  private static let logDir: URL? = {
    let dir = URL(fileURLWithPath: NSHomeDirectory())
      .appendingPathComponent("Library/Logs/Toolbox")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    // A-2：日志可能含窗口标题等元数据，目录 700
    try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
    return dir
  }()

  private static let logFileURL: URL? = logDir?.appendingPathComponent("debug.log")

  private static let logQueue = DispatchQueue(label: "com.toolbox.app.logger", qos: .utility)

  /// 缓存 DateFormatter，避免重复创建
  private static let fileDateFormatter: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
    f.locale = Locale(identifier: "en_US_POSIX")
    return f
  }()

  private static let archiveDateFormatter: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "yyyyMMdd_HHmmss"
    f.locale = Locale(identifier: "en_US_POSIX")
    return f
  }()

  // MARK: - 会话标记

  /// 标记一次新启动，在日志中写入分隔线
  static func markSessionStart() {
    // A-2：旧版创建的 debug.log 可能仍是 0644，启动时补一次收紧
    if let url = logFileURL, FileManager.default.fileExists(atPath: url.path) {
      protectLogFile(url)
    }
    guard let url = logFileURL else { return }
    ensureLogDirectory()
    rotateIfNeeded()
    logQueue.sync {
      let separator = """

      ════════════════════════════════════════════════════════════════
      ▶ 新会话启动  \(fileDateFormatter.string(from: Date()))
      ════════════════════════════════════════════════════════════════

      """
      if let data = separator.data(using: .utf8) {
        appendData(data, to: url)
      }
    }
  }

  // MARK: - 公开日志方法

  static func debug(_ message: String, module: String = "General") {
    guard minimumLevel <= .debug else { return }
    osLogger.debug("🔍 [\(module, privacy: .public)] \(message, privacy: .public)")
    writeToFile(level: "DEBUG", module: module, message: message)
  }

  static func info(_ message: String, module: String = "General") {
    guard minimumLevel <= .info else { return }
    osLogger.info("📢 [\(module, privacy: .public)] \(message, privacy: .public)")
    writeToFile(level: "INFO", module: module, message: message)
  }

  static func warning(_ message: String, module: String = "General") {
    guard minimumLevel <= .warning else { return }
    osLogger.warning("⚠️ [\(module, privacy: .public)] \(message, privacy: .public)")
    writeToFile(level: "WARN", module: module, message: message)
  }

  static func error(_ message: String, module: String = "General") {
    osLogger.error("❌ [\(module, privacy: .public)] \(message, privacy: .public)")
    writeToFile(level: "ERROR", module: module, message: message)
  }

  // MARK: - 文件写入

  /// 结构化写入：时间戳 | 级别 | 模块 | 消息
  private static func writeToFile(level: String, module: String, message: String) {
    guard let url = logFileURL else { return }
    logQueue.async {
      let timestamp = fileDateFormatter.string(from: Date())
      let line = "\(timestamp) | \(level.pad(to: 5)) | \(module.pad(to: 16)) | \(message)\n"
      if let data = line.data(using: .utf8) {
        if !FileManager.default.fileExists(atPath: url.path) {
          ensureLogDirectory()
          try? data.write(to: url, options: .atomic)
          protectLogFile(url)
        } else {
          appendData(data, to: url)
        }
      }
    }
  }

  /// 确保日志目录存在。目录可能被系统清理工具整目录删除；删除后所有
  /// `try?` 写入都会静默失败，诊断将完全失去依据，所以写前必须自愈。
  private static func ensureLogDirectory() {
    guard let dir = logDir else { return }
    var isDir: ObjCBool = false
    if FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue {
      try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
      if let url = logFileURL, FileManager.default.fileExists(atPath: url.path) {
        protectLogFile(url)
      }
      return
    }
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
  }

  /// 日志文件 600（A-2）。写路径首次创建与轮转归档后各调用一次。
  private static func protectLogFile(_ url: URL) {
    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
  }

  // MARK: - 日志轮转

  /// 检查当前日志文件大小，超过阈值则归档
  private static func rotateIfNeeded() {
    guard let url = logFileURL else { return }
    logQueue.sync {
      rotateIfNeededSync(url: url)
    }
  }

  /// 同步执行轮转（需在 logQueue 中调用，或独立调用）
  private static func rotateIfNeededSync(url: URL) {
    guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
          let size = attrs[.size] as? UInt64,
          size >= maxFileSize else { return }

    let archiveName = "debug_\(archiveDateFormatter.string(from: Date())).log"
    guard let dir = logDir else { return }
    let archiveURL = dir.appendingPathComponent(archiveName)

    try? FileManager.default.moveItem(at: url, to: archiveURL)
    protectLogFile(archiveURL)
    cleanOldArchives()
  }

  /// 清理过期归档，只保留最新的 maxArchives 个
  private static func cleanOldArchives() {
    guard let dir = logDir else { return }
    guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.creationDateKey]) else { return }

    let archives = files
      .filter { $0.lastPathComponent.hasPrefix("debug_") && $0.pathExtension == "log" }
      .sorted(by: { (a: URL, b: URL) -> Bool in
        let dateA = (try? a.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
        let dateB = (try? b.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
        return dateA > dateB
      })

    for (index, file) in archives.enumerated() where index >= maxArchives {
      try? FileManager.default.removeItem(at: file)
    }
  }

  // MARK: - 底层工具

  private static func appendData(_ data: Data, to url: URL) {
    if let handle = try? FileHandle(forWritingTo: url) {
      handle.seekToEndOfFile()
      handle.write(data)
      handle.closeFile()
    }
  }
}

// MARK: - 辅助扩展

private extension String {
  /// 右填充空格到指定宽度，保持日志列对齐
  func pad(to width: Int) -> String {
    if self.count >= width { return self }
    return self + String(repeating: " ", count: width - self.count)
  }
}
