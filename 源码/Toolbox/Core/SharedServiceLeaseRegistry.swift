// Copyright 2026 Toolbox. All rights reserved.
//
// SharedServiceLeaseRegistry.swift
// 共用服务引用计数（租约）注册表
//
// 设计目的：
// 1. 工具箱内多个模块共享部分基础设施（CGEventTap、权限轮询、Workspace 激活/休眠监听）。
// 2. 任意模块关闭或失活时释放其持有的租约；只要还有其他模块在使用，共用服务不受影响；
//    当最后一个依赖方释放租约（引用归零）时，立即触发停机回调，最大限度减少资源占用。
// 3. 本文件为纯逻辑状态机（无 AppKit 依赖），支持独立单测门禁。

import Foundation

/// 工具箱内被多个模块共用的服务类型
enum SharedServiceKind: String, CaseIterable, Hashable {
  /// 全局键鼠事件拦截（EventTapManager）
  case eventTap
  /// 系统权限兜底轮询（AccessibilityService 5s Timer）
  case accessibilityPolling
  /// 前台应用切换通知（NSWorkspace.didActivateApplicationNotification）
  case workspaceAppActivation
  /// 系统休眠/唤醒与息屏通知（willSleep / didWake / screensDidSleep / screensDidWake）
  case workspaceSleepWake
}

/// 共用服务引用计数状态机
struct SharedServiceLeaseRegistry {

  /// service -> active owner keys
  private var leases: [SharedServiceKind: Set<String>] = [:]

  init() {}

  /// 申请使用指定共用服务
  /// - Parameters:
  ///   - service: 共用服务类型
  ///   - owner: 租约持有人标识（建议格式 `"<模块>.<用途>"`，如 `"clipboard.monitor"`）
  /// - Returns: 是否由「空闲（0 租户）」转为「活跃（1 租户）」——为 true 时调用方应启动服务
  @discardableResult
  mutating func acquire(service: SharedServiceKind, owner: String) -> Bool {
    guard !owner.isEmpty else { return false }
    var set = leases[service] ?? []
    let wasEmpty = set.isEmpty
    let inserted = set.insert(owner).inserted
    if inserted {
      leases[service] = set
    }
    return wasEmpty && !set.isEmpty
  }

  /// 释放指定共用服务的某项租约
  /// - Parameters:
  ///   - service: 共用服务类型
  ///   - owner: 租约持有人标识
  /// - Returns: 是否由「活跃」转为「空闲（0 租户）」——为 true 时调用方应关闭服务
  @discardableResult
  mutating func release(service: SharedServiceKind, owner: String) -> Bool {
    guard var set = leases[service], set.remove(owner) != nil else { return false }
    if set.isEmpty {
      leases.removeValue(forKey: service)
      return true
    }
    leases[service] = set
    return false
  }

  /// 批量释放某个模块前缀下的全部租约（用于模块关闭/销毁时兜底清零）
  /// - Parameter ownerPrefix: 模块前缀（精确匹配或 `"<prefix>."` 前缀匹配）
  /// - Returns: 本次释放后引用计数归零的服务列表
  @discardableResult
  mutating func releaseAll(ownerPrefix: String) -> [SharedServiceKind] {
    guard !ownerPrefix.isEmpty else { return [] }
    let dotPrefix = ownerPrefix + "."
    var deactivated: [SharedServiceKind] = []
    for kind in Array(leases.keys) {
      guard var set = leases[kind] else { continue }
      let beforeCount = set.count
      set = set.filter { $0 != ownerPrefix && !$0.hasPrefix(dotPrefix) }
      if set.count != beforeCount {
        if set.isEmpty {
          leases.removeValue(forKey: kind)
          deactivated.append(kind)
        } else {
          leases[kind] = set
        }
      }
    }
    return deactivated
  }

  /// 指定共用服务当前是否至少有一个活跃租户
  func isActive(_ service: SharedServiceKind) -> Bool {
    !(leases[service]?.isEmpty ?? true)
  }

  /// 指定共用服务当前的活跃租户数
  func count(of service: SharedServiceKind) -> Int {
    leases[service]?.count ?? 0
  }

  /// 指定共用服务当前的所有租户标识（排序后返回便于诊断与测试）
  func owners(of service: SharedServiceKind) -> [String] {
    (leases[service] ?? []).sorted()
  }

  /// 清空全部租约（进程退出收口）
  mutating func reset() {
    leases.removeAll()
  }
}
