// Copyright 2026 Toolbox. All rights reserved.
//
// WorkspaceLifecycleHub.swift
// 共用系统通知中心（按模块租约按需订阅，0 租户即自动取消系统观察者）

import AppKit
import Foundation

/// 共用系统生命周期通知 hub（主线程访问）
final class WorkspaceLifecycleHub {

  static let shared = WorkspaceLifecycleHub()

  private var registry = SharedServiceLeaseRegistry()

  // MARK: - App Activation

  private var appActivationObserver: NSObjectProtocol?
  private var appActivationHandlers: [String: (NSRunningApplication) -> Void] = [:]

  // MARK: - Sleep / Wake / Screen Sleep

  private var sleepWakeObservers: [NSObjectProtocol] = []
  private var sleepHandlers: [String: () -> Void] = [:]
  private var wakeHandlers: [String: () -> Void] = [:]
  private var screenSleepHandlers: [String: () -> Void] = [:]
  private var screenWakeHandlers: [String: () -> Void] = [:]

  private init() {}

  private func assertMainThread() {
    precondition(Thread.isMainThread, "WorkspaceLifecycleHub must be accessed on main thread")
  }

  // MARK: - Public Lease API: App Activation

  /// 订阅前台应用切换通知（0→1 时才向 NSWorkspace 挂载系统观察者）
  func acquireAppActivation(owner: String, handler: @escaping (NSRunningApplication) -> Void) {
    assertMainThread()
    appActivationHandlers[owner] = handler
    if registry.acquire(service: .workspaceAppActivation, owner: owner) {
      installAppActivationObserverIfNeeded()
    }
  }

  /// 释放前台应用切换通知租约（1→0 时立即向 NSWorkspace 注销系统观察者，切应用零唤醒）
  func releaseAppActivation(owner: String) {
    assertMainThread()
    appActivationHandlers.removeValue(forKey: owner)
    if registry.release(service: .workspaceAppActivation, owner: owner) {
      removeAppActivationObserver()
    }
  }

  // MARK: - Public Lease API: Sleep / Wake

  func acquireSleepWake(
    owner: String,
    onWillSleep: (() -> Void)? = nil,
    onDidWake: (() -> Void)? = nil,
    onScreensDidSleep: (() -> Void)? = nil,
    onScreensDidWake: (() -> Void)? = nil
  ) {
    assertMainThread()
    if let onWillSleep { sleepHandlers[owner] = onWillSleep }
    if let onDidWake { wakeHandlers[owner] = onDidWake }
    if let onScreensDidSleep { screenSleepHandlers[owner] = onScreensDidSleep }
    if let onScreensDidWake { screenWakeHandlers[owner] = onScreensDidWake }
    if registry.acquire(service: .workspaceSleepWake, owner: owner) {
      installSleepWakeObserversIfNeeded()
    }
  }

  func releaseSleepWake(owner: String) {
    assertMainThread()
    sleepHandlers.removeValue(forKey: owner)
    wakeHandlers.removeValue(forKey: owner)
    screenSleepHandlers.removeValue(forKey: owner)
    screenWakeHandlers.removeValue(forKey: owner)
    if registry.release(service: .workspaceSleepWake, owner: owner) {
      removeSleepWakeObservers()
    }
  }

  /// 模块关闭时统一清理其名下的全部 Workspace 租约
  func releaseAll(ownerPrefix: String) {
    assertMainThread()
    let dotPrefix = ownerPrefix + "."
    for key in appActivationHandlers.keys where key == ownerPrefix || key.hasPrefix(dotPrefix) {
      appActivationHandlers.removeValue(forKey: key)
    }
    for key in sleepHandlers.keys where key == ownerPrefix || key.hasPrefix(dotPrefix) {
      sleepHandlers.removeValue(forKey: key)
    }
    for key in wakeHandlers.keys where key == ownerPrefix || key.hasPrefix(dotPrefix) {
      wakeHandlers.removeValue(forKey: key)
    }
    for key in screenSleepHandlers.keys where key == ownerPrefix || key.hasPrefix(dotPrefix) {
      screenSleepHandlers.removeValue(forKey: key)
    }
    for key in screenWakeHandlers.keys where key == ownerPrefix || key.hasPrefix(dotPrefix) {
      screenWakeHandlers.removeValue(forKey: key)
    }

    let deactivated = registry.releaseAll(ownerPrefix: ownerPrefix)
    for kind in deactivated {
      switch kind {
      case .workspaceAppActivation:
        removeAppActivationObserver()
      case .workspaceSleepWake:
        removeSleepWakeObservers()
      case .eventTap, .accessibilityPolling:
        break
      }
    }
  }

  /// 当前是否实际挂着系统观察者（供诊断日志核验）
  var isObservingAppActivation: Bool { appActivationObserver != nil }
  var isObservingSleepWake: Bool { !sleepWakeObservers.isEmpty }

  // MARK: - Private Observer Management

  private func installAppActivationObserverIfNeeded() {
    guard appActivationObserver == nil else { return }
    appActivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didActivateApplicationNotification,
      object: nil,
      queue: .main
    ) { [weak self] note in
      guard let self,
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
      for handler in self.appActivationHandlers.values {
        handler(app)
      }
    }
  }

  private func removeAppActivationObserver() {
    if let obs = appActivationObserver {
      NSWorkspace.shared.notificationCenter.removeObserver(obs)
      appActivationObserver = nil
    }
  }

  private func installSleepWakeObserversIfNeeded() {
    guard sleepWakeObservers.isEmpty else { return }
    let nc = NSWorkspace.shared.notificationCenter
    let specs: [(Notification.Name, (WorkspaceLifecycleHub) -> Void)] = [
      (NSWorkspace.willSleepNotification, { hub in hub.sleepHandlers.values.forEach { $0() } }),
      (NSWorkspace.didWakeNotification, { hub in hub.wakeHandlers.values.forEach { $0() } }),
      (NSWorkspace.screensDidSleepNotification, { hub in hub.screenSleepHandlers.values.forEach { $0() } }),
      (NSWorkspace.screensDidWakeNotification, { hub in hub.screenWakeHandlers.values.forEach { $0() } }),
    ]
    for (name, dispatch) in specs {
      let obs = nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        guard let self else { return }
        dispatch(self)
      }
      sleepWakeObservers.append(obs)
    }
  }

  private func removeSleepWakeObservers() {
    let nc = NSWorkspace.shared.notificationCenter
    for obs in sleepWakeObservers {
      nc.removeObserver(obs)
    }
    sleepWakeObservers.removeAll()
  }
}
