// Copyright 2026 Toolbox. All rights reserved.
//
// SystemMetricsCollector.swift
// 纯公开 API 系统指标与运行中进程采集器（零新增权限、零私有 API）

import AppKit
import Darwin
import Foundation

/// 展示在「监控」Tab 列表里的单条应用项
struct RunningAppItem: Identifiable, Equatable {
  let id: String // appBundlePath
  let name: String
  let bundleIdentifier: String?
  let appBundlePath: String
  let representativePID: Int32
  let allPIDs: [Int32]
  let memoryBytes: UInt64
  let isProtected: Bool
  let icon: NSImage?

  static func == (lhs: RunningAppItem, rhs: RunningAppItem) -> Bool {
    lhs.id == rhs.id &&
      lhs.memoryBytes == rhs.memoryBytes &&
      lhs.representativePID == rhs.representativePID &&
      lhs.name == rhs.name &&
      lhs.isProtected == rhs.isProtected
  }
}

/// 纯公开 API 采集引擎（所有可变状态仅在调用方持有的单一串行队列内读写）
final class SystemMetricsCollector: @unchecked Sendable {

  private var lastCPUTicks: CPUTicks?
  private var lastNetSample: (inBytes: UInt64, outBytes: UInt64, timestamp: CFAbsoluteTime)?
  private var iconCache: [String: NSImage] = [:]
  private let totalPhysicalBytes: UInt64 = ProcessInfo.processInfo.physicalMemory

  /// 采集当前内存占用
  func collectMemory() -> MemoryMetrics {
    var vmStats = vm_statistics64()
    var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
    let result = withUnsafeMutablePointer(to: &vmStats) { ptr in
      ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
        host_statistics64(mach_host_self(), HOST_VM_INFO64, intPtr, &count)
      }
    }
    guard result == KERN_SUCCESS else {
      return MemoryMetrics(usedBytes: 0, totalBytes: totalPhysicalBytes)
    }
    var pageSize: vm_size_t = 0
    host_page_size(mach_host_self(), &pageSize)
    let ps = UInt64(max(4096, pageSize))
    return SystemMetricsPolicy.memoryMetrics(
      activePages: UInt64(vmStats.active_count),
      wiredPages: UInt64(vmStats.wire_count),
      compressedPages: UInt64(vmStats.compressor_page_count),
      pageSize: ps,
      totalPhysicalBytes: totalPhysicalBytes
    )
  }

  /// 采集 CPU 总占用率（0...100）；首次采样建立基线返回 0
  func collectCPU() -> Double {
    var cpuLoad = host_cpu_load_info()
    var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.stride / MemoryLayout<integer_t>.stride)
    let result = withUnsafeMutablePointer(to: &cpuLoad) { ptr in
      ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
        host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, intPtr, &count)
      }
    }
    guard result == KERN_SUCCESS else { return 0 }
    let current = CPUTicks(
      user: UInt64(cpuLoad.cpu_ticks.0),
      system: UInt64(cpuLoad.cpu_ticks.1),
      idle: UInt64(cpuLoad.cpu_ticks.2),
      nice: UInt64(cpuLoad.cpu_ticks.3)
    )
    defer { lastCPUTicks = current }
    guard let prev = lastCPUTicks else { return 0 }
    return SystemMetricsPolicy.cpuUsagePercent(previous: prev, current: current)
  }

  /// 采集启动盘空间占用
  func collectDisk() -> DiskMetrics {
    let url = URL(fileURLWithPath: "/")
    let keys: Set<URLResourceKey> = [
      .volumeTotalCapacityKey,
      .volumeAvailableCapacityForImportantUsageKey,
      .volumeAvailableCapacityKey,
    ]
    guard let values = try? url.resourceValues(forKeys: keys),
          let total = values.volumeTotalCapacity, total > 0 else {
      return DiskMetrics(usedBytes: 0, totalBytes: 0)
    }
    let avail = values.volumeAvailableCapacityForImportantUsage
      ?? values.volumeAvailableCapacity.map(Int64.init)
      ?? 0
    return SystemMetricsPolicy.diskMetrics(
      totalBytes: UInt64(max(0, total)),
      availableBytes: UInt64(max(0, avail))
    )
  }

  /// 采集实时上传/下载网速（仅统计物理网络接口）
  func collectNetSpeed() -> NetSpeedMetrics {
    var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else {
      return .zero
    }
    defer { freeifaddrs(ifaddrPtr) }

    var totalIn: UInt64 = 0
    var totalOut: UInt64 = 0
    var cursor: UnsafeMutablePointer<ifaddrs>? = first
    while let ifa = cursor {
      defer { cursor = ifa.pointee.ifa_next }
      guard let addr = ifa.pointee.ifa_addr,
            addr.pointee.sa_family == UInt8(AF_LINK),
            let dataPtr = ifa.pointee.ifa_data else {
        continue
      }
      let name = String(cString: ifa.pointee.ifa_name)
      guard SystemMetricsPolicy.shouldIncludeNetworkInterface(name: name) else { continue }
      let networkData = dataPtr.assumingMemoryBound(to: if_data.self).pointee
      totalIn = totalIn &+ UInt64(networkData.ifi_ibytes)
      totalOut = totalOut &+ UInt64(networkData.ifi_obytes)
    }

    let now = CFAbsoluteTimeGetCurrent()
    defer { lastNetSample = (totalIn, totalOut, now) }
    guard let prev = lastNetSample else { return .zero }
    return SystemMetricsPolicy.netSpeed(
      prevInBytes: prev.inBytes,
      prevOutBytes: prev.outBytes,
      currInBytes: totalIn,
      currOutBytes: totalOut,
      elapsedSeconds: now - prev.timestamp
    )
  }

  /// 重置差值基线（休眠唤醒或重开采集后调用，避免出现虚假尖峰）
  func resetBaselines() {
    lastCPUTicks = nil
    lastNetSample = nil
  }

  /// 释放进程图标缓存（面板关闭时调用，避免常驻内存滞留）
  func clearIconCache() {
    iconCache.removeAll()
  }

  /// 采集当前正在运行的 GUI 应用（聚合其主进程与同 Bundle 内 Helper 子进程内存）
  func collectRunningApps(limit: Int = 20) -> [RunningAppItem] {
    // 1. 先收集所有常规/菜单栏运行中 GUI 应用元信息
    let runningApps = NSWorkspace.shared.runningApplications
    var regularByPath: [String: NSRunningApplication] = [:]
    var anyByPath: [String: NSRunningApplication] = [:]
    for app in runningApps {
      guard let path = app.bundleURL?.path else { continue }
      anyByPath[path] = app
      if app.activationPolicy == .regular {
        regularByPath[path] = app
      }
    }

    // 2. 枚举全部 PID，读取路径与物理内存占用（ri_phys_footprint 对齐活动监视器）
    let estimatedCount = proc_listallpids(nil, 0)
    guard estimatedCount > 0 else { return [] }
    let bufferCount = Int(estimatedCount) + 128
    var pids = [Int32](repeating: 0, count: bufferCount)
    // proc_listallpids 返回的是 PID 个数（不是字节数！误除 stride 会丢掉后 3/4 进程）
    let actualCount = pids.withUnsafeMutableBufferPointer { buf -> Int32 in
      guard let base = buf.baseAddress else { return 0 }
      return proc_listallpids(base, Int32(buf.count * MemoryLayout<Int32>.stride))
    }
    let pidCount = Int(actualCount)
    guard pidCount > 0 else { return [] }

    var samples: [RawProcessSample] = []
    samples.reserveCapacity(pidCount)
    var pathBuffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)

    for i in 0..<min(pidCount, pids.count) {
      let pid = pids[i]
      guard pid > 0 else { continue }
      let pathLen = pathBuffer.withUnsafeMutableBufferPointer { buf -> Int32 in
        guard let base = buf.baseAddress else { return 0 }
        return proc_pidpath(pid, base, UInt32(buf.count))
      }
      guard pathLen > 0 else { continue }
      let execPath = pathBuffer.withUnsafeBufferPointer { buf -> String in
        guard let base = buf.baseAddress else { return "" }
        return String(cString: base)
      }
      guard SystemMetricsPolicy.enclosingAppBundlePath(for: execPath) != nil else { continue }
      let mem = processMemoryFootprint(pid: pid)
      guard mem > 0 else { continue }
      samples.append(RawProcessSample(pid: pid, executablePath: execPath, memoryBytes: mem))
    }

    let aggregated = SystemMetricsPolicy.aggregateByApp(samples: samples)

    // 3. 仅保留普通用户应用（regular policy，或明确带 UI 的第三方软件，排除后台系统守护小组件）
    var items: [RunningAppItem] = []
    items.reserveCapacity(limit)

    for usage in aggregated {
      let isRegular = regularByPath[usage.appBundlePath] != nil
      let matchedApp = regularByPath[usage.appBundlePath] ?? anyByPath[usage.appBundlePath]
      // 对非 regular 的后台组件：隐藏 /System/ 与 /Library/Apple/System/ 下的系统底层服务（如 MobileDeviceUpdater）
      if !isRegular {
        if usage.appBundlePath.hasPrefix("/System/") || usage.appBundlePath.hasPrefix("/Library/Apple/System/") {
          continue
        }
        guard let app = matchedApp, app.activationPolicy != .prohibited else { continue }
      }

      let bid = matchedApp?.bundleIdentifier
      // 跳过自身避免用户误关（保护名单也在 UI 上兜底）
      if SystemMetricsPolicy.isProtectedApp(bundleIdentifier: bid) { continue }

      let displayName = matchedApp?.localizedName
        ?? URL(fileURLWithPath: usage.appBundlePath).deletingPathExtension().lastPathComponent
      let icon: NSImage?
      if let cached = iconCache[usage.appBundlePath] {
        icon = cached
      } else {
        let fetched = matchedApp?.icon ?? NSWorkspace.shared.icon(forFile: usage.appBundlePath)
        iconCache[usage.appBundlePath] = fetched
        icon = fetched
      }
      let repPID = matchedApp?.processIdentifier ?? usage.representativePID

      items.append(
        RunningAppItem(
          id: usage.appBundlePath,
          name: displayName,
          bundleIdentifier: bid,
          appBundlePath: usage.appBundlePath,
          representativePID: repPID,
          allPIDs: usage.allPIDs,
          memoryBytes: usage.totalMemoryBytes,
          isProtected: SystemMetricsPolicy.isProtectedApp(bundleIdentifier: bid),
          icon: icon
        )
      )
      if items.count >= limit { break }
    }

    return items
  }

  /// 读取单进程物理内存占用（优先 rusage ri_phys_footprint，失败回退 task resident size）
  private func processMemoryFootprint(pid: Int32) -> UInt64 {
    var rusage = rusage_info_v2()
    let rusageResult: Int32 = withUnsafeMutablePointer(to: &rusage) { ptr in
      ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rawPtr in
        proc_pid_rusage(pid, RUSAGE_INFO_V2, rawPtr)
      }
    }
    if rusageResult == 0 && rusage.ri_phys_footprint > 0 {
      return rusage.ri_phys_footprint
    }
    var taskInfo = proc_taskinfo()
    let size = Int32(MemoryLayout<proc_taskinfo>.stride)
    let copied = withUnsafeMutablePointer(to: &taskInfo) { ptr in
      proc_pidinfo(pid, PROC_PIDTASKINFO, 0, ptr, size)
    }
    if copied == size {
      return taskInfo.pti_resident_size
    }
    return 0
  }

  /// 关闭/终止指定应用：优先优雅退出，force 为 true 时发送 SIGKILL 强制结束全部关联进程
  static func terminateApp(_ item: RunningAppItem, force: Bool = false) -> Bool {
    guard !item.isProtected else { return false }
    if !force {
      if let bid = item.bundleIdentifier,
         let app = NSRunningApplication.runningApplications(withBundleIdentifier: bid).first {
        if app.terminate() { return true }
      }
      if let app = NSRunningApplication(processIdentifier: item.representativePID) {
        if app.terminate() { return true }
      }
      return kill(item.representativePID, SIGTERM) == 0
    } else {
      var anySucceeded = false
      if let bid = item.bundleIdentifier {
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: bid) {
          if app.forceTerminate() { anySucceeded = true }
        }
      }
      for pid in item.allPIDs where pid > 0 {
        if kill(pid, SIGKILL) == 0 { anySucceeded = true }
      }
      return anySucceeded
    }
  }
}
