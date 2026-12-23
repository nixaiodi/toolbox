// Copyright 2026 Toolbox. All rights reserved.
//
// SystemMetricsService.swift
// 系统监控按需调度服务（严格遵守 R1：关闭/休眠/锁屏即停表，0 驻留）

import AppKit
import Combine
import Foundation

/// 监控数据与低能耗调度中心（主线程访问）
final class SystemMetricsService: ObservableObject {

  static let shared = SystemMetricsService()

  // MARK: - Published Snapshots

  @Published private(set) var memory = MemoryMetrics(usedBytes: 0, totalBytes: ProcessInfo.processInfo.physicalMemory)
  @Published private(set) var cpuPercent: Double = 0
  @Published private(set) var disk = DiskMetrics(usedBytes: 0, totalBytes: 0)
  @Published private(set) var netSpeed: NetSpeedMetrics = .zero
  @Published private(set) var runningApps: [RunningAppItem] = []

  // MARK: - Demand State

  private var settingsService: SettingsService?
  private var cancellables = Set<AnyCancellable>()
  private var isProcessPanelVisible = false
  private var isSuspended = false

  // MARK: - Timer & Worker

  private let collector = SystemMetricsCollector()
  private let workerQueue = DispatchQueue(label: "com.toolbox.systemMonitor", qos: .utility)
  private var timer: Timer?
  private var tickCount: Int = 0
  private var isSamplingInFlight = false

  private init() {}

  // MARK: - Lifecycle

  func bind(settings: SettingsService) {
    guard settingsService == nil else { return }
    self.settingsService = settings

    Publishers.CombineLatest4(
      settings.$showMonitorMemory,
      settings.$showMonitorCPU,
      settings.$showMonitorDisk,
      settings.$showMonitorNetSpeed
    )
    .receive(on: DispatchQueue.main)
    .sink { [weak self] _ in
      self?.evaluateTimerState(triggerImmediateSample: true)
    }
    .store(in: &cancellables)

    settings.$isPaused
      .receive(on: DispatchQueue.main)
      .sink { [weak self] _ in
        self?.evaluateTimerState(triggerImmediateSample: true)
      }
      .store(in: &cancellables)

    let center = NSWorkspace.shared.notificationCenter
    center.addObserver(self, selector: #selector(handleSuspendNotification), name: NSWorkspace.willSleepNotification, object: nil)
    center.addObserver(self, selector: #selector(handleSuspendNotification), name: NSWorkspace.screensDidSleepNotification, object: nil)
    center.addObserver(self, selector: #selector(handleResumeNotification), name: NSWorkspace.didWakeNotification, object: nil)
    center.addObserver(self, selector: #selector(handleResumeNotification), name: NSWorkspace.screensDidWakeNotification, object: nil)

    evaluateTimerState(triggerImmediateSample: true)
  }

  /// 「监控」Tab 显示或隐藏时调用；关闭时立即释放进程列表刷新需求
  func setProcessPanelVisible(_ visible: Bool) {
    guard isProcessPanelVisible != visible else { return }
    isProcessPanelVisible = visible
    evaluateTimerState(triggerImmediateSample: visible)
  }

  /// 手动立即刷新一次（例如点击刷新或刚关闭某个进程后）
  func refreshNow(includeProcesses: Bool = true) {
    sampleOnce(forceDisk: true, forceProcesses: includeProcesses)
  }

  /// 关闭/终止指定应用，并在短延时后自动刷新列表
  func terminateApp(_ item: RunningAppItem, force: Bool = false) {
    let ok = SystemMetricsCollector.terminateApp(item, force: force)
    if ok {
      Logger.info("Terminated app \(item.name) (force=\(force))", module: "SystemMonitor")
      // 乐观移除正在退出的项的即时体感不误导，改用短延时重采确认真实存活态
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
        self?.refreshNow(includeProcesses: true)
      }
      DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { [weak self] in
        guard let self, self.isProcessPanelVisible else { return }
        self.refreshNow(includeProcesses: true)
      }
    } else {
      ToastHUD.show("未能关闭「\(item.name)」，可能需要系统权限")
    }
  }

  func stopAll() {
    timer?.invalidate()
    timer = nil
    cancellables.removeAll()
    NSWorkspace.shared.notificationCenter.removeObserver(self)
  }

  // MARK: - Internal Scheduling

  @objc private func handleSuspendNotification() {
    isSuspended = true
    evaluateTimerState(triggerImmediateSample: false)
  }

  @objc private func handleResumeNotification() {
    isSuspended = false
    workerQueue.async { [collector] in
      collector.resetBaselines()
    }
    evaluateTimerState(triggerImmediateSample: true)
  }

  private var needsStatusBarSampling: Bool {
    guard let settings = settingsService, !settings.isPaused else { return false }
    return settings.showMonitorMemory
      || settings.showMonitorCPU
      || settings.showMonitorDisk
      || settings.showMonitorNetSpeed
  }

  private func evaluateTimerState(triggerImmediateSample: Bool) {
    let shouldRun = !isSuspended && (needsStatusBarSampling || isProcessPanelVisible)
    if shouldRun {
      if timer == nil {
        tickCount = 0
        workerQueue.async { [collector] in
          collector.resetBaselines()
        }
        let t = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in
          DispatchQueue.main.async {
            self?.sampleOnce(forceDisk: false, forceProcesses: false)
          }
        }
        t.tolerance = 0.5
        RunLoop.main.add(t, forMode: .common)
        timer = t
        Logger.info("SystemMonitor timer started (statusBar=\(needsStatusBarSampling), panel=\(isProcessPanelVisible))", module: "SystemMonitor")
      }
      if triggerImmediateSample {
        sampleOnce(forceDisk: true, forceProcesses: isProcessPanelVisible)
      }
    } else {
      if timer != nil {
        timer?.invalidate()
        timer = nil
        Logger.info("SystemMonitor timer stopped (zero residency)", module: "SystemMonitor")
      }
    }
  }

  private func sampleOnce(forceDisk: Bool, forceProcesses: Bool) {
    guard !isSamplingInFlight, !isSuspended else { return }
    let s = settingsService
    let wantMem = (s?.showMonitorMemory ?? false) || isProcessPanelVisible || forceProcesses
    let wantCPU = s?.showMonitorCPU ?? false
    let wantDisk = (s?.showMonitorDisk ?? false) && (forceDisk || tickCount % 15 == 0)
    let wantNet = s?.showMonitorNetSpeed ?? false
    let wantProcs = isProcessPanelVisible || forceProcesses
    tickCount &+= 1

    guard wantMem || wantCPU || wantDisk || wantNet || wantProcs else { return }
    isSamplingInFlight = true

    workerQueue.async { [weak self, collector] in
      let mem = wantMem ? collector.collectMemory() : nil
      let cpu = wantCPU ? collector.collectCPU() : nil
      let dsk = wantDisk ? collector.collectDisk() : nil
      let net = wantNet ? collector.collectNetSpeed() : nil
      let procs = wantProcs ? collector.collectRunningApps(limit: 25) : nil

      DispatchQueue.main.async {
        guard let self else { return }
        if let mem { self.memory = mem }
        if let cpu { self.cpuPercent = cpu }
        if let dsk { self.disk = dsk }
        if let net { self.netSpeed = net }
        if let procs { self.runningApps = procs }
        self.isSamplingInFlight = false
      }
    }
  }
}
