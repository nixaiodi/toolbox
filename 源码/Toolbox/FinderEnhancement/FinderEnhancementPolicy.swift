// Copyright 2026 Toolbox. All rights reserved.
//
// FinderEnhancementPolicy.swift
// 访达增强纯逻辑策略（新建文件模板、防重名、剪切状态校验、移动路径安全及快捷键判定）
//
// 零 AppKit 依赖，同时供主应用、ToolboxFinderSync 扩展与 ./build.sh 门禁复用。

import Foundation

/// 访达右键支持的新建文件类型（精简 6 种常用格式）
enum FinderNewFileTemplate: String, CaseIterable, Codable, Equatable {
  case txt
  case md
  case json
  case docx
  case xlsx
  case pptx

  /// 菜单展示名称
  var displayName: String {
    switch self {
    case .txt: return "纯文本 (.txt)"
    case .md: return "Markdown (.md)"
    case .json: return "JSON (.json)"
    case .docx: return "Word 文档 (.docx)"
    case .xlsx: return "Excel 表格 (.xlsx)"
    case .pptx: return "PowerPoint 演示 (.pptx)"
    }
  }

  /// 文件扩展名（不含点号）
  var fileExtension: String {
    rawValue
  }

  /// 默认新建基础文件名（不含扩展名）
  var defaultBaseName: String {
    switch self {
    case .txt: return "未命名文本"
    case .md: return "未命名文档"
    case .json: return "新建配置"
    case .docx: return "未命名文档"
    case .xlsx: return "未命名表格"
    case .pptx: return "未命名演示"
    }
  }

  /// SF Symbols 图标名
  var symbolName: String {
    switch self {
    case .txt: return "doc.text"
    case .md: return "doc.plaintext"
    case .json: return "curlybraces"
    case .docx: return "doc.richtext"
    case .xlsx: return "tablecells"
    case .pptx: return "play.rectangle"
    }
  }

  /// 内置模板资源名（文本类为 nil，Office 类需使用最小合法 OOXML 模板）
  var bundledTemplateFileName: String? {
    switch self {
    case .txt, .md, .json: return nil
    case .docx: return "template.docx"
    case .xlsx: return "template.xlsx"
    case .pptx: return "template.pptx"
    }
  }

  /// 文本类型默认初始内容
  var initialTextData: Data? {
    switch self {
    case .txt, .md:
      return Data()
    case .json:
      return Data("{}\n".utf8)
    case .docx, .xlsx, .pptx:
      return nil
    }
  }
}

/// 访达新建文件跨进程请求负载（通过命名剪贴板传递，避免沙盒剥离/拦截分布式通知 userInfo）
struct FinderCreateFileRequest: Codable, Equatable {
  let templateRawValue: String
  let directoryPath: String
  let createdAt: TimeInterval

  /// 单次菜单点击到主应用消费的合理最长有效期（60 秒，防止陈旧请求误触发）
  static let maxLifetimeSeconds: TimeInterval = 60

  var template: FinderNewFileTemplate? {
    FinderNewFileTemplate(rawValue: templateRawValue)
  }

  func isValid(now: TimeInterval) -> Bool {
    guard template != nil, !directoryPath.isEmpty else { return false }
    let elapsed = now - createdAt
    return elapsed >= -5 && elapsed <= Self.maxLifetimeSeconds
  }
}

/// 访达复制路径跨进程反馈负载（通过命名剪贴板传递）
struct FinderCopyPathsFeedback: Codable, Equatable {
  let count: Int
  let firstName: String
  let createdAt: TimeInterval

  static let maxLifetimeSeconds: TimeInterval = 60

  func isValid(now: TimeInterval) -> Bool {
    guard count > 0 else { return false }
    let elapsed = now - createdAt
    return elapsed >= -5 && elapsed <= Self.maxLifetimeSeconds
  }
}

/// 访达剪切状态快照（与系统剪贴板 changeCount 绑定）
struct FinderCutState: Codable, Equatable {
  enum SourceKind: String, Codable, Equatable {
    case hotkey
    case contextMenu
  }

  let changeCount: Int
  let filePaths: [String]
  let createdAt: TimeInterval
  let sourceKind: SourceKind

  /// 最长有效保留时间（12 小时）
  static let maxLifetimeSeconds: TimeInterval = 12 * 3_600

  /// 校验当前剪切态是否仍然有效（任一条件不满足即自动失效，防止误移动）
  func isValid(currentChangeCount: Int, now: TimeInterval) -> Bool {
    guard changeCount == currentChangeCount else { return false }
    guard !filePaths.isEmpty else { return false }
    let elapsed = now - createdAt
    if elapsed < -60 {
      return false
    }
    return elapsed <= Self.maxLifetimeSeconds
  }
}

/// 访达右键扩展的真实启用状态（综合 pluginkit 注册表与当前应用内嵌扩展副本比对）
enum FinderExtensionInstallState: Equatable {
  /// 系统未开启或未注册
  case disabled
  /// 已开启，且当前运行应用内嵌扩展即为系统激活副本（或未指定副本路径比对）
  case enabledActive
  /// 已在系统设置开启，但系统当前选举加载的是另一路径工具箱内的扩展副本
  case enabledOtherCopy(activeAppPath: String)

  var isEnabled: Bool {
    switch self {
    case .disabled:
      return false
    case .enabledActive, .enabledOtherCopy:
      return true
    }
  }

  var shadowedAppPath: String? {
    if case .enabledOtherCopy(let activeAppPath) = self {
      return activeAppPath
    }
    return nil
  }
}

/// 访达键盘事件拦截决策
enum FinderKeyDecision: Equatable {
  case passthrough
  case interceptCut
  case interceptPasteMove
}

/// 跨进程请求：由沙盒访达扩展投递给非沙盒主应用的「移动粘贴到目标目录」负载
struct FinderMovePasteRequest: Codable, Equatable {
  let directoryPath: String
  let createdAt: TimeInterval

  static let maxLifetimeSeconds: TimeInterval = 60

  func isValid(now: TimeInterval) -> Bool {
    guard !directoryPath.isEmpty else { return false }
    let age = now - createdAt
    return age >= -5 && age <= Self.maxLifetimeSeconds
  }
}

enum FinderEnhancementPolicy {

  /// 共享状态文件路径约定（放在 ~/Library/Application Support/Toolbox 下）
  static let cutStateFileName = "finder_cut_state.json"

  /// 分布式通知名称（主应用 <-> FinderSync 扩展）
  static let cutStateDidChangeNotification = "com.toolbox.finder.cutStateDidChange"
  static let requestExecuteCutMoveNotification = "com.toolbox.finder.requestExecuteCutMove"
  static let requestCreateNewFileNotification = "com.toolbox.finder.requestCreateNewFile"
  static let didCopyPathsNotification = "com.toolbox.finder.didCopyPaths"

  /// 虚拟键码常量（Carbon kVK_ANSI_X / kVK_ANSI_V）
  static let keyCodeX: Int64 = 7
  static let keyCodeV: Int64 = 9

  /// 文本输入控件 AX 角色集合（焦点在这些控件内时，⌘X/⌘V 必须放行给原生文本编辑）
  static let textInputRoles: Set<String> = [
    "AXTextField",
    "AXTextArea",
    "AXComboBox",
    "AXSearchField",
    "AXWebArea",
  ]

  /// 根据菜单项 tag（1-based）或标题解析对应的新建文件模板（跨 XPC 回调时 representedObject 会丢失，不可依赖）
  static func resolveNewFileTemplate(tag: Int, title: String) -> FinderNewFileTemplate? {
    if let byTitle = FinderNewFileTemplate.allCases.first(where: { $0.displayName == title }) {
      return byTitle
    }
    let index = tag - 1
    if index >= 0 && index < FinderNewFileTemplate.allCases.count {
      return FinderNewFileTemplate.allCases[index]
    }
    return nil
  }

  /// 根据已有文件名集合生成不冲突的新文件名（APFS 默认大小写不敏感，按小写比较）
  static func uniqueFilename(
    baseName: String,
    fileExtension: String,
    existingNames: Set<String>
  ) -> String {
    let normalizedExisting = Set(existingNames.map { $0.lowercased() })
    let extSuffix = fileExtension.isEmpty ? "" : ".\(fileExtension)"
    let firstCandidate = "\(baseName)\(extSuffix)"
    if !normalizedExisting.contains(firstCandidate.lowercased()) {
      return firstCandidate
    }
    var index = 2
    while true {
      let candidate = "\(baseName) \(index)\(extSuffix)"
      if !normalizedExisting.contains(candidate.lowercased()) {
        return candidate
      }
      index += 1
    }
  }

  /// 判断当前 AX 焦点元素是否处于文本编辑状态
  static func isTextInputFocused(role: String?) -> Bool {
    guard let role, !role.isEmpty else { return false }
    return textInputRoles.contains(role)
  }

  /// 决定是否拦截 Finder 前台按键（⌘X 剪切 / ⌘V 移动）
  static func keyDecision(
    isEnabled: Bool,
    isPaused: Bool,
    isCleaningModeActive: Bool,
    isFinderFrontmost: Bool,
    focusedRole: String?,
    keyCode: Int64,
    hasCommand: Bool,
    hasShift: Bool,
    hasControl: Bool,
    hasOption: Bool,
    hasValidCutState: Bool
  ) -> FinderKeyDecision {
    guard isEnabled, !isPaused, !isCleaningModeActive, isFinderFrontmost else {
      return .passthrough
    }
    guard hasCommand, !hasShift, !hasControl, !hasOption else {
      return .passthrough
    }
    guard !isTextInputFocused(role: focusedRole) else {
      return .passthrough
    }
    if keyCode == keyCodeX {
      return .interceptCut
    }
    if keyCode == keyCodeV && hasValidCutState {
      return .interceptPasteMove
    }
    return .passthrough
  }

  /// 过滤出可以安全移动到目标目录的源文件路径（阻止移到自身、原地移动或移进自己的子目录）
  static func movablePaths(sources: [String], toDirectory targetDirectory: String) -> [String] {
    let targetComponents = standardizedComponents(of: targetDirectory)
    guard !targetComponents.isEmpty else { return [] }

    var result: [String] = []
    var seen = Set<String>()
    for rawSource in sources {
      let sourceURL = URL(fileURLWithPath: rawSource).standardizedFileURL
      let normalizedSource = sourceURL.path
      guard seen.insert(normalizedSource).inserted else { continue }

      let sourceComponents = standardizedComponents(of: normalizedSource)
      guard !sourceComponents.isEmpty else { continue }

      // 1. 不能把目录移动到自身或自己的子目录中
      if targetComponents.count >= sourceComponents.count
        && Array(targetComponents.prefix(sourceComponents.count)) == sourceComponents {
        continue
      }

      // 2. 如果已经在目标目录下（父目录就是 targetDirectory），原地移动无意义
      let parentComponents = Array(sourceComponents.dropLast())
      if parentComponents == targetComponents {
        continue
      }

      result.append(normalizedSource)
    }
    return result
  }

  /// 格式化待复制的 POSIX 文件路径列表（去空、标准化、保持顺序去重，多选按换行拼接）
  static func formatCopiedPaths(from paths: [String]) -> String? {
    var result: [String] = []
    var seen = Set<String>()
    for raw in paths {
      let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { continue }
      let normalized = URL(fileURLWithPath: trimmed).standardizedFileURL.path
      if seen.insert(normalized).inserted {
        result.append(normalized)
      }
    }
    guard !result.isEmpty else { return nil }
    return result.joined(separator: "\n")
  }

  /// 解析 `pluginkit -m -v -A -i <bundleID>` 输出，判断扩展启用状态及是否被另一路径副本接管
  static func parseFinderExtensionState(
    pluginkitOutput: String,
    expectedBundleID: String,
    preferredExtensionPath: String?
  ) -> FinderExtensionInstallState {
    var enabledPaths: [String] = []

    for rawLine in pluginkitOutput.split(whereSeparator: \.isNewline) {
      let line = String(rawLine)
      guard line.first == "+" else { continue }
      guard line.contains("\(expectedBundleID)(") || line.contains("\(expectedBundleID)\t") else {
        continue
      }
      if let pathPart = extractPluginkitPath(from: line) {
        enabledPaths.append(URL(fileURLWithPath: pathPart).standardizedFileURL.path)
      } else {
        enabledPaths.append("")
      }
    }

    guard !enabledPaths.isEmpty else {
      return .disabled
    }

    guard let preferredExtensionPath, !preferredExtensionPath.isEmpty else {
      return .enabledActive
    }

    let normalizedPreferred = URL(fileURLWithPath: preferredExtensionPath).standardizedFileURL.path
    if enabledPaths.contains(normalizedPreferred) {
      return .enabledActive
    }

    if let firstPath = enabledPaths.first(where: { !$0.isEmpty }) {
      return .enabledOtherCopy(activeAppPath: enclosingAppPath(forExtensionPath: firstPath))
    }
    return .enabledActive
  }

  private static func extractPluginkitPath(from line: String) -> String? {
    let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
    if let last = fields.last {
      let candidate = last.trimmingCharacters(in: .whitespacesAndNewlines)
      if candidate.hasPrefix("/") {
        return candidate
      }
    }
    if let slashRange = line.range(of: " /") {
      return String(line[slashRange.lowerBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    return nil
  }

  private static func enclosingAppPath(forExtensionPath extensionPath: String) -> String {
    let url = URL(fileURLWithPath: extensionPath).standardizedFileURL
    let parentPlugIns = url.deletingLastPathComponent()
    let parentContents = parentPlugIns.deletingLastPathComponent()
    let appURL = parentContents.deletingLastPathComponent()
    if parentPlugIns.lastPathComponent == "PlugIns",
       parentContents.lastPathComponent == "Contents",
       appURL.pathExtension == "app" {
      return appURL.path
    }
    return url.path
  }

  private static func standardizedComponents(of path: String) -> [String] {
    let url = URL(fileURLWithPath: path).standardizedFileURL
    return url.pathComponents.filter { $0 != "/" }
  }
}
