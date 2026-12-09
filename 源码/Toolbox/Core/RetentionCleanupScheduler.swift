// Copyright 2026 Toolbox. All rights reserved.
//
// RetentionCleanupScheduler.swift
// 共用定时清理协调器与文件目录清理执行器（剪贴板与截图共用）
//
// 能耗纪律（R1）：
// - 零常驻 Timer，完全事件驱动（模块启动、配置变更、系统唤醒/亮屏、跨天通知及业务交互节流检查）。
// - 仅当至少一个业务域开启了非 `.never` 的清理周期时，才向 WorkspaceLifecycleHub 申请租约；
//   所有域设为「不清理」或注销后，租约归零自动卸掉全部系统观察者（后台 0 唤醒）。

import Foundation

/// 共用定时清理协调器（主线程访问）
final class RetentionCleanupCoordinator {

  static let shared = RetentionCleanupCoordinator()

  private struct DomainTask {
    var period: RetentionCleanupPeriod
    var lastSweepAt: Date?
    let sweep: (RetentionCleanupPeriod) -> Void
  }

  private var tasks: [String: DomainTask] = [:]
  private var dayChangeObserver: NSObjectProtocol?
  private var isObservingSleepWake = false

  private static let fileIOQueue = DispatchQueue(label: "com.toolbox.retention.io", qos: .utility)

  private init() {}

  // MARK: - 域注册与周期管理

  /// 注册或刷新一个需要定时清理的业务域（如 `"clipboard"` / `"screenshot"`）
  func register(
    domain: String,
    period: RetentionCleanupPeriod,
    runImmediatelyIfActive: Bool = true,
    sweep: @escaping (RetentionCleanupPeriod) -> Void
  ) {
    assertMainThread()
    let prevLastSweep = tasks[domain]?.lastSweepAt
    tasks[domain] = DomainTask(period: period, lastSweepAt: prevLastSweep, sweep: sweep)
    syncObserversIfNeeded()
    if runImmediatelyIfActive && period != .never {
      triggerIfNeeded(domain: domain, force: true)
    }
  }

  /// 更新指定业务域的保留周期；开启或调整后若激活则立即执行一次清理
  func updatePeriod(
    domain: String,
    period: RetentionCleanupPeriod,
    forceRun: Bool = true
  ) {
    assertMainThread()
    guard var task = tasks[domain] else { return }
    task.period = period
    tasks[domain] = task
    syncObserversIfNeeded()
    if period != .never {
      triggerIfNeeded(domain: domain, force: forceRun)
    }
  }

  /// 注销指定业务域（模块关闭或暂停时调用；所有域均空闲后自动释放系统通知租约）
  func unregister(domain: String) {
    assertMainThread()
    tasks.removeValue(forKey: domain)
    syncObserversIfNeeded()
  }

  /// 按节流规则尝试触发指定业务域的清理
  func triggerIfNeeded(domain: String, force: Bool = false, now: Date = Date()) {
    assertMainThread()
    guard var task = tasks[domain] else { return }
    guard RetentionCleanupPolicy.shouldRunSweep(
      period: task.period,
      lastSweepAt: task.lastSweepAt,
      now: now,
      force: force
    ) else {
      return
    }
    task.lastSweepAt = now
    tasks[domain] = task
    task.sweep(task.period)
  }

  /// 按节流规则触发所有已开启定时清理的业务域
  func triggerAllActive(force: Bool = false, now: Date = Date()) {
    assertMainThread()
    for domain in Array(tasks.keys) {
      triggerIfNeeded(domain: domain, force: force, now: now)
    }
  }

  // MARK: - 共用文件目录清理执行器（后台串行 IO 队列）

  /// 清理指定目录下超过保留期限的普通文件（跳过隐藏文件、子目录与符号链接）
  static func pruneFiles(
    in directory: URL,
    allowedExtensions: Set<String>?,
    period: RetentionCleanupPeriod,
    now: Date = Date(),
    completion: ((Int) -> Void)? = nil
  ) {
    guard period != .never else {
      completion?(0)
      return
    }
    let normalizedExts = allowedExtensions.map { Set($0.map { $0.lowercased() }) }

    fileIOQueue.async {
      let fm = FileManager.default
      let resourceKeys: Set<URLResourceKey> = [
        .isRegularFileKey,
        .isSymbolicLinkKey,
        .creationDateKey,
        .contentModificationDateKey,
      ]
      guard let urls = try? fm.contentsOfDirectory(
        at: directory,
        includingPropertiesForKeys: Array(resourceKeys),
        options: [.skipsSubdirectoryDescendants]
      ) else {
        DispatchQueue.main.async { completion?(0) }
        return
      }

      var entries: [RetentionCleanupEntry<URL>] = []
      entries.reserveCapacity(urls.count)
      for url in urls {
        let fileName = url.lastPathComponent
        if fileName.hasPrefix(".") { continue }
        if let normalizedExts, !normalizedExts.contains(url.pathExtension.lowercased()) {
          continue
        }
        guard let values = try? url.resourceValues(forKeys: resourceKeys),
              values.isRegularFile == true,
              values.isSymbolicLink != true else {
          continue
        }
        // 缺少日期属性时保守视为当前时间，避免误删无元数据文件
        let timestamp = values.creationDate ?? values.contentModificationDate ?? now
        entries.append(RetentionCleanupEntry(id: url, timestamp: timestamp))
      }

      let expired = RetentionCleanupPolicy.expiredIDs(entries: entries, period: period, now: now)
      var deletedCount = 0
      for url in expired {
        do {
          try fm.removeItem(at: url)
          deletedCount += 1
        } catch {
          Logger.warning("定时清理文件失败(\(url.lastPathComponent)): \(error.localizedDescription)", module: "Storage")
        }
      }

      if let completion {
        DispatchQueue.main.async {
          completion(deletedCount)
        }
      }
    }
  }

  // MARK: - 按需挂载 / 释放系统通知观察者

  private func assertMainThread() {
    precondition(Thread.isMainThread, "RetentionCleanupCoordinator must be accessed on main thread")
  }

  private func syncObserversIfNeeded() {
    let needsObservers = tasks.values.contains { $0.period != .never }
    if needsObservers {
      installObserversIfNeeded()
    } else {
      removeObservers()
    }
  }

  private func installObserversIfNeeded() {
    if !isObservingSleepWake {
      isObservingSleepWake = true
      WorkspaceLifecycleHub.shared.acquireSleepWake(
        owner: "retention.cleanup",
        onDidWake: { [weak self] in
          self?.triggerAllActive(force: false)
        },
        onScreensDidWake: { [weak self] in
          self?.triggerAllActive(force: false)
        }
      )
    }

    if dayChangeObserver == nil {
      dayChangeObserver = NotificationCenter.default.addObserver(
        forName: .NSCalendarDayChanged,
        object: nil,
        queue: .main
      ) { [weak self] _ in
        self?.triggerAllActive(force: false)
      }
    }
  }

  private func removeObservers() {
    if isObservingSleepWake {
      isObservingSleepWake = false
      WorkspaceLifecycleHub.shared.releaseSleepWake(owner: "retention.cleanup")
    }
    if let observer = dayChangeObserver {
      NotificationCenter.default.removeObserver(observer)
      dayChangeObserver = nil
    }
  }
}
