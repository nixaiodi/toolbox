// Copyright 2026 Toolbox. All rights reserved.
//
// SystemMetricsService.swift
// 系统监控按需调度服务（严格遵守 R1：关闭/休眠/息屏/锁屏即停表，0 驻留；变更合并去重）

import AppKit
import Combine
import Foundation

/// 监控数据与低能耗调度中心（主线程访问）
final class SystemMetricsService: ObservableObject {

  static let shared = SystemMetricsService()

  /// 状态栏读数单次合并通知（仅在至少一个展示级数值变化时回调，避免逐属性 4 连重绘）
  var onStatusBarMetricsUpdated: (() -> Void)?

  // MARK: - Raw Snapshot Cache（供状态栏渲染器读取；隐藏态绝不触碰 @Published 避免隐藏 SwiftUI diff/layout）

  private(set) var latestMemory = MemoryMetrics(usedBytes: 0, totalBytes: ProcessInfo.processInfo.physicalMemory)
  private(set) var latestCPUPercent: Double = 0
  private(set) var latestDisk = DiskMetrics(usedBytes: 0, totalBytes: 0)
  private(set) var latestNetSpeed: NetSpeedMetrics = .zero
  private(set) var latestTemperatureCelsius: Double?

  // MARK: - Published Snapshots（仅在「监控」Tab 真实可见时同步）

  @Published private(set) var memory = MemoryMetrics(usedBytes: 0, totalBytes: ProcessInfo.processInfo.physicalMemory)
  @Published private(set) var cpuPercent: Double = 0
  @Published private(set) var disk = DiskMetrics(usedBytes: 0, totalBytes: 0)
  @Published private(set) var netSpeed: NetSpeedMetrics = .zero
  @Published private(set) var temperatureCelsius: Double?
  @Published private(set) var runningApps: [RunningAppItem] = []

  // MARK: - Demand State

  private var settingsService: SettingsService?
  private var cancellables = Set<AnyCancellable>()
  private var isMonitorTabSelected = false
  private var isPopoverShown = false
  private var isSuspended = false
  private var isScreenLocked = false

  private var isProcessPanelVisible: Bool {
    isPopoverShown && isMonitorTabSelected
  }

  // MARK: - Timer & Worker

  private let collector = SystemMetricsCollector()
  private let temperatureReader = SystemTemperatureReader()
  private let workerQueue = DispatchQueue(label: "com.toolbox.systemMonitor", qos: .utility)
  private var timer: Timer?
  private var tickCount: Int = 0
  private var isSamplingInFlight = false
  private var lastStatusBarSignature: String = ""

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

    settings.$showMonitorTemperature
      .receive(on: DispatchQueue.main)
      .sink { [weak self] enabled in
        guard let self else { return }
        if !enabled {
          self.latestTemperatureCelsius = nil
          if self.isProcessPanelVisible {
            self.temperatureCelsius = nil
          }
          self.workerQueue.async { [temperatureReader = self.temperatureReader] in
            temperatureReader.releaseResources()
          }
        }
        self.evaluateTimerState(triggerImmediateSample: true)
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

    // 锁屏停表 / 解锁恢复：避免人离开锁屏但屏幕未熄灭期间空转唤醒
    let dist = DistributedNotificationCenter.default()
    dist.addObserver(self, selector: #selector(handleScreenLocked), name: Notification.Name("com.apple.screenIsLocked"), object: nil)
    dist.addObserver(self, selector: #selector(handleScreenUnlocked), name: Notification.Name("com.apple.screenIsUnlocked"), object: nil)

    evaluateTimerState(triggerImmediateSample: true)
  }

  /// Popover 真实显示/关闭状态（唯一可见性真源，防止 NSHostingController.fittingSize 提前误触发扫描）
  func setPopoverShown(_ shown: Bool) {
    guard isPopoverShown != shown else { return }
    isPopoverShown = shown
    syncProcessPanelState()
  }

  /// 「监控」Tab 选中/离屏状态（与 isPopoverShown 双条件 AND 才真正启用进程采集）
  func setMonitorTabSelected(_ selected: Bool) {
    guard isMonitorTabSelected != selected else { return }
    isMonitorTabSelected = selected
    syncProcessPanelState()
  }

  /// 兼容入口：外部强刷进程面板可见性
  func setProcessPanelVisible(_ visible: Bool) {
    isPopoverShown = visible
    isMonitorTabSelected = visible
    syncProcessPanelState()
  }

  private func syncProcessPanelState() {
    let visible = isProcessPanelVisible
    if visible {
      // 面板刚打开时瞬间把最新缓存快照同步到 @Published，确保首帧即准确无闪烁
      syncPublishedSnapshotsFromLatest()
    } else if !isPopoverShown {
      // 仅在面板真正关闭时才清空列表与图标缓存（面板开着切 Tab 只停采样，避免切回闪烁转圈）
      if !runningApps.isEmpty { runningApps = [] }
      workerQueue.async { [collector] in
        collector.clearIconCache()
      }
    }
    evaluateTimerState(triggerImmediateSample: visible)
  }

  private func syncPublishedSnapshotsFromLatest() {
    if memory != latestMemory { memory = latestMemory }
    if Int(cpuPercent.rounded()) != Int(latestCPUPercent.rounded()) { cpuPercent = latestCPUPercent }
    if disk != latestDisk { disk = latestDisk }
    if StatusBarMetricsController.speedDisplayKey(upload: netSpeed.uploadBytesPerSec, download: netSpeed.downloadBytesPerSec) !=
      StatusBarMetricsController.speedDisplayKey(upload: latestNetSpeed.uploadBytesPerSec, download: latestNetSpeed.downloadBytesPerSec) {
      netSpeed = latestNetSpeed
    }
    if temperatureCelsius.map({ Int($0.rounded()) }) != latestTemperatureCelsius.map({ Int($0.rounded()) }) {
      temperatureCelsius = latestTemperatureCelsius
    }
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
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
        guard let self, self.isProcessPanelVisible else { return }
        self.refreshNow(includeProcesses: true)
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
    workerQueue.async { [temperatureReader] in
      temperatureReader.releaseResources()
    }
    NSWorkspace.shared.notificationCenter.removeObserver(self)
    DistributedNotificationCenter.default().removeObserver(self)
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

  @objc private func handleScreenLocked() {
    isScreenLocked = true
    evaluateTimerState(triggerImmediateSample: false)
  }

  @objc private func handleScreenUnlocked() {
    isScreenLocked = false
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
      || (settings.showMonitorTemperature && SystemTemperatureReader.isAvailable)
  }

  private func evaluateTimerState(triggerImmediateSample: Bool) {
    let shouldRun = !isSuspended && !isScreenLocked && (needsStatusBarSampling || isProcessPanelVisible)
    if shouldRun {
      if timer == nil {
        tickCount = 0
        workerQueue.async { [collector] in
          collector.resetBaselines()
        }
        // 2.5s 周期 + 0.75s leeway：允许系统合并定时器唤醒，大幅降低 IDLEW 与功耗
        let t = Timer(timeInterval: 2.5, repeats: true) { [weak self] _ in
          DispatchQueue.main.async {
            self?.sampleOnce(forceDisk: false, forceProcesses: false)
          }
        }
        t.tolerance = 0.75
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
        workerQueue.async { [temperatureReader] in
          temperatureReader.releaseResources()
        }
        Logger.info("SystemMonitor timer stopped (zero residency)", module: "SystemMonitor")
      }
    }
  }

  private func sampleOnce(forceDisk: Bool, forceProcesses: Bool) {
    guard !isSamplingInFlight, !isSuspended, !isScreenLocked else { return }
    let s = settingsService
    let wantMem = (s?.showMonitorMemory ?? false) || isProcessPanelVisible || forceProcesses
    let wantCPU = s?.showMonitorCPU ?? false
    // 磁盘空间变化极慢，放宽到每 24 tick（约 60 秒）采一次
    let wantDisk = (s?.showMonitorDisk ?? false) && (forceDisk || tickCount % 24 == 0)
    let wantNet = s?.showMonitorNetSpeed ?? false
    // 温度热惯性大，每 4 个 tick（约 10 秒）读一次即可，传感器读取开销直接砍半
    let wantTemp = (s?.showMonitorTemperature ?? false) && SystemTemperatureReader.isAvailable && (forceDisk || tickCount % 4 == 0)
    let wantProcs = isProcessPanelVisible || forceProcesses
    tickCount &+= 1

    guard wantMem || wantCPU || wantDisk || wantNet || wantTemp || wantProcs else { return }
    isSamplingInFlight = true

    workerQueue.async { [weak self, collector, temperatureReader] in
      let mem = wantMem ? collector.collectMemory() : nil
      let cpu = wantCPU ? collector.collectCPU() : nil
      let dsk = wantDisk ? collector.collectDisk() : nil
      let net = wantNet ? collector.collectNetSpeed() : nil
      let temp = wantTemp ? temperatureReader.readMaxTemperatureCelsius() : nil
      let procs = wantProcs ? collector.collectRunningApps(limit: 25) : nil

      DispatchQueue.main.async {
        guard let self else { return }
        self.isSamplingInFlight = false

        if let mem {
          let newMemPct = mem.roundedPercent
          let memTextChanged = newMemPct != self.latestMemory.roundedPercent ||
            SystemMetricsPolicy.formatBytes(mem.usedBytes) != SystemMetricsPolicy.formatBytes(self.latestMemory.usedBytes)
          if memTextChanged {
            self.latestMemory = mem
            if self.isProcessPanelVisible {
              self.memory = mem
            }
          }
        }

        if let cpu {
          if Int(cpu.rounded()) != Int(self.latestCPUPercent.rounded()) {
            self.latestCPUPercent = cpu
            if self.isProcessPanelVisible {
              self.cpuPercent = cpu
            }
          }
        }

        if let dsk {
          if dsk.roundedPercent != self.latestDisk.roundedPercent {
            self.latestDisk = dsk
            if self.isProcessPanelVisible {
              self.disk = dsk
            }
          }
        }

        if let net {
          let prevKey = StatusBarMetricsController.speedDisplayKey(upload: self.latestNetSpeed.uploadBytesPerSec, download: self.latestNetSpeed.downloadBytesPerSec)
          let newKey = StatusBarMetricsController.speedDisplayKey(upload: net.uploadBytesPerSec, download: net.downloadBytesPerSec)
          if newKey != prevKey {
            self.latestNetSpeed = net
            if self.isProcessPanelVisible {
              self.netSpeed = net
            }
          }
        }

        if wantTemp, let temp {
          let oldInt = self.latestTemperatureCelsius.map { Int($0.rounded()) }
          let newInt = Int(temp.rounded())
          if oldInt != newInt {
            self.latestTemperatureCelsius = temp
            if self.isProcessPanelVisible {
              self.temperatureCelsius = temp
            }
          }
        }

        if let procs, self.isProcessPanelVisible, procs != self.runningApps {
          self.runningApps = procs
        }

        // 单次合并签名判定：一轮采集无论开几项指标，最多只触发 1 次状态栏重绘
        let signature = self.buildStatusBarSignature()
        if signature != self.lastStatusBarSignature {
          self.lastStatusBarSignature = signature
          self.onStatusBarMetricsUpdated?()
        }
      }
    }
  }

  private func buildStatusBarSignature() -> String {
    guard let s = settingsService, !s.isPaused else { return "paused" }
    var parts: [String] = []
    if s.showMonitorMemory { parts.append("m:\(latestMemory.roundedPercent)") }
    if s.showMonitorCPU { parts.append("c:\(Int(latestCPUPercent.rounded()))") }
    if s.showMonitorDisk { parts.append("d:\(latestDisk.roundedPercent)") }
    if s.showMonitorNetSpeed {
      parts.append("n:\(StatusBarMetricsController.speedDisplayKey(upload: latestNetSpeed.uploadBytesPerSec, download: latestNetSpeed.downloadBytesPerSec))")
    }
    if s.showMonitorTemperature && SystemTemperatureReader.isAvailable {
      let tStr = latestTemperatureCelsius.map { "\(Int($0.rounded()))" } ?? "--"
      parts.append("t:\(tStr)")
    }
    return parts.joined(separator: "|")
  }
}
