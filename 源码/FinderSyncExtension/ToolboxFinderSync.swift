// Copyright 2026 Toolbox. All rights reserved.
//
// ToolboxFinderSync.swift
// 工具箱访达原生右键扩展（ToolboxFinderSync.appex）
//
// 提供：
// 1. 新建文件（txt / md / json / docx / xlsx / pptx）
// 2. 剪切与移动粘贴到此（与工具箱主应用 ⌘X / ⌘V 双向同步）
// 3. 复制路径（单选/多选文件或文件夹 POSIX 路径，及空白处复制当前目录路径）

import AppKit
import FinderSync
import Foundation

@objc(ToolboxFinderSync)
final class ToolboxFinderSync: FIFinderSync {

  private var mountObservers: [NSObjectProtocol] = []
  private var lastContainerDirectory: URL?
  private var lastSelectedDirectory: URL?

  override init() {
    super.init()
    refreshMonitoredDirectories()
    installMountObservers()
  }

  deinit {
    let center = NSWorkspace.shared.notificationCenter
    for observer in mountObservers {
      center.removeObserver(observer)
    }
    mountObservers.removeAll()
  }

  // MARK: - Directory Scope

  private func refreshMonitoredDirectories() {
    var urls: Set<URL> = [URL(fileURLWithPath: "/", isDirectory: true)]
    if let mounted = FileManager.default.mountedVolumeURLs(
      includingResourceValuesForKeys: nil,
      options: [.skipHiddenVolumes]
    ) {
      for vol in mounted {
        urls.insert(vol)
      }
    }
    FIFinderSyncController.default().directoryURLs = urls
  }

  private func installMountObservers() {
    let center = NSWorkspace.shared.notificationCenter
    let mountObs = center.addObserver(
      forName: NSWorkspace.didMountNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      self?.refreshMonitoredDirectories()
    }
    let unmountObs = center.addObserver(
      forName: NSWorkspace.didUnmountNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      self?.refreshMonitoredDirectories()
    }
    mountObservers = [mountObs, unmountObs]
  }

  // MARK: - Context Menu

  override func menu(for menuKind: FIMenuKind) -> NSMenu? {
    // 跟随工具箱总开关与暂停态：关闭或暂停时立刻收起，不打扰系统菜单
    guard FinderCutStateStore.isEnhancementActiveInSharedDefaults() else {
      return nil
    }

    let controller = FIFinderSyncController.default()
    let targetedURL = controller.targetedURL()
    let selectedURLs = controller.selectedItemURLs() ?? []

    switch menuKind {
    case .contextualMenuForContainer:
      guard let targetDir = targetedURL else { return nil }
      return buildContainerMenu(targetDirectory: targetDir)

    case .contextualMenuForItems:
      guard !selectedURLs.isEmpty else { return nil }
      return buildItemsMenu(selectedURLs: selectedURLs)

    case .contextualMenuForSidebar, .toolbarItemMenu:
      return nil

    @unknown default:
      return nil
    }
  }

  private func buildContainerMenu(targetDirectory: URL) -> NSMenu {
    lastContainerDirectory = targetDirectory
    let menu = NSMenu(title: "")
    menu.addItem(makeNewFileMenuItem(targetDirectory: targetDirectory, inSelectedFolder: false))

    if let cutState = FinderCutStateStore.loadValidState() {
      let movable = FinderEnhancementPolicy.movablePaths(
        sources: cutState.filePaths,
        toDirectory: targetDirectory.path
      )
      if !movable.isEmpty {
        let title = movable.count == 1 ? "移动粘贴到此" : "移动粘贴到此 (\(movable.count) 项)"
        let pasteItem = NSMenuItem(
          title: title,
          action: #selector(handleMovePaste(_:)),
          keyEquivalent: ""
        )
        pasteItem.target = self
        pasteItem.representedObject = targetDirectory
        pasteItem.image = symbolImage("doc.on.clipboard")
        menu.addItem(pasteItem)
      }
    }

    let copyDirItem = NSMenuItem(
      title: "复制当前路径",
      action: #selector(handleCopyPath(_:)),
      keyEquivalent: ""
    )
    copyDirItem.target = self
    copyDirItem.representedObject = [targetDirectory]
    copyDirItem.image = symbolImage("doc.on.doc")
    menu.addItem(copyDirItem)

    return menu
  }

  private func buildItemsMenu(selectedURLs: [URL]) -> NSMenu {
    let menu = NSMenu(title: "")

    let cutTitle = selectedURLs.count > 1 ? "剪切 (\(selectedURLs.count) 项)" : "剪切"
    let cutItem = NSMenuItem(
      title: cutTitle,
      action: #selector(handleCut(_:)),
      keyEquivalent: ""
    )
    cutItem.target = self
    cutItem.representedObject = selectedURLs
    cutItem.image = symbolImage("scissors")
    menu.addItem(cutItem)

    let copyPathTitle = selectedURLs.count > 1 ? "复制路径 (\(selectedURLs.count) 项)" : "复制路径"
    let copyPathItem = NSMenuItem(
      title: copyPathTitle,
      action: #selector(handleCopyPath(_:)),
      keyEquivalent: ""
    )
    copyPathItem.target = self
    copyPathItem.representedObject = selectedURLs
    copyPathItem.image = symbolImage("doc.on.doc")
    menu.addItem(copyPathItem)

    // 仅选中单个文件夹时，允许直接往该文件夹内移动粘贴或新建文件
    if selectedURLs.count == 1,
       let singleURL = selectedURLs.first,
       isDirectoryURL(singleURL) {
      if let cutState = FinderCutStateStore.loadValidState() {
        let movable = FinderEnhancementPolicy.movablePaths(
          sources: cutState.filePaths,
          toDirectory: singleURL.path
        )
        if !movable.isEmpty {
          let folderName = singleURL.lastPathComponent
          let pasteItem = NSMenuItem(
            title: "移动粘贴到“\(folderName)”",
            action: #selector(handleMovePaste(_:)),
            keyEquivalent: ""
          )
          pasteItem.target = self
          pasteItem.representedObject = singleURL
          pasteItem.image = symbolImage("doc.on.clipboard")
          menu.addItem(pasteItem)
        }
      }

      lastSelectedDirectory = singleURL
      menu.addItem(makeNewFileMenuItem(targetDirectory: singleURL, inSelectedFolder: true))
    }

    return menu
  }

  private func makeNewFileMenuItem(targetDirectory: URL, inSelectedFolder: Bool) -> NSMenuItem {
    let rootItem = NSMenuItem(title: "新建文件", action: nil, keyEquivalent: "")
    rootItem.image = symbolImage("doc.badge.plus")

    let actionSelector = inSelectedFolder
      ? #selector(handleCreateFileInSelectedFolder(_:))
      : #selector(handleCreateFileInContainer(_:))

    let submenu = NSMenu(title: "新建文件")
    for (index, template) in FinderNewFileTemplate.allCases.enumerated() {
      let item = NSMenuItem(
        title: template.displayName,
        action: actionSelector,
        keyEquivalent: ""
      )
      item.tag = index + 1
      item.target = self
      item.image = symbolImage(template.symbolName)
      item.representedObject = CreateFilePayload(
        template: template,
        targetDirectory: targetDirectory
      )
      submenu.addItem(item)
    }

    rootItem.submenu = submenu
    return rootItem
  }

  // MARK: - Actions

  /// 容器空白处右键新建文件（注意：FIFinderSync 跨 XPC 菜单回调会重建 NSMenuItem 且不携带 representedObject）
  @objc private func handleCreateFileInContainer(_ sender: NSMenuItem) {
    let payload = sender.representedObject as? CreateFilePayload
    guard let template = payload?.template
      ?? FinderEnhancementPolicy.resolveNewFileTemplate(tag: sender.tag, title: sender.title) else {
      return
    }
    let controller = FIFinderSyncController.default()
    guard let targetDir = payload?.targetDirectory ?? controller.targetedURL() ?? lastContainerDirectory,
          targetDir.isFileURL else {
      return
    }
    executeCreateFile(template: template, targetDir: targetDir)
  }

  /// 选中单个文件夹右键在其内部新建文件
  @objc private func handleCreateFileInSelectedFolder(_ sender: NSMenuItem) {
    let payload = sender.representedObject as? CreateFilePayload
    guard let template = payload?.template
      ?? FinderEnhancementPolicy.resolveNewFileTemplate(tag: sender.tag, title: sender.title) else {
      return
    }
    let controller = FIFinderSyncController.default()
    let selectedFolder = controller.selectedItemURLs()?.first(where: isDirectoryURL)
    guard let targetDir = payload?.targetDirectory
      ?? selectedFolder
      ?? lastSelectedDirectory
      ?? controller.targetedURL(),
      targetDir.isFileURL else {
      return
    }
    executeCreateFile(template: template, targetDir: targetDir)
  }

  private func executeCreateFile(template: FinderNewFileTemplate, targetDir: URL) {

    // 主应用运行中时优先交由非沙盒主应用执行（免受 TCC/Sandbox 目录写限制且自带重名顺延）
    if isHostAppRunning() {
      requestHostCreateFile(template: template, targetDirectory: targetDir)
      return
    }

    let fm = FileManager.default
    let existingNames = Set((try? fm.contentsOfDirectory(atPath: targetDir.path)) ?? [])
    let filename = FinderEnhancementPolicy.uniqueFilename(
      baseName: template.defaultBaseName,
      fileExtension: template.fileExtension,
      existingNames: existingNames
    )
    let destURL = targetDir.appendingPathComponent(filename)

    do {
      if let bundledName = template.bundledTemplateFileName {
        guard let templateURL = resolveBundledTemplateURL(fileName: bundledName) else {
          requestHostCreateFile(template: template, targetDirectory: targetDir)
          return
        }
        try fm.copyItem(at: templateURL, to: destURL)
      } else {
        let data = template.initialTextData ?? Data()
        try data.write(to: destURL, options: .atomic)
      }

      NSWorkspace.shared.activateFileViewerSelecting([destURL])
    } catch {
      requestHostCreateFile(template: template, targetDirectory: targetDir)
    }
  }

  @objc private func handleCut(_ sender: NSMenuItem) {
    let urls = (sender.representedObject as? [URL]) ?? FIFinderSyncController.default().selectedItemURLs() ?? []
    guard !urls.isEmpty else { return }
    FinderCutStateStore.writeCutItemsToPasteboard(urls, sourceKind: .contextMenu)
  }

  @objc private func handleCopyPath(_ sender: NSMenuItem) {
    let controller = FIFinderSyncController.default()
    var urls = (sender.representedObject as? [URL]) ?? controller.selectedItemURLs() ?? []
    if urls.isEmpty, let targetDir = controller.targetedURL() {
      urls = [targetDir]
    }
    let paths = urls.filter(\.isFileURL).map(\.path)
    guard let formatted = FinderEnhancementPolicy.formatCopiedPaths(from: paths) else {
      return
    }

    let pb = NSPasteboard.general
    pb.clearContents()
    pb.setString(formatted, forType: .string)
    FinderCutStateStore.clear()

    if isHostAppRunning() {
      FinderCutStateStore.postCopyPathsFeedback(
        count: paths.count,
        firstName: urls.first?.lastPathComponent ?? ""
      )
    }
  }

  @objc private func handleMovePaste(_ sender: NSMenuItem) {
    guard let targetDir = (sender.representedObject as? URL) ?? FIFinderSyncController.default().targetedURL() else {
      return
    }
    guard let cutState = FinderCutStateStore.loadValidState() else { return }

    // 主应用运行中时交由非沙盒主应用执行移动（支持跨目录与受保护目录）
    if isHostAppRunning() {
      DistributedNotificationCenter.default().postNotificationName(
        Notification.Name(FinderEnhancementPolicy.requestExecuteCutMoveNotification),
        object: targetDir.path,
        userInfo: nil,
        deliverImmediately: true
      )
      return
    }

    let (movedURLs, _) = FinderCutStateStore.moveItems(
      cutState.filePaths,
      toDirectory: targetDir
    )
    if !movedURLs.isEmpty {
      FinderCutStateStore.clear()
      NSPasteboard.general.clearContents()
      NSWorkspace.shared.activateFileViewerSelecting(movedURLs)
    }
  }

  private func isHostAppRunning() -> Bool {
    !NSRunningApplication.runningApplications(withBundleIdentifier: FinderCutStateStore.sharedSuiteName).isEmpty
  }

  // MARK: - Helpers

  private func resolveBundledTemplateURL(fileName: String) -> URL? {
    let extBundle = Bundle(for: ToolboxFinderSync.self)
    let name = (fileName as NSString).deletingPathExtension
    let ext = (fileName as NSString).pathExtension
    if let direct = extBundle.url(forResource: name, withExtension: ext, subdirectory: "Templates") {
      return direct
    }
    return extBundle.url(forResource: name, withExtension: ext)
  }

  private func requestHostCreateFile(template: FinderNewFileTemplate, targetDirectory: URL) {
    FinderCutStateStore.postCreateFileRequest(
      template: template,
      directoryPath: targetDirectory.path
    )
  }

  private func isDirectoryURL(_ url: URL) -> Bool {
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
      return false
    }
    return isDir.boolValue
  }

  private func symbolImage(_ name: String) -> NSImage? {
    let img = NSImage(systemSymbolName: name, accessibilityDescription: nil)
    img?.isTemplate = true
    return img
  }
}

private final class CreateFilePayload: NSObject {
  let template: FinderNewFileTemplate
  let targetDirectory: URL

  init(template: FinderNewFileTemplate, targetDirectory: URL) {
    self.template = template
    self.targetDirectory = targetDirectory
  }
}
