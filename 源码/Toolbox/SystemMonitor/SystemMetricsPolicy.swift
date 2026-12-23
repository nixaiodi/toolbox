// Copyright 2026 Toolbox. All rights reserved.
//
// SystemMetricsPolicy.swift
// 系统监控纯逻辑策略与格式化工具（无 AppKit 依赖，独立门禁保护）

import Foundation

/// CPU 时间片快照
struct CPUTicks: Equatable {
  let user: UInt64
  let system: UInt64
  let idle: UInt64
  let nice: UInt64

  var total: UInt64 {
    user &+ system &+ idle &+ nice
  }

  var active: UInt64 {
    user &+ system &+ nice
  }
}

/// 内存快照（口径对齐 macOS 活动监视器：活跃 + 联动 + 压缩）
struct MemoryMetrics: Equatable {
  let usedBytes: UInt64
  let totalBytes: UInt64

  var usagePercent: Double {
    guard totalBytes > 0 else { return 0 }
    return min(100, max(0, Double(usedBytes) / Double(totalBytes) * 100.0))
  }

  var roundedPercent: Int {
    Int(usagePercent.rounded())
  }
}

/// 磁盘占用快照
struct DiskMetrics: Equatable {
  let usedBytes: UInt64
  let totalBytes: UInt64

  var usagePercent: Double {
    guard totalBytes > 0 else { return 0 }
    return min(100, max(0, Double(usedBytes) / Double(totalBytes) * 100.0))
  }

  var roundedPercent: Int {
    Int(usagePercent.rounded())
  }
}

/// 网速快照（字节/秒）
struct NetSpeedMetrics: Equatable {
  let uploadBytesPerSec: Double
  let downloadBytesPerSec: Double

  static let zero = NetSpeedMetrics(uploadBytesPerSec: 0, downloadBytesPerSec: 0)
}

/// 进程原始采样项（用于纯逻辑聚合测试）
struct RawProcessSample: Equatable {
  let pid: Int32
  let executablePath: String
  let memoryBytes: UInt64
}

/// 运行中应用聚合结果（纯逻辑输出）
struct AggregatedAppUsage: Equatable {
  let appBundlePath: String
  let representativePID: Int32
  let allPIDs: [Int32]
  let totalMemoryBytes: UInt64
}

/// 温度传感器采样项（用于纯逻辑过滤与最高温计算测试）
struct TemperatureSensorSample: Equatable {
  let name: String
  let celsius: Double
}

/// 系统监控纯逻辑算法
enum SystemMetricsPolicy {

  /// 判断是否为真实的 M 芯片片上温度传感器（严格排除 tcal 校准常数与 tdev 未接脚传感器）
  static func isChipDieTemperatureSensor(name: String) -> Bool {
    let lower = name.lowercased()
    if lower.contains("tcal") { return false }
    return lower.contains("tdie")
  }

  /// 从原始传感器采样中过滤有效区间（10°C...115°C）并取最高片上温度
  static func maxChipTemperature(from samples: [TemperatureSensorSample]) -> Double? {
    var maxValue: Double?
    for sample in samples {
      guard isChipDieTemperatureSensor(name: sample.name) else { continue }
      guard sample.celsius.isFinite, sample.celsius > 10.0, sample.celsius < 115.0 else { continue }
      if let current = maxValue {
        if sample.celsius > current { maxValue = sample.celsius }
      } else {
        maxValue = sample.celsius
      }
    }
    return maxValue
  }

  /// 计算两次 CPU ticks 差值对应的占用率（0...100）
  static func cpuUsagePercent(previous: CPUTicks, current: CPUTicks) -> Double {
    guard current.total >= previous.total, current.active >= previous.active else { return 0 }
    let totalDelta = current.total - previous.total
    guard totalDelta > 0 else { return 0 }
    let activeDelta = current.active - previous.active
    return min(100, max(0, Double(activeDelta) / Double(totalDelta) * 100.0))
  }

  /// 计算内存占用（活跃 + 联动 + 压缩，按总物理内存封顶）
  static func memoryMetrics(
    activePages: UInt64,
    wiredPages: UInt64,
    compressedPages: UInt64,
    pageSize: UInt64,
    totalPhysicalBytes: UInt64
  ) -> MemoryMetrics {
    let usedPages = activePages &+ wiredPages &+ compressedPages
    let rawUsed = usedPages.multipliedReportingOverflow(by: pageSize).partialValue
    let clampedUsed = min(rawUsed, totalPhysicalBytes)
    return MemoryMetrics(usedBytes: clampedUsed, totalBytes: totalPhysicalBytes)
  }

  /// 计算磁盘占用
  static func diskMetrics(totalBytes: UInt64, availableBytes: UInt64) -> DiskMetrics {
    let clampedAvail = min(availableBytes, totalBytes)
    return DiskMetrics(usedBytes: totalBytes - clampedAvail, totalBytes: totalBytes)
  }

  /// 计算网卡字节差值对应的上传/下载速率（处理计数器回绕或重启清零）
  static func netSpeed(
    prevInBytes: UInt64,
    prevOutBytes: UInt64,
    currInBytes: UInt64,
    currOutBytes: UInt64,
    elapsedSeconds: Double
  ) -> NetSpeedMetrics {
    guard elapsedSeconds > 0.05 else { return .zero }
    let deltaIn = currInBytes >= prevInBytes ? Double(currInBytes - prevInBytes) : 0
    let deltaOut = currOutBytes >= prevOutBytes ? Double(currOutBytes - prevOutBytes) : 0
    return NetSpeedMetrics(
      uploadBytesPerSec: max(0, deltaOut / elapsedSeconds),
      downloadBytesPerSec: max(0, deltaIn / elapsedSeconds)
    )
  }

  /// 过滤物理活跃网络接口（跳过回环、虚拟隧道、点对点空投接口）
  static func shouldIncludeNetworkInterface(name: String) -> Bool {
    guard !name.isEmpty else { return false }
    let excludedPrefixes = ["lo", "utun", "awdl", "llw", "bridge", "gif", "stf", "anpi", "ap", "XHC", "vmenet"]
    for prefix in excludedPrefixes where name.hasPrefix(prefix) {
      return false
    }
    return true
  }

  /// 从可执行文件路径提取最外层 `.app` bundle 路径（例如把 Helper 子进程归到主应用）
  static func enclosingAppBundlePath(for executablePath: String) -> String? {
    guard !executablePath.isEmpty else { return nil }
    // 找到第一个位于 /Applications、/Users/.../Applications、/System/Applications 或普通路径的 .app
    // 跳过 nested Helper.app：取路径里最靠前的 `.app/` 片段
    let range = executablePath.range(of: ".app/")
    if let range {
      return String(executablePath[..<range.upperBound].dropLast())
    }
    if executablePath.hasSuffix(".app") {
      return executablePath
    }
    return nil
  }

  /// 将全部进程按所属 `.app` bundle 聚合内存占用并按降序排列
  static func aggregateByApp(
    samples: [RawProcessSample],
    excludedBundleIDPaths: Set<String> = []
  ) -> [AggregatedAppUsage] {
    struct Bucket {
      var pids: [Int32] = []
      var repPID: Int32 = 0
      var totalMemory: UInt64 = 0
      var hasMainExecutable = false
    }

    var buckets: [String: Bucket] = [:]
    for sample in samples {
      guard sample.memoryBytes > 0,
            let appPath = enclosingAppBundlePath(for: sample.executablePath),
            !excludedBundleIDPaths.contains(appPath) else {
        continue
      }
      var bucket = buckets[appPath] ?? Bucket()
      bucket.pids.append(sample.pid)
      bucket.totalMemory = bucket.totalMemory &+ sample.memoryBytes

      let isMainExec = sample.executablePath.hasPrefix(appPath + "/Contents/MacOS/")
      if isMainExec && !bucket.hasMainExecutable {
        bucket.repPID = sample.pid
        bucket.hasMainExecutable = true
      } else if bucket.repPID == 0 {
        bucket.repPID = sample.pid
      }
      buckets[appPath] = bucket
    }

    return buckets.map { path, bucket in
      AggregatedAppUsage(
        appBundlePath: path,
        representativePID: bucket.repPID,
        allPIDs: bucket.pids,
        totalMemoryBytes: bucket.totalMemory
      )
    }
    .sorted { lhs, rhs in
      if lhs.totalMemoryBytes != rhs.totalMemoryBytes {
        return lhs.totalMemoryBytes > rhs.totalMemoryBytes
      }
      return lhs.appBundlePath < rhs.appBundlePath
    }
  }

  /// 保护不允许在悬浮列表直接一键关闭的关键应用
  static func isProtectedApp(bundleIdentifier: String?) -> Bool {
    guard let bid = bundleIdentifier else { return false }
    let protected: Set<String> = [
      "com.toolbox.app",
      "com.apple.finder",
      "com.apple.dock",
      "com.apple.loginwindow",
      "com.apple.WindowManager",
      "com.apple.SystemUIServer",
      "com.apple.controlcenter",
      "com.apple.notificationcenterui",
    ]
    return protected.contains(bid)
  }

  /// 格式化字节数为简洁中文/国际单位（如 `1.4 GB`、`453 MB`、`820 KB`）
  static func formatBytes(_ bytes: UInt64) -> String {
    let kb = 1024.0
    let mb = kb * 1024.0
    let gb = mb * 1024.0
    let value = Double(bytes)
    if value >= gb {
      let g = value / gb
      return g >= 10 ? String(format: "%.1f GB", g) : String(format: "%.2f GB", g)
        .replacingOccurrences(of: ".00 ", with: " ")
    } else if value >= mb {
      return String(format: "%.0f MB", value / mb)
    } else if value >= kb {
      return String(format: "%.0f KB", value / kb)
    }
    return "\(bytes) B"
  }

  /// 格式化状态栏紧凑网速（如 `0 K/s`、`2.5 K/s`、`1.8 M/s`）
  static func formatCompactSpeed(_ bytesPerSec: Double) -> String {
    let safe = max(0, bytesPerSec)
    let kb = 1024.0
    let mb = kb * 1024.0
    let gb = mb * 1024.0
    if safe >= gb {
      return String(format: "%.1f G/s", safe / gb)
    } else if safe >= mb {
      let m = safe / mb
      return m >= 10 ? String(format: "%.0f M/s", m) : String(format: "%.1f M/s", m)
    } else {
      let k = safe / kb
      if k < 0.1 { return "0 K/s" }
      return k >= 10 ? String(format: "%.0f K/s", k) : String(format: "%.1f K/s", k)
    }
  }
}
