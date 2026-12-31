// Copyright 2026 Toolbox. All rights reserved.
//
// JunkCleanerPolicyTests.swift
// 垃圾清理纯逻辑门禁测试（硬黑名单、分类分流、运行中匹配、删除路径越界防护）

import Foundation

@main
struct JunkCleanerPolicyTests {
  static func assertTrue(_ cond: Bool, _ msg: String) {
    if !cond {
      fputs("FAIL: \(msg)\n", stderr)
      exit(1)
    }
  }

  static func main() {
    let home = "/Users/tester"

    // 1. 硬黑名单保护
    assertTrue(JunkCleanerPolicy.isProtectedEntryName("com.apple.Safari"), "必须保护 com.apple.Safari")
    assertTrue(JunkCleanerPolicy.isProtectedEntryName("com.apple.helpd"), "必须保护 com.apple.helpd")
    assertTrue(JunkCleanerPolicy.isProtectedEntryName("com.toolbox.app"), "必须保护工具箱自身")
    assertTrue(JunkCleanerPolicy.isProtectedEntryName("com.tencent.xinWeChat"), "必须保护微信")
    assertTrue(JunkCleanerPolicy.isProtectedEntryName("com.tencent.WeWorkMac"), "必须保护企业微信")
    assertTrue(JunkCleanerPolicy.isProtectedEntryName("GeoServices"), "必须保护 GeoServices")
    assertTrue(JunkCleanerPolicy.isProtectedEntryName(""), "空名必须保护")
    assertTrue(JunkCleanerPolicy.isProtectedEntryName(".."), ".. 必须保护")
    assertTrue(!JunkCleanerPolicy.isProtectedEntryName("prism-browser"), "普通第三方浏览器缓存不应误保护")
    assertTrue(!JunkCleanerPolicy.isProtectedEntryName("netcatty-updater"), "更新器残留不应误保护")

    // 2. 分类分流
    assertTrue(JunkCleanerPolicy.classifyLibraryCacheEntry(name: "com.apple.dt.Xcode") == nil, "apple 前缀缓存跳过")
    assertTrue(JunkCleanerPolicy.classifyLibraryCacheEntry(name: "netcatty-updater") == .updater, "识别更新残留")
    assertTrue(JunkCleanerPolicy.classifyLibraryCacheEntry(name: "@deepseek-aidsh-desktop-updater") == .updater, "识别 scoped 更新残留")
    assertTrue(JunkCleanerPolicy.classifyLibraryCacheEntry(name: "com.foo.bar.ShipIt") == .updater, "识别 ShipIt 更新残留")
    assertTrue(JunkCleanerPolicy.classifyLibraryCacheEntry(name: "ms-playwright") == .devCache, "识别 playwright 开发缓存")
    assertTrue(JunkCleanerPolicy.classifyLibraryCacheEntry(name: "pip") == .devCache, "识别 pip 开发缓存")
    assertTrue(JunkCleanerPolicy.classifyLibraryCacheEntry(name: "Homebrew") == .devCache, "识别 Homebrew 开发缓存")
    assertTrue(JunkCleanerPolicy.classifyLibraryCacheEntry(name: "prism-browser") == .appCache, "识别普通应用缓存")

    // 3. 默认勾选策略
    assertTrue(JunkCleanerPolicy.shouldDefaultSelect(category: .updater, isRunning: false), "未运行更新残留默认勾选")
    assertTrue(!JunkCleanerPolicy.shouldDefaultSelect(category: .updater, isRunning: true), "运行中更新残留默认不勾")
    assertTrue(JunkCleanerPolicy.shouldDefaultSelect(category: .logs, isRunning: false), "旧日志默认勾选")
    assertTrue(JunkCleanerPolicy.shouldDefaultSelect(category: .appCache, isRunning: false), "未运行应用缓存默认勾选")
    assertTrue(!JunkCleanerPolicy.shouldDefaultSelect(category: .appCache, isRunning: true), "运行中应用缓存默认不勾")
    assertTrue(!JunkCleanerPolicy.shouldDefaultSelect(category: .devCache, isRunning: false), "开发缓存默认不勾")
    assertTrue(!JunkCleanerPolicy.shouldDefaultSelect(category: .trash, isRunning: false), "废纸篓默认不勾")

    // 4. 旧日志时间判定
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    assertTrue(JunkCleanerPolicy.isOldLog(modificationDate: now.addingTimeInterval(-8 * 86_400), now: now), "8天前日志算旧日志")
    assertTrue(!JunkCleanerPolicy.isOldLog(modificationDate: now.addingTimeInterval(-2 * 86_400), now: now), "2天前日志不算旧日志")
    assertTrue(!JunkCleanerPolicy.isOldLog(modificationDate: nil, now: now), "无修改时间不视为旧日志")

    // 5. 运行中应用匹配
    let bids: Set<String> = ["com.google.antigravity", "com.prism.browser"]
    let names: Set<String> = ["Prism Browser", "Antigravity"]
    assertTrue(JunkCleanerPolicy.isEntryMatchingRunningApp(entryName: "prism-browser", runningBundleIDs: bids, runningAppNames: names), "横线命名匹配运行中应用")
    assertTrue(JunkCleanerPolicy.isEntryMatchingRunningApp(entryName: "com.google.antigravity", runningBundleIDs: bids, runningAppNames: names), "bundleID 精确匹配")
    assertTrue(!JunkCleanerPolicy.isEntryMatchingRunningApp(entryName: "netcatty-updater", runningBundleIDs: bids, runningAppNames: names), "无关软件不误判")

    // 6. 删除路径安全白名单
    assertTrue(JunkCleanerPolicy.isSafeDeletionPath("\(home)/Library/Caches/prism-browser", homeDirectory: home), "允许删普通缓存子项")
    assertTrue(JunkCleanerPolicy.isSafeDeletionPath("\(home)/Library/Caches/netcatty-updater", homeDirectory: home), "允许删更新残留")
    assertTrue(JunkCleanerPolicy.isSafeDeletionPath("\(home)/Library/Logs/OldApp", homeDirectory: home), "允许删普通旧日志")
    assertTrue(JunkCleanerPolicy.isSafeDeletionPath("\(home)/.Trash/foo.dmg", homeDirectory: home), "允许删废纸篓子项")
    assertTrue(JunkCleanerPolicy.isSafeDeletionPath("\(home)/.cache", homeDirectory: home), "允许删 ~/.cache")
    assertTrue(JunkCleanerPolicy.isSafeDeletionPath("\(home)/Library/Developer/Xcode/DerivedData", homeDirectory: home), "允许删 DerivedData")

    assertTrue(!JunkCleanerPolicy.isSafeDeletionPath("/", homeDirectory: home), "严禁删根目录")
    assertTrue(!JunkCleanerPolicy.isSafeDeletionPath(home, homeDirectory: home), "严禁删用户主目录")
    assertTrue(!JunkCleanerPolicy.isSafeDeletionPath("\(home)/Documents/report.pdf", homeDirectory: home), "严禁删文稿")
    assertTrue(!JunkCleanerPolicy.isSafeDeletionPath("\(home)/Desktop", homeDirectory: home), "严禁删桌面")
    assertTrue(!JunkCleanerPolicy.isSafeDeletionPath("\(home)/Library/Application Support/WeChat", homeDirectory: home), "严禁删 Application Support")
    assertTrue(!JunkCleanerPolicy.isSafeDeletionPath("\(home)/Library/Caches", homeDirectory: home), "严禁删 Caches 根目录本身")
    assertTrue(!JunkCleanerPolicy.isSafeDeletionPath("\(home)/Library/Logs", homeDirectory: home), "严禁删 Logs 根目录本身")
    assertTrue(!JunkCleanerPolicy.isSafeDeletionPath("\(home)/.Trash", homeDirectory: home), "严禁删废纸篓根目录本身")
    assertTrue(!JunkCleanerPolicy.isSafeDeletionPath("\(home)/Library/Caches/com.apple.Safari", homeDirectory: home), "严禁删苹果系统缓存")
    assertTrue(!JunkCleanerPolicy.isSafeDeletionPath("\(home)/Library/Caches/com.tencent.xinWeChat", homeDirectory: home), "严禁删微信缓存")
    assertTrue(!JunkCleanerPolicy.isSafeDeletionPath("\(home)/Library/Caches/../Documents/secret", homeDirectory: home), "严禁 .. 越界")
    assertTrue(!JunkCleanerPolicy.isSafeDeletionPath("\(home)/Library/Caches/com.toolbox.app", homeDirectory: home), "严禁删工具箱自身缓存")

    print("JunkCleanerPolicyTests: ALL PASSED")
  }
}
