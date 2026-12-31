// Copyright 2026 Toolbox. All rights reserved.
//
// DiskAnalyzerPolicy.swift
// 磁盘空间分析纯逻辑策略（无 AppKit 依赖，独立门禁保护）

import Foundation

/// 磁盘树节点
final class DiskNode: Identifiable {
  let id: String
  let path: String
  let name: String
  let isDirectory: Bool
  let isSyntheticGroup: Bool
  var sizeBytes: UInt64
  var fileCount: Int
  var children: [DiskNode]
  weak var parent: DiskNode?

  init(
    path: String,
    name: String,
    isDirectory: Bool,
    isSyntheticGroup: Bool = false,
    sizeBytes: UInt64 = 0,
    fileCount: Int = 0,
    children: [DiskNode] = []
  ) {
    self.id = path
    self.path = path
    self.name = name
    self.isDirectory = isDirectory
    self.isSyntheticGroup = isSyntheticGroup
    self.sizeBytes = sizeBytes
    self.fileCount = fileCount
    self.children = children
  }
}

/// 旭日图扇区几何模型（角度单位：弧度）
struct SunburstSlice: Identifiable, Equatable {
  let id: String
  let nodeID: String
  let name: String
  let path: String
  let isDirectory: Bool
  let isSyntheticGroup: Bool
  let sizeBytes: UInt64
  let percent: Double
  let depth: Int // 1 = 内环（当前目录直接子项）, 2 = 外环（孙级）
  let startAngle: Double
  let endAngle: Double
  let colorIndex: Int
}

/// 磁盘分析纯逻辑规则
enum DiskAnalyzerPolicy {

  /// 扫描根目录 `/` 时必须跳过的 APFS 镜像/虚拟挂载点与内核伪目录（防止双倍/三倍统计或挂起）
  /// 说明：`/.nofollow` 与 `/.resolve` 为 macOS 路径解析伪目录，与 `/` 共享同一
  /// `volumeIdentifier` 且 `isSymbolicLink == false`；若不显式跳过，会镜像整个 `/` 并
  /// 以 `/.nofollow/System/Volumes/Data` 绕过 `/System/Volumes` 前缀重复统计 Data 卷。
  static let rootSkippedPaths: Set<String> = [
    "/System/Volumes",
    "/Volumes",
    "/dev",
    "/net",
    "/home",
    "/.vol",
    "/.nofollow",
    "/.resolve",
  ]

  /// 判断扫描时是否应跳过指定路径
  static func shouldSkipPath(_ path: String, scanRoot: String) -> Bool {
    let normalized = (path as NSString).standardizingPath
    if scanRoot == "/" {
      for skipped in rootSkippedPaths {
        if normalized == skipped || normalized.hasPrefix(skipped + "/") {
          return true
        }
      }
    }
    return false
  }

  /// 是否允许在磁盘分析界面里执行删除（严禁删根目录、用户主目录及系统核心目录）
  static func canDelete(path: String, homeDirectory: String) -> Bool {
    let normalized = (path as NSString).standardizingPath
    let home = (homeDirectory as NSString).standardizingPath
    guard normalized.hasPrefix("/") else { return false }

    let forbiddenExact: Set<String> = [
      "/", "/Applications", "/Applications/Utilities", "/Library", "/System",
      "/Users", "/usr", "/bin", "/sbin", "/var", "/etc", "/private", "/Volumes",
      home,
      home + "/Library",
      home + "/Desktop",
      home + "/Documents",
      home + "/Downloads",
      home + "/Pictures",
      home + "/Movies",
      home + "/Music",
      home + "/Applications",
    ]
    if forbiddenExact.contains(normalized) { return false }

    let forbiddenPrefixes = ["/System/", "/usr/", "/bin/", "/sbin/", "/dev/"]
    for prefix in forbiddenPrefixes where normalized.hasPrefix(prefix) {
      return false
    }
    return true
  }

  /// 为当前节点构建双层旭日图扇区（每层最多保留 maxTopSlices 个大扇区，其余聚合为「其他」）
  static func buildSunburstSlices(
    for rootNode: DiskNode,
    maxTopSlices: Int = 10,
    minFraction: Double = 0.015
  ) -> [SunburstSlice] {
    let total = Double(max(1, rootNode.sizeBytes))
    let fullCircle = Double.pi * 2.0
    let startOffset = -Double.pi / 2.0

    let sortedChildren = rootNode.children
      .filter { $0.sizeBytes > 0 }
      .sorted { $0.sizeBytes > $1.sizeBytes }
    guard !sortedChildren.isEmpty else { return [] }

    var innerItems: [(node: DiskNode?, name: String, size: UInt64, colorIndex: Int)] = []
    var otherSize: UInt64 = 0

    for (idx, child) in sortedChildren.enumerated() {
      let fraction = Double(child.sizeBytes) / total
      if idx < maxTopSlices && (fraction >= minFraction || idx < 5) {
        innerItems.append((child, child.name, child.sizeBytes, idx))
      } else {
        otherSize = otherSize &+ child.sizeBytes
      }
    }
    if otherSize > 0 {
      innerItems.append((nil, "其他较小项目", otherSize, -1))
    }

    var slices: [SunburstSlice] = []
    var angle = startOffset

    for item in innerItems {
      let span = max(0.008, (Double(item.size) / total) * fullCircle)
      let segStart = angle
      let segEnd = min(startOffset + fullCircle, angle + span)
      angle = segEnd

      let nodeID = item.node?.id ?? "\(rootNode.id)#other"
      let path = item.node?.path ?? rootNode.path
      let isDir = item.node?.isDirectory ?? false
      let isSynthetic = item.node == nil || (item.node?.isSyntheticGroup ?? false)
      let pct = Double(item.size) / total * 100.0

      slices.append(SunburstSlice(
        id: "d1:\(nodeID)",
        nodeID: nodeID,
        name: item.name,
        path: path,
        isDirectory: isDir,
        isSyntheticGroup: isSynthetic,
        sizeBytes: item.size,
        percent: pct,
        depth: 1,
        startAngle: segStart,
        endAngle: segEnd,
        colorIndex: item.colorIndex
      ))

      // 为足够宽的内环目录扇区绘制第 2 层（孙级大目录/大文件）
      if let node = item.node, node.isDirectory, span >= 0.14, !node.children.isEmpty {
        let subTotal = Double(max(1, node.sizeBytes))
        let subSorted = node.children.filter { $0.sizeBytes > 0 }.sorted { $0.sizeBytes > $1.sizeBytes }
        var subAngle = segStart
        var subOther: UInt64 = 0
        var subAdded = 0
        for sub in subSorted {
          let subFrac = Double(sub.sizeBytes) / subTotal
          let subSpan = subFrac * (segEnd - segStart)
          if subAdded < 5 && subSpan >= 0.04 {
            let sEnd = min(segEnd, subAngle + subSpan)
            slices.append(SunburstSlice(
              id: "d2:\(sub.id)",
              nodeID: sub.id,
              name: sub.name,
              path: sub.path,
              isDirectory: sub.isDirectory,
              isSyntheticGroup: sub.isSyntheticGroup,
              sizeBytes: sub.sizeBytes,
              percent: Double(sub.sizeBytes) / total * 100.0,
              depth: 2,
              startAngle: subAngle,
              endAngle: sEnd,
              colorIndex: item.colorIndex
            ))
            subAngle = sEnd
            subAdded += 1
          } else {
            subOther = subOther &+ sub.sizeBytes
          }
        }
        if subOther > 0 && segEnd - subAngle >= 0.03 {
          slices.append(SunburstSlice(
            id: "d2:\(node.id)#other",
            nodeID: node.id,
            name: "\(node.name) · 其他",
            path: node.path,
            isDirectory: false,
            isSyntheticGroup: true,
            sizeBytes: subOther,
            percent: Double(subOther) / total * 100.0,
            depth: 2,
            startAngle: subAngle,
            endAngle: segEnd,
            colorIndex: item.colorIndex
          ))
        }
      }
    }

    return slices
  }

  /// 从根路径向目标路径生成面包屑链路
  static func breadcrumbChain(for node: DiskNode) -> [DiskNode] {
    var chain: [DiskNode] = []
    var cursor: DiskNode? = node
    while let current = cursor {
      chain.append(current)
      cursor = current.parent
    }
    return chain.reversed()
  }

  /// 从整棵树中扣减并移除被删除节点，同步更新所有祖先目录体积与文件数
  @discardableResult
  static func removeNodeFromTree(_ target: DiskNode) -> Bool {
    guard let parent = target.parent else { return false }
    let removedSize = target.sizeBytes
    let removedCount = target.fileCount
    parent.children.removeAll { $0.id == target.id }

    var cursor: DiskNode? = parent
    while let node = cursor {
      node.sizeBytes = node.sizeBytes >= removedSize ? node.sizeBytes - removedSize : 0
      node.fileCount = max(0, node.fileCount - removedCount)
      cursor = node.parent
    }
    return true
  }

  /// 格式化百分比（如 `42.5%`、`<0.1%`）
  static func formatPercent(_ pct: Double) -> String {
    if pct <= 0 { return "0%" }
    if pct < 0.1 { return "<0.1%" }
    return pct >= 10 ? String(format: "%.1f%%", pct) : String(format: "%.1f%%", pct)
  }

  /// 极坐标归一化角度差判断点是否在扇区内（用于悬停命中）
  static func normalizeAngle(_ angle: Double) -> Double {
    var a = angle
    let twoPi = Double.pi * 2.0
    while a < -Double.pi / 2.0 { a += twoPi }
    while a >= -Double.pi / 2.0 + twoPi { a -= twoPi }
    return a
  }
}
