// Copyright 2026 Toolbox. All rights reserved.
//
// SystemMetricsPolicyTests.swift
// 系统监控纯逻辑门禁单测

import Foundation

@main
struct SystemMetricsPolicyTests {
  static func assertEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String) {
    if actual != expected {
      fputs("FAIL: \(message) — actual=\(actual) expected=\(expected)\n", stderr)
      exit(1)
    }
  }

  static func assertTrue(_ cond: Bool, _ message: String) {
    if !cond {
      fputs("FAIL: \(message)\n", stderr)
      exit(1)
    }
  }

  static func main() {
    // 1. CPU 差值计算（含正常、零差值、计数器回退）
    let t0 = CPUTicks(user: 100, system: 50, idle: 850, nice: 0)
    let t1 = CPUTicks(user: 200, system: 100, idle: 900, nice: 0)
    assertEqual(Int(SystemMetricsPolicy.cpuUsagePercent(previous: t0, current: t1).rounded()), 75, "CPU 差值占用率应为 75%")
    assertEqual(SystemMetricsPolicy.cpuUsagePercent(previous: t1, current: t1), 0, "零时间片差值应返回 0")
    assertEqual(SystemMetricsPolicy.cpuUsagePercent(previous: t1, current: t0), 0, "计数器回退应返回 0")

    // 2. 内存口径与封顶
    let mem = SystemMetricsPolicy.memoryMetrics(
      activePages: 100,
      wiredPages: 50,
      compressedPages: 50,
      pageSize: 4096,
      totalPhysicalBytes: 400 * 4096
    )
    assertEqual(mem.roundedPercent, 50, "内存百分比应为 50%")
    let memOver = SystemMetricsPolicy.memoryMetrics(
      activePages: 500,
      wiredPages: 100,
      compressedPages: 0,
      pageSize: 4096,
      totalPhysicalBytes: 400 * 4096
    )
    assertEqual(memOver.roundedPercent, 100, "内存百分比应封顶 100%")

    // 3. 磁盘占用
    let dsk = SystemMetricsPolicy.diskMetrics(totalBytes: 1000, availableBytes: 250)
    assertEqual(dsk.usedBytes, 750, "磁盘已用应为 750")
    assertEqual(dsk.roundedPercent, 75, "磁盘百分比应为 75%")

    // 4. 网速与接口过滤
    let speed = SystemMetricsPolicy.netSpeed(
      prevInBytes: 1000,
      prevOutBytes: 500,
      currInBytes: 3048,
      currOutBytes: 1524,
      elapsedSeconds: 2.0
    )
    assertEqual(Int(speed.downloadBytesPerSec.rounded()), 1024, "下载网速应为 1024 B/s")
    assertEqual(Int(speed.uploadBytesPerSec.rounded()), 512, "上传网速应为 512 B/s")
    assertTrue(SystemMetricsPolicy.shouldIncludeNetworkInterface(name: "en0"), "应包含 en0")
    assertTrue(!SystemMetricsPolicy.shouldIncludeNetworkInterface(name: "lo0"), "应排除 lo0")
    assertTrue(!SystemMetricsPolicy.shouldIncludeNetworkInterface(name: "utun3"), "应排除 utun3")
    assertTrue(!SystemMetricsPolicy.shouldIncludeNetworkInterface(name: "awdl0"), "应排除 awdl0")

    // 5. .app 包路径提取与多进程聚合（主进程 + Helper）
    assertEqual(
      SystemMetricsPolicy.enclosingAppBundlePath(for: "/Applications/Antigravity.app/Contents/Frameworks/Helper.app/Contents/MacOS/Helper"),
      "/Applications/Antigravity.app",
      "嵌套 Helper 应归到最外层 .app"
    )
    assertEqual(
      SystemMetricsPolicy.enclosingAppBundlePath(for: "/usr/libexec/some_daemon"),
      nil,
      "普通 CLI 守护进程应返回 nil"
    )

    let samples = [
      RawProcessSample(pid: 10, executablePath: "/Applications/AppA.app/Contents/MacOS/AppA", memoryBytes: 300),
      RawProcessSample(pid: 11, executablePath: "/Applications/AppA.app/Contents/Frameworks/Helper.app/Contents/MacOS/Helper", memoryBytes: 700),
      RawProcessSample(pid: 20, executablePath: "/Applications/AppB.app/Contents/MacOS/AppB", memoryBytes: 500),
    ]
    let agg = SystemMetricsPolicy.aggregateByApp(samples: samples)
    assertEqual(agg.count, 2, "应聚合成 2 个应用")
    assertEqual(agg[0].appBundlePath, "/Applications/AppA.app", "总内存最高的应用应排第一")
    assertEqual(agg[0].totalMemoryBytes, 1000, "主进程+Helper 内存应相加")
    assertEqual(agg[0].representativePID, 10, "应优先选主进程 PID 为代表")

    // 6. 保护名单
    assertTrue(SystemMetricsPolicy.isProtectedApp(bundleIdentifier: "com.toolbox.app"), "必须保护工具箱自身")
    assertTrue(SystemMetricsPolicy.isProtectedApp(bundleIdentifier: "com.apple.finder"), "必须保护 Finder")
    assertTrue(!SystemMetricsPolicy.isProtectedApp(bundleIdentifier: "com.tencent.xinWeChat"), "普通第三方应用允许关闭")

    // 7. 格式化
    assertEqual(SystemMetricsPolicy.formatCompactSpeed(0), "0 K/s", "零网速格式化")
    assertEqual(SystemMetricsPolicy.formatCompactSpeed(2560), "2.5 K/s", "KB 网速格式化")
    assertEqual(SystemMetricsPolicy.formatCompactSpeed(2 * 1024 * 1024), "2.0 M/s", "MB 网速格式化")

    print("SystemMetricsPolicyTests: ALL PASSED")
  }
}
