// Copyright 2026 Toolbox. All rights reserved.
//
// AppUninstallerPolicyTests.swift
// 软件卸载残留匹配与安全黑名单门禁单测

import Foundation

@main
struct AppUninstallerPolicyTests {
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
    // 1. 候选名清洗（剔除泛用词与过短名）
    let names = AppUninstallerPolicy.normalizedCandidateNames(
      appName: "WeChat",
      executableName: "WeChat",
      bundleDisplayName: "微信"
    )
    assertTrue(names.contains("wechat"), "应保留 WeChat")
    assertTrue(names.contains("微信"), "应保留 2 字中文名")

    let genericNames = AppUninstallerPolicy.normalizedCandidateNames(
      appName: "App",
      executableName: "Go",
      bundleDisplayName: "Tools"
    )
    assertEqual(genericNames, [], "泛用词或过短英文名不得用于模糊匹配")

    // 2. Bundle ID 与前缀边界匹配
    assertTrue(
      AppUninstallerPolicy.matchesEntry(
        entryName: "com.tencent.xinWeChat.plist",
        bundleID: "com.tencent.xinWeChat",
        candidateNames: names,
        category: .preferences
      ),
      "应匹配 Bundle ID .plist"
    )
    assertTrue(
      AppUninstallerPolicy.matchesEntry(
        entryName: "group.com.tencent.xinWeChat",
        bundleID: "com.tencent.xinWeChat",
        candidateNames: names,
        category: .groupContainer
      ),
      "应匹配 group. 前缀共享容器"
    )
    assertTrue(
      !AppUninstallerPolicy.matchesEntry(
        entryName: "com.tencent.xinWeChatFake",
        bundleID: "com.tencent.xinWeChat",
        candidateNames: names,
        category: .appSupport
      ),
      "无分隔符粘连不得误匹配"
    )
    assertTrue(
      !AppUninstallerPolicy.matchesEntry(
        entryName: "WeChatExtraRandom",
        bundleID: "com.tencent.xinWeChat",
        candidateNames: names,
        category: .container
      ),
      "沙盒容器类别禁止宽松前缀匹配"
    )
    assertTrue(
      AppUninstallerPolicy.matchesEntry(
        entryName: "WeChat",
        bundleID: "com.tencent.xinWeChat",
        candidateNames: names,
        category: .appSupport
      ),
      "应用数据目录应精确匹配应用名"
    )

    // 3. 系统应用与自身保护
    assertTrue(!AppUninstallerPolicy.shouldAllowUninstall(appPath: "/System/Applications/Notes.app", bundleID: "com.apple.Notes"), "禁止卸载系统应用")
    assertTrue(!AppUninstallerPolicy.shouldAllowUninstall(appPath: "/Applications/工具箱.app", bundleID: "com.toolbox.app"), "禁止卸载工具箱自身")
    assertTrue(AppUninstallerPolicy.shouldAllowUninstall(appPath: "/Applications/WeChat.app", bundleID: "com.tencent.xinWeChat"), "允许卸载第三方应用")

    // 4. 危险路径黑名单
    let home = "/Users/tester"
    assertTrue(!AppUninstallerPolicy.isSafeDeletionPath("/", homeDirectory: home), "禁止删除根目录")
    assertTrue(!AppUninstallerPolicy.isSafeDeletionPath("/Applications", homeDirectory: home), "禁止删除 /Applications")
    assertTrue(!AppUninstallerPolicy.isSafeDeletionPath("/Users/tester/Library", homeDirectory: home), "禁止删除 ~/Library")
    assertTrue(!AppUninstallerPolicy.isSafeDeletionPath("/Users/tester/Library/Caches", homeDirectory: home), "禁止删除 ~/Library/Caches 本身")
    assertTrue(!AppUninstallerPolicy.isSafeDeletionPath("/System/Library/CoreServices/Finder.app", homeDirectory: home), "禁止删除 /System 下文件")
    assertTrue(AppUninstallerPolicy.isSafeDeletionPath("/Applications/WeChat.app", homeDirectory: home), "允许删除 /Applications/WeChat.app")
    assertTrue(AppUninstallerPolicy.isSafeDeletionPath("/Users/tester/Library/Caches/com.tencent.xinWeChat", homeDirectory: home), "允许删除缓存子项")

    // 5. 同源兄弟组件匹配（例如腾讯柠檬 com.tencent.Lemon → com.tencent.LemonMonitor / LemonUpdate / LemonMonitor.log）
    let lemonNames = AppUninstallerPolicy.normalizedCandidateNames(
      appName: "Tencent Lemon",
      executableName: "Tencent Lemon",
      bundleDisplayName: "腾讯柠檬"
    )
    assertTrue(
      AppUninstallerPolicy.matchesEntry(
        entryName: "com.tencent.LemonMonitor",
        bundleIDs: ["com.tencent.Lemon"],
        candidateNames: lemonNames,
        category: .appSupport
      ),
      "主 Bundle ID 应命中同源 Monitor 兄弟组件"
    )
    assertTrue(
      AppUninstallerPolicy.matchesEntry(
        entryName: "com.tencent.LemonUpdate.plist",
        bundleIDs: ["com.tencent.Lemon"],
        candidateNames: lemonNames,
        category: .preferences
      ),
      "主 Bundle ID 应命中同源 Update 兄弟组件 plist"
    )
    assertTrue(
      !AppUninstallerPolicy.matchesEntry(
        entryName: "com.tencent.Lemonade",
        bundleIDs: ["com.tencent.Lemon"],
        candidateNames: lemonNames,
        category: .appSupport
      ),
      "非白名单后缀不得误匹配"
    )
    assertTrue(
      AppUninstallerPolicy.matchesEntry(
        entryName: "LemonMonitor.log",
        bundleIDs: ["com.tencent.Lemon", "com.tencent.LemonMonitor"],
        candidateNames: lemonNames + ["lemonmonitor"],
        category: .logs
      ),
      "内嵌 LoginItem 名称应命中对应日志"
    )

    // 6. Shell 单引号安全转义
    assertEqual(
      AppUninstallerPolicy.shellSingleQuoted("/Applications/It's App.app"),
      "'/Applications/It'\\''s App.app'",
      "单引号必须正确转义"
    )

    print("AppUninstallerPolicyTests: ALL PASSED")
  }
}
