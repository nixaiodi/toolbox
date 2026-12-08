// Copyright 2026 Toolbox. All rights reserved.
//
// SharedServiceLeaseTests.swift
// 共用服务引用计数状态机纯逻辑回归门禁

import Foundation

private func assertEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String) {
  if actual != expected {
    fputs("FAIL: \(message) — expected \(expected), got \(actual)\n", stderr)
    exit(1)
  }
}

private func assertTrue(_ cond: Bool, _ message: String) {
  if !cond {
    fputs("FAIL: \(message)\n", stderr)
    exit(1)
  }
}

@main
enum SharedServiceLeaseTests {
  static func main() {
    var registry = SharedServiceLeaseRegistry()

    // 1. 首次申请激活，重复同 owner 幂等，不重复触发启动
    assertTrue(!registry.isActive(.workspaceAppActivation), "初始应为非活跃")
    assertTrue(registry.acquire(service: .workspaceAppActivation, owner: "edgeDock.snapped"), "首次申请应返回 true")
    assertTrue(!registry.acquire(service: .workspaceAppActivation, owner: "edgeDock.snapped"), "同 owner 重复申请不应再次返回 true")
    assertEqual(registry.count(of: .workspaceAppActivation), 1, "同 owner 幂等计数应为 1")

    // 2. 多模块共用：剪贴板加入时不重触发启动；吸附释放时剪贴板仍保持服务活跃
    assertTrue(!registry.acquire(service: .workspaceAppActivation, owner: "clipboard.monitor"), "已有租户时新增租户不应触发首次启动")
    assertEqual(registry.count(of: .workspaceAppActivation), 2, "两个模块共用计数应为 2")
    assertTrue(!registry.release(service: .workspaceAppActivation, owner: "edgeDock.snapped"), "仅释放吸附时剪贴板仍在用，不应返回归零")
    assertTrue(registry.isActive(.workspaceAppActivation), "剪贴板还在使用，服务应保持活跃")
    assertEqual(registry.owners(of: .workspaceAppActivation), ["clipboard.monitor"], "剩余租户应只剩剪贴板")

    // 3. 最后一个依赖模块关闭：归零返回 true，服务应停机
    assertTrue(registry.release(service: .workspaceAppActivation, owner: "clipboard.monitor"), "最后一个租户释放应触发归零")
    assertTrue(!registry.isActive(.workspaceAppActivation), "归零后应非活跃")
    assertTrue(!registry.release(service: .workspaceAppActivation, owner: "clipboard.monitor"), "重复释放已归零服务不应再返回 true")

    // 4. 跨服务批量清理（按模块前缀释放）不误伤其他模块或前缀相似名
    _ = registry.acquire(service: .eventTap, owner: "mc.hover")
    _ = registry.acquire(service: .eventTap, owner: "mc.keys")
    _ = registry.acquire(service: .eventTap, owner: "cleaningMode.lock")
    _ = registry.acquire(service: .workspaceSleepWake, owner: "mc.sleep")
    _ = registry.acquire(service: .workspaceSleepWake, owner: "mc2.other")

    let stopped = Set(registry.releaseAll(ownerPrefix: "mc"))
    assertEqual(stopped, Set<SharedServiceKind>(), "mc2.other 仍在用 sleepWake，不应归零")
    assertTrue(!stopped.contains(.eventTap), "cleaningMode.lock 仍在用 eventTap")
    assertTrue(!stopped.contains(.workspaceSleepWake), "mc2.other 不应被 mc 前缀误匹配")
    assertEqual(registry.owners(of: .eventTap), ["cleaningMode.lock"], "mc 下两条租约应全部清理")
    assertEqual(registry.owners(of: .workspaceSleepWake), ["mc2.other"], "mc2.other 应完整保留")

    let stoppedAfterClean = registry.releaseAll(ownerPrefix: "cleaningMode")
    assertEqual(stoppedAfterClean, [.eventTap], "清理模式释放后 eventTap 应归零")

    // 5. 空 owner 防御
    assertTrue(!registry.acquire(service: .accessibilityPolling, owner: ""), "空 owner 不得创建租约")
    assertEqual(registry.count(of: .accessibilityPolling), 0, "空 owner 计数应为 0")

    print("SHARED_SERVICE_LEASE_OK")
  }
}
