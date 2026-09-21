// Copyright 2026 Toolbox. All rights reserved.
//
// EdgeDockPersistedSessionTests.swift
// 保护 P1-5 的持久化 schema 契约：**旧版本写入的记录必须仍能整份解码**。
//
// 这是最容易自伤的一处改动：给 Codable 结构新增非可选字段会让旧数据整体
// 解码失败，而 recoverPersistedSessions 用 `try?` 吞掉错误 → 升级后首次启动
// 一个吸附窗口都不恢复（静默的数据丢失）。本用例把该契约钉死。

import Foundation

@main
struct EdgeDockPersistedSessionTests {
  static func main() {
    // 1. 旧版本（无 preDockFrame* 键）写出的记录必须能整份解码
    let legacyJSON = """
    [{"pid":123,"windowID":456,"bundleID":"com.apple.Safari","appName":"Safari",\
    "windowTitle":"T","savedFrameX":100,"savedFrameY":200,"savedFrameW":800,\
    "savedFrameH":600,"edge":"left","screenID":"Built-in","colorIndex":0}]
    """.data(using: .utf8)!

    let legacy: [EdgeDockPersistedSession]
    do {
      legacy = try JSONDecoder().decode([EdgeDockPersistedSession].self, from: legacyJSON)
    } catch {
      fatalError("旧记录必须仍可解码（新增字段必须保持 Optional）：\(error)")
    }
    precondition(legacy.count == 1, "旧记录条数必须保持")
    precondition(legacy[0].pid == 123 && legacy[0].windowID == 456, "旧记录字段必须保持")
    precondition(legacy[0].preDockFrame == nil, "旧记录没有 preDockFrame → 必须为 nil，不能解码失败")

    // 2. 新记录往返必须保持 preDockFrame
    let entry = EdgeDockPersistedSession(
      pid: 1, windowID: 2, bundleID: "b", appName: "a", windowTitle: "t",
      savedFrameX: 1, savedFrameY: 2, savedFrameW: 3, savedFrameH: 4,
      edge: "right", screenID: "s", colorIndex: 2,
      preDockFrameX: 10, preDockFrameY: 20, preDockFrameW: 800, preDockFrameH: 600
    )
    guard let data = try? JSONEncoder().encode([entry]),
          let roundTrip = try? JSONDecoder().decode([EdgeDockPersistedSession].self, from: data),
          roundTrip.count == 1 else {
      fatalError("新记录必须可往返编解码")
    }
    guard let frame = roundTrip[0].preDockFrame else {
      fatalError("往返后 preDockFrame 必须存在")
    }
    precondition(frame.origin.x == 10 && frame.origin.y == 20
                 && frame.size.width == 800 && frame.size.height == 600, "往返必须保持坐标")

    // 3. 字段残缺（只有 X）或尺寸非法不得被当成有效位置
    let partialJSON = """
    [{"pid":1,"windowID":2,"bundleID":"b","appName":"a","windowTitle":"t",\
    "savedFrameX":1,"savedFrameY":2,"savedFrameW":3,"savedFrameH":4,\
    "edge":"right","screenID":"s","colorIndex":0,"preDockFrameX":10}]
    """.data(using: .utf8)!
    guard let partial = try? JSONDecoder().decode([EdgeDockPersistedSession].self, from: partialJSON) else {
      fatalError("缺字段的记录必须仍可解码")
    }
    precondition(partial[0].preDockFrame == nil, "字段不全必须视为无 preDockFrame")

    let zeroSizeJSON = """
    [{"pid":1,"windowID":2,"bundleID":"b","appName":"a","windowTitle":"t",\
    "savedFrameX":1,"savedFrameY":2,"savedFrameW":3,"savedFrameH":4,\
    "edge":"right","screenID":"s","colorIndex":0,\
    "preDockFrameX":10,"preDockFrameY":20,"preDockFrameW":0,"preDockFrameH":0}]
    """.data(using: .utf8)!
    guard let zeroSize = try? JSONDecoder().decode([EdgeDockPersistedSession].self, from: zeroSizeJSON) else {
      fatalError("尺寸为 0 的记录必须仍可解码")
    }
    precondition(zeroSize[0].preDockFrame == nil, "尺寸非法必须视为无 preDockFrame")

    print("EDGE_DOCK_PERSISTED_SESSION_OK")
  }
}
