// Copyright 2026 Toolbox. All rights reserved.
//
// DiskAnalyzerPolicyTests.swift
// 磁盘分析纯逻辑策略门禁单测

import Foundation

@main
struct DiskAnalyzerPolicyTests {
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
    // 1. APFS 根目录镜像/挂载点跳过规则（防双倍统计）
    assertTrue(DiskAnalyzerPolicy.shouldSkipPath("/System/Volumes", scanRoot: "/"), "扫描根目录必须跳过 /System/Volumes")
    assertTrue(DiskAnalyzerPolicy.shouldSkipPath("/System/Volumes/Data", scanRoot: "/"), "扫描根目录必须跳过 Data 镜像")
    assertTrue(DiskAnalyzerPolicy.shouldSkipPath("/.nofollow", scanRoot: "/"), "扫描根目录必须跳过 /.nofollow 伪目录")
    assertTrue(DiskAnalyzerPolicy.shouldSkipPath("/.nofollow/Users", scanRoot: "/"), "扫描根目录必须跳过 /.nofollow 子路径")
    assertTrue(DiskAnalyzerPolicy.shouldSkipPath("/.nofollow/System/Volumes/Data", scanRoot: "/"), "扫描根目录必须跳过 /.nofollow 镜像的 Data 卷")
    assertTrue(DiskAnalyzerPolicy.shouldSkipPath("/.resolve", scanRoot: "/"), "扫描根目录必须跳过 /.resolve 伪目录")
    assertTrue(DiskAnalyzerPolicy.shouldSkipPath("/Volumes/ExternalSSD", scanRoot: "/"), "扫描根目录必须跳过外接卷")
    assertTrue(!DiskAnalyzerPolicy.shouldSkipPath("/Users/test", scanRoot: "/"), "正常用户目录不得跳过")
    assertTrue(!DiskAnalyzerPolicy.shouldSkipPath("/Volumes/ExternalSSD/Project", scanRoot: "/Volumes/ExternalSSD"), "用户主动选择外接卷时不得跳过")

    // 2. 安全删除黑名单
    let home = "/Users/tester"
    assertTrue(!DiskAnalyzerPolicy.canDelete(path: "/", homeDirectory: home), "禁止删除根目录")
    assertTrue(!DiskAnalyzerPolicy.canDelete(path: home, homeDirectory: home), "禁止删除用户主目录")
    assertTrue(!DiskAnalyzerPolicy.canDelete(path: "\(home)/Library", homeDirectory: home), "禁止删除 ~/Library")
    assertTrue(!DiskAnalyzerPolicy.canDelete(path: "\(home)/Downloads", homeDirectory: home), "禁止删除下载目录本身")
    assertTrue(!DiskAnalyzerPolicy.canDelete(path: "/System/Library", homeDirectory: home), "禁止删除 /System")
    assertTrue(DiskAnalyzerPolicy.canDelete(path: "\(home)/Downloads/big.dmg", homeDirectory: home), "允许删除下载目录下的大文件")
    assertTrue(DiskAnalyzerPolicy.canDelete(path: "\(home)/Library/Caches/SomeApp", homeDirectory: home), "允许删除缓存子目录")

    // 3. 旭日图扇区生成与节点删除回退计算
    let root = DiskNode(path: "/Users/tester", name: "tester", isDirectory: true, sizeBytes: 1000, fileCount: 10)
    let subA = DiskNode(path: "/Users/tester/A", name: "A", isDirectory: true, sizeBytes: 700, fileCount: 6)
    let subA1 = DiskNode(path: "/Users/tester/A/1", name: "1", isDirectory: false, sizeBytes: 500, fileCount: 1)
    let subA2 = DiskNode(path: "/Users/tester/A/2", name: "2", isDirectory: false, sizeBytes: 200, fileCount: 5)
    subA1.parent = subA
    subA2.parent = subA
    subA.children = [subA1, subA2]
    let subB = DiskNode(path: "/Users/tester/B", name: "B", isDirectory: false, sizeBytes: 300, fileCount: 4)
    subA.parent = root
    subB.parent = root
    root.children = [subA, subB]

    let slices = DiskAnalyzerPolicy.buildSunburstSlices(for: root)
    assertTrue(slices.contains { $0.depth == 1 && $0.name == "A" }, "应包含内环 A")
    assertTrue(slices.contains { $0.depth == 1 && $0.name == "B" }, "应包含内环 B")
    assertTrue(slices.contains { $0.depth == 2 && $0.name == "1" }, "应包含外环孙级 1")

    // 删除 subA1 后祖先 A 与 root 的体积与文件数同步扣减
    let removed = DiskAnalyzerPolicy.removeNodeFromTree(subA1)
    assertTrue(removed, "删除节点应返回 true")
    assertEqual(subA.sizeBytes, 200, "父目录 A 体积应扣减为 200")
    assertEqual(root.sizeBytes, 500, "根目录体积应扣减为 500")
    assertEqual(root.fileCount, 9, "根目录文件数应扣减为 9")

    // 4. 面包屑路径链
    let chain = DiskAnalyzerPolicy.breadcrumbChain(for: subA2)
    assertEqual(chain.map(\.name), ["tester", "A", "2"], "面包屑顺序应从根到当前")

    print("DiskAnalyzerPolicyTests: ALL PASSED")
  }
}
