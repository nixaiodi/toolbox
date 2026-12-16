// Copyright 2026 Toolbox. All rights reserved.
//
// FinderEnhancementPolicyTests.swift
// 访达增强纯逻辑门禁（覆盖新建模板、重名顺延、剪切状态过期/防误移、移动路径守卫、⌘X/⌘V 文本编辑保护）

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

private func assertFalse(_ cond: Bool, _ message: String) {
  assertTrue(!cond, message)
}

@main
enum FinderEnhancementPolicyTests {
  static func main() {
    // 1. 精简 6 种新建模板完整性
    assertEqual(
      FinderNewFileTemplate.allCases.map(\.fileExtension),
      ["txt", "md", "json", "docx", "xlsx", "pptx"],
      "新建文件模板应严格收敛为 txt/md/json/docx/xlsx/pptx 六种"
    )
    assertTrue(FinderNewFileTemplate.txt.bundledTemplateFileName == nil, "txt 无需二进制模板")
    assertTrue(FinderNewFileTemplate.json.initialTextData == Data("{}\n".utf8), "json 应预置合法空对象")
    assertEqual(FinderNewFileTemplate.docx.bundledTemplateFileName, "template.docx", "docx 应绑定最小模板资源")
    assertEqual(FinderNewFileTemplate.xlsx.bundledTemplateFileName, "template.xlsx", "xlsx 应绑定最小模板资源")
    assertEqual(FinderNewFileTemplate.pptx.bundledTemplateFileName, "template.pptx", "pptx 应绑定最小模板资源")
    assertEqual(
      FinderEnhancementPolicy.resolveNewFileTemplate(tag: 0, title: "纯文本 (.txt)"),
      .txt,
      "即使 XPC 菜单回调丢失 tag/representedObject，也应能通过标题准确还原 .txt 模板"
    )
    assertEqual(
      FinderEnhancementPolicy.resolveNewFileTemplate(tag: 4, title: ""),
      .docx,
      "标题缺失时应通过 1-based tag 准确还原模板"
    )
    assertEqual(
      FinderEnhancementPolicy.resolveNewFileTemplate(tag: 0, title: "不存在"),
      nil,
      "无效 tag 与无效标题应返回 nil"
    )

    // 2. 重名防覆盖与大小写不敏感校验
    assertEqual(
      FinderEnhancementPolicy.uniqueFilename(baseName: "未命名文本", fileExtension: "txt", existingNames: []),
      "未命名文本.txt",
      "空目录应返回基础文件名"
    )
    assertEqual(
      FinderEnhancementPolicy.uniqueFilename(
        baseName: "新建配置",
        fileExtension: "json",
        existingNames: ["新建配置.JSON", "新建配置 2.json"]
      ),
      "新建配置 3.json",
      "重名判断应大小写不敏感并递增编号"
    )

    // 3. 剪切状态与剪贴板 changeCount 绑定校验
    let now: TimeInterval = 1_800_000_000
    let cut = FinderCutState(
      changeCount: 42,
      filePaths: ["/Users/test/Desktop/a.txt"],
      createdAt: now,
      sourceKind: .hotkey
    )
    assertTrue(cut.isValid(currentChangeCount: 42, now: now + 60), "changeCount 一致且未过期应有效")
    assertFalse(cut.isValid(currentChangeCount: 43, now: now + 60), "系统剪贴板变化后剪切态必须失效")
    assertFalse(
      cut.isValid(currentChangeCount: 42, now: now + FinderCutState.maxLifetimeSeconds + 1),
      "超过最长有效时间后剪切态应失效"
    )
    assertFalse(
      FinderCutState(changeCount: 42, filePaths: [], createdAt: now, sourceKind: .contextMenu)
        .isValid(currentChangeCount: 42, now: now),
      "空文件列表不得视为有效剪切态"
    )

    // 4. 移动目标路径安全性校验
    let movable = FinderEnhancementPolicy.movablePaths(
      sources: [
        "/Users/test/Docs/folderA",
        "/Users/test/Docs/folderAB",
        "/Users/test/Target/alreadyHere.txt",
        "/Users/test/Docs/note.md",
        "/Users/test/Docs/note.md",
      ],
      toDirectory: "/Users/test/Docs/folderA/sub"
    )
    assertEqual(
      movable,
      ["/Users/test/Docs/folderAB", "/Users/test/Target/alreadyHere.txt", "/Users/test/Docs/note.md"],
      "应拦截移入自身子目录，同时不得前缀误伤同名兄弟目录 folderAB 且自动去重"
    )
    assertEqual(
      FinderEnhancementPolicy.movablePaths(
        sources: ["/Users/test/Target/file.txt"],
        toDirectory: "/Users/test/Target"
      ),
      [],
      "已在目标目录内的文件原地移动应过滤"
    )

    // 5. ⌘X / ⌘V 键盘拦截与文本编辑保护
    assertEqual(
      FinderEnhancementPolicy.keyDecision(
        isEnabled: true,
        isPaused: false,
        isCleaningModeActive: false,
        isFinderFrontmost: true,
        focusedRole: "AXOutline",
        keyCode: FinderEnhancementPolicy.keyCodeX,
        hasCommand: true,
        hasShift: false,
        hasControl: false,
        hasOption: false,
        hasValidCutState: false
      ),
      .interceptCut,
      "Finder 文件列表内按 ⌘X 应触发剪切拦截"
    )
    assertEqual(
      FinderEnhancementPolicy.keyDecision(
        isEnabled: true,
        isPaused: false,
        isCleaningModeActive: false,
        isFinderFrontmost: true,
        focusedRole: "AXTextField",
        keyCode: FinderEnhancementPolicy.keyCodeX,
        hasCommand: true,
        hasShift: false,
        hasControl: false,
        hasOption: false,
        hasValidCutState: true
      ),
      .passthrough,
      "重命名文件输入框内按 ⌘X 必须放行原生文本剪切"
    )
    assertEqual(
      FinderEnhancementPolicy.keyDecision(
        isEnabled: true,
        isPaused: false,
        isCleaningModeActive: false,
        isFinderFrontmost: true,
        focusedRole: "AXSearchField",
        keyCode: FinderEnhancementPolicy.keyCodeV,
        hasCommand: true,
        hasShift: false,
        hasControl: false,
        hasOption: false,
        hasValidCutState: true
      ),
      .passthrough,
      "搜索框内按 ⌘V 必须放行原生文本粘贴"
    )
    assertEqual(
      FinderEnhancementPolicy.keyDecision(
        isEnabled: true,
        isPaused: false,
        isCleaningModeActive: false,
        isFinderFrontmost: true,
        focusedRole: "AXList",
        keyCode: FinderEnhancementPolicy.keyCodeV,
        hasCommand: true,
        hasShift: false,
        hasControl: false,
        hasOption: false,
        hasValidCutState: true
      ),
      .interceptPasteMove,
      "持有有效剪切态且在文件视图按 ⌘V 应拦截并转译为移动"
    )
    assertEqual(
      FinderEnhancementPolicy.keyDecision(
        isEnabled: true,
        isPaused: false,
        isCleaningModeActive: false,
        isFinderFrontmost: true,
        focusedRole: "AXList",
        keyCode: FinderEnhancementPolicy.keyCodeV,
        hasCommand: true,
        hasShift: false,
        hasControl: false,
        hasOption: false,
        hasValidCutState: false
      ),
      .passthrough,
      "普通复制态（无剪切标记）按 ⌘V 必须原样放行"
    )
    assertEqual(
      FinderEnhancementPolicy.keyDecision(
        isEnabled: true,
        isPaused: false,
        isCleaningModeActive: false,
        isFinderFrontmost: false,
        focusedRole: "AXList",
        keyCode: FinderEnhancementPolicy.keyCodeX,
        hasCommand: true,
        hasShift: false,
        hasControl: false,
        hasOption: false,
        hasValidCutState: false
      ),
      .passthrough,
      "非 Finder 前台绝对不能拦截 ⌘X"
    )

    // 6. 右键「复制路径」格式化（去空、标准化、去重、多选换行）
    assertEqual(
      FinderEnhancementPolicy.formatCopiedPaths(from: []),
      nil,
      "空路径数组应返回 nil"
    )
    assertEqual(
      FinderEnhancementPolicy.formatCopiedPaths(from: ["  ", "\n"]),
      nil,
      "纯空白路径应过滤后返回 nil"
    )
    assertEqual(
      FinderEnhancementPolicy.formatCopiedPaths(from: ["/Users/test/Desktop/a.txt"]),
      "/Users/test/Desktop/a.txt",
      "单个文件路径应原样返回 POSIX 路径"
    )
    assertEqual(
      FinderEnhancementPolicy.formatCopiedPaths(from: [
        "/Users/test/Docs/",
        "/Users/test/Docs",
        "/Users/test/Notes/readme.md",
        "/",
      ]),
      "/Users/test/Docs\n/Users/test/Notes/readme.md\n/",
      "多路径应去除末尾斜杠并按原顺序去重换行拼接，且保留根目录 /"
    )

    // 7. pluginkit 扩展状态与多副本接管识别
    let bundleID = "com.toolbox.app.FinderSync"
    let currentExt = "/Users/chase/Build/工具箱.app/Contents/PlugIns/ToolboxFinderSync.appex"
    let appsExt = "/Applications/工具箱.app/Contents/PlugIns/ToolboxFinderSync.appex"

    assertEqual(
      FinderEnhancementPolicy.parseFinderExtensionState(
        pluginkitOutput: "     \(bundleID)(2.1.2)\tUUID1\t2026-12-10\t\(currentExt)\n-    \(bundleID)(2.1.2)\tUUID2\t2026-12-09\t\(appsExt)\n",
        expectedBundleID: bundleID,
        preferredExtensionPath: currentExt
      ),
      .disabled,
      "无 + 前缀记录时应判定为未开启"
    )
    assertEqual(
      FinderEnhancementPolicy.parseFinderExtensionState(
        pluginkitOutput: "+    \(bundleID)(2.1.2)\tUUID1\t2026-12-10\t\(currentExt)\n",
        expectedBundleID: bundleID,
        preferredExtensionPath: currentExt
      ),
      .enabledActive,
      "当前应用内嵌扩展有 + 启用记录时应判定为已就绪"
    )
    assertEqual(
      FinderEnhancementPolicy.parseFinderExtensionState(
        pluginkitOutput: "+    \(bundleID)(2.1.2)\tUUID2\t2026-12-09\t\(appsExt)\n     \(bundleID)(2.1.2)\tUUID1\t2026-12-10\t\(currentExt)\n",
        expectedBundleID: bundleID,
        preferredExtensionPath: currentExt
      ),
      .enabledOtherCopy(activeAppPath: "/Applications/工具箱.app"),
      "其他路径副本持有 + 启用记录时仍应判定已开启并指明提供方应用路径"
    )

    // 8. 跨进程新建文件与复制路径桥接负载校验
    let req = FinderCreateFileRequest(
      templateRawValue: "docx",
      directoryPath: "/Users/test/Documents",
      createdAt: now
    )
    assertEqual(req.template, .docx, "有效模板 rawValue 应正确解析")
    assertTrue(req.isValid(now: now + 5), "有效期内的新建请求应有效")
    assertFalse(
      req.isValid(now: now + FinderCreateFileRequest.maxLifetimeSeconds + 1),
      "超期的新建请求应失效，避免陈旧剪贴板误触发"
    )
    assertFalse(
      FinderCreateFileRequest(templateRawValue: "unknown", directoryPath: "/Users/test", createdAt: now)
        .isValid(now: now),
      "非法模板名必须判定无效"
    )
    assertFalse(
      FinderCreateFileRequest(templateRawValue: "txt", directoryPath: "", createdAt: now)
        .isValid(now: now),
      "空目标目录必须判定无效"
    )

    let copyFb = FinderCopyPathsFeedback(count: 2, firstName: "a.txt", createdAt: now)
    assertTrue(copyFb.isValid(now: now + 1), "有效期内且 count > 0 的复制反馈应有效")
    assertFalse(
      FinderCopyPathsFeedback(count: 0, firstName: "", createdAt: now).isValid(now: now),
      "count <= 0 的复制反馈应无效"
    )
    assertFalse(
      copyFb.isValid(now: now + FinderCopyPathsFeedback.maxLifetimeSeconds + 1),
      "超期的复制反馈应失效"
    )

    print("FinderEnhancementPolicyTests: all assertions passed")
  }
}
