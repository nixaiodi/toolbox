// Copyright 2026 Toolbox. All rights reserved.
//
// FinderEnhancementCoordinator.swift
// 工具箱访达增强主协调器（主应用侧）
//
// 职责：
// 1. 遵循 R1 低功耗规范：通过 WorkspaceLifecycleHub 监听前台应用切换，
//    仅当访达（com.apple.finder）处于前台且功能开启未暂停时，才向 EventTapManager 注册键盘拦截器。
// 2. 在 Finder 文件视图（非文本框/重命名框）内支持 ⌘X 剪切与 ⌘V 移动（调用系统原生 ⌥⌘V 移动引擎）。
// 3. 与 ToolboxFinderSync.appex 双向同步剪切状态，并在扩展写权限受限时提供非沙盒兜底执行。
// 4. 提供访达扩展启用状态查询、pluginkit 注册修复与系统设置跳转引导。

import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Combine
import FinderSync
import Foundation

final class FinderEnhancementCoordinator: ObservableObject {

  static weak var shared: FinderEnhancementCoordinator?
  static let extensionStatusDidChangeNotification = Notification.Name("com.toolbox.finder.extensionStatusDidChange")
  private(set) static var latestExtensionStatus: FinderExtensionInstallState =
    FIFinderSyncController.isExtensionEnabled ? .enabledActive : .disabled

  private static let finderBundleID = "com.apple.finder"
  private static let finderSyncExtensionBundleID = "com.toolbox.app.FinderSync"
  /// 自身合成 CGEvent 的标记，防止 ⌘C / ⌥⌘V 被 EventTap 再次捕获造成重入
  private static let syntheticEventMagic: Int64 = 0x5442_4645  // "TBFE"
  private static let lifecycleOwner = "finderEnhancement.frontmost"

  // MARK: - Published State

  @Published private(set) var isExtensionEnabled: Bool = FIFinderSyncController.isExtensionEnabled
  @Published private(set) var shadowedExtensionAppPath: String?

  // MARK: - Dependencies

  private let settingsService: SettingsService
  private weak var eventTapManager: EventTapManager?

  // MARK: - Runtime State

  private var keyHandler: FinderKeyboardHandler?
  private var cancellables = Set<AnyCancellable>()
  private var distributedObservers: [NSObjectProtocol] = []
  private var cutProbeWorkItems: [DispatchWorkItem] = []

  private let stateLock = NSLock()
  private let extensionProbeQueue = DispatchQueue(label: "com.toolbox.finder.extensionProbe", qos: .utility)
  private var cachedCutState: FinderCutState?
  private var isInstalled = false
  private var isSuspended = false
  private var isFinderFrontmost = false
  private var isProbingExtensionStatus = false

  // MARK: - Init

  init(settingsService: SettingsService) {
    self.settingsService = settingsService
    let handler = FinderKeyboardHandler(coordinator: self)
    self.keyHandler = handler
    FinderEnhancementCoordinator.shared = self
  }

  deinit {
    uninstall()
    if FinderEnhancementCoordinator.shared === self {
      FinderEnhancementCoordinator.shared = nil
    }
  }

  // MARK: - Lifecycle

  func install(with eventTapManager: EventTapManager) {
    assertMainThread()
    guard !isInstalled else { return }
    isInstalled = true
    self.eventTapManager = eventTapManager

    reloadCachedCutState()
    installDistributedObservers()
    bindSettings()
    registerEmbeddedExtensionIfNeeded()
    refreshExtensionStatus()

    // 仅在功能开启且未暂停时才申请前台应用切换租约，关闭即零驻留
    syncLifecycleLease()
    Logger.info("FinderEnhancementCoordinator installed", module: "FinderEnhancement")
  }

  func uninstall() {
    assertMainThread()
    guard isInstalled else { return }
    isInstalled = false

    cancelPendingCutProbes()
    unregisterKeyHandler()
    FinderCutStateStore.publishEnhancementActive(false)
    WorkspaceLifecycleHub.shared.releaseAll(ownerPrefix: "finderEnhancement")
    removeDistributedObservers()
    cancellables.removeAll()
    eventTapManager = nil
    Logger.info("FinderEnhancementCoordinator uninstalled", module: "FinderEnhancement")
  }

  func suspend() {
    assertMainThread()
    isSuspended = true
    cancelPendingCutProbes()
    unregisterKeyHandler()
  }

  func resume() {
    assertMainThread()
    isSuspended = false
    syncFrontmostFinderState()
    syncKeyHandlerRegistration()
  }

  // MARK: - Extension Status & Settings UI

  func refreshExtensionStatus() {
    if FIFinderSyncController.isExtensionEnabled {
      applyExtensionInstallState(.enabledActive)
      return
    }
    probeExtensionStatusViaPluginkit(registerEmbeddedIfMissing: false)
  }

  func openExtensionSettings() {
    probeExtensionStatusViaPluginkit(registerEmbeddedIfMissing: true)
    FIFinderSyncController.showExtensionManagementInterface()
    for delay in [0.8, 2.0] {
      DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
        self?.refreshExtensionStatus()
      }
    }
  }

  /// 确保本地自签包内的 .appex 已登记到当前用户 PlugInKit 注册表（幂等，未启用时不强改开关）
  private func registerEmbeddedExtensionIfNeeded() {
    guard !FIFinderSyncController.isExtensionEnabled else { return }
    probeExtensionStatusViaPluginkit(registerEmbeddedIfMissing: true)
  }

  private func embeddedExtensionURL() -> URL {
    Bundle.main.bundleURL
      .appendingPathComponent("Contents", isDirectory: true)
      .appendingPathComponent("PlugIns", isDirectory: true)
      .appendingPathComponent("ToolboxFinderSync.appex", isDirectory: true)
  }

  private func probeExtensionStatusViaPluginkit(registerEmbeddedIfMissing: Bool) {
    assertMainThread()
    guard !isProbingExtensionStatus else { return }
    isProbingExtensionStatus = true

    let appexURL = embeddedExtensionURL()
    let appexExists = FileManager.default.fileExists(atPath: appexURL.path)
    let preferredPath = appexExists ? appexURL.path : nil

    extensionProbeQueue.async { [weak self] in
      var output = Self.runPluginkit(arguments: ["-m", "-v", "-A", "-i", Self.finderSyncExtensionBundleID])
      if registerEmbeddedIfMissing, appexExists {
        let normalizedAppexPath = appexURL.standardizedFileURL.path
        if !output.contains(normalizedAppexPath) {
          _ = Self.runPluginkit(arguments: ["-a", appexURL.path])
          output = Self.runPluginkit(arguments: ["-m", "-v", "-A", "-i", Self.finderSyncExtensionBundleID])
        }
      }

      let parsed = FinderEnhancementPolicy.parseFinderExtensionState(
        pluginkitOutput: output,
        expectedBundleID: Self.finderSyncExtensionBundleID,
        preferredExtensionPath: preferredPath
      )

      DispatchQueue.main.async { [weak self] in
        guard let self else { return }
        self.isProbingExtensionStatus = false
        let finalState: FinderExtensionInstallState =
          FIFinderSyncController.isExtensionEnabled ? .enabledActive : parsed
        self.applyExtensionInstallState(finalState)
      }
    }
  }

  private func applyExtensionInstallState(_ state: FinderExtensionInstallState) {
    let applyBlock = { [weak self] in
      guard let self else { return }
      let changed = (Self.latestExtensionStatus != state)
        || (self.isExtensionEnabled != state.isEnabled)
        || (self.shadowedExtensionAppPath != state.shadowedAppPath)

      Self.latestExtensionStatus = state
      self.isExtensionEnabled = state.isEnabled
      self.shadowedExtensionAppPath = state.shadowedAppPath

      if changed {
        if let shadowed = state.shadowedAppPath {
          Logger.info(
            "访达扩展已开启，当前由另一路径副本提供: \(shadowed)",
            module: "FinderEnhancement"
          )
        }
        NotificationCenter.default.post(name: Self.extensionStatusDidChangeNotification, object: nil)
      }
    }

    if Thread.isMainThread {
      applyBlock()
    } else {
      DispatchQueue.main.async(execute: applyBlock)
    }
  }

  private static func runPluginkit(arguments: [String]) -> String {
    let proc = Process()
    let outPipe = Pipe()
    let errPipe = Pipe()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/pluginkit")
    proc.arguments = arguments
    proc.standardOutput = outPipe
    proc.standardError = errPipe
    do {
      try proc.run()
      let data = outPipe.fileHandleForReading.readDataToEndOfFile()
      proc.waitUntilExit()
      return String(data: data, encoding: .utf8) ?? ""
    } catch {
      Logger.warning("pluginkit 执行失败: \(error.localizedDescription)", module: "FinderEnhancement")
      return ""
    }
  }

  // MARK: - Settings & Lifecycle Binding

  private func bindSettings() {
    Publishers.CombineLatest3(
      settingsService.$enableFinderEnhancement,
      settingsService.$isPaused,
      settingsService.$isCleaningModeActive
    )
    .dropFirst()
    .receive(on: DispatchQueue.main)
    .sink { [weak self] _, _, _ in
      self?.syncLifecycleLease()
      self?.syncKeyHandlerRegistration()
    }
    .store(in: &cancellables)
  }

  private func syncLifecycleLease() {
    let active = settingsService.enableFinderEnhancement && !settingsService.isPaused
    FinderCutStateStore.publishEnhancementActive(active)
    if active {
      WorkspaceLifecycleHub.shared.acquireAppActivation(owner: Self.lifecycleOwner) { [weak self] app in
        self?.handleFrontmostAppChanged(app)
      }
      syncFrontmostFinderState()
    } else {
      WorkspaceLifecycleHub.shared.releaseAppActivation(owner: Self.lifecycleOwner)
      isFinderFrontmost = false
      cancelPendingCutProbes()
    }
    syncKeyHandlerRegistration()
  }

  private func syncFrontmostFinderState() {
    let frontBundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
    isFinderFrontmost = (frontBundle == Self.finderBundleID)
  }

  private func handleFrontmostAppChanged(_ app: NSRunningApplication) {
    isFinderFrontmost = (app.bundleIdentifier == Self.finderBundleID)
    if isFinderFrontmost {
      // 每次切回 Finder 时，核验系统剪贴板是否已被其他应用覆写
      refreshCachedCutStateIfClipboardChanged()
    }
    syncKeyHandlerRegistration()
  }

  private func syncKeyHandlerRegistration() {
    guard isInstalled, !isSuspended, let handler = keyHandler, let manager = eventTapManager else {
      unregisterKeyHandler()
      return
    }
    let shouldAttach = settingsService.enableFinderEnhancement
      && !settingsService.isPaused
      && !settingsService.isCleaningModeActive
      && isFinderFrontmost
      && AXIsProcessTrusted()

    if shouldAttach {
      if !manager.isRegistered(handler) {
        manager.register(handler)
      }
    } else {
      unregisterKeyHandler()
    }
  }

  private func unregisterKeyHandler() {
    if let handler = keyHandler {
      eventTapManager?.unregister(handler)
    }
  }

  // MARK: - Event Tap Key Handling

  fileprivate func handleKeyEvent(type: CGEventType, event: CGEvent) -> EventTapResult {
    guard type == .keyDown else { return .passthrough }

    // 跳过自己投递的合成 ⌘C / ⌥⌘V
    if event.getIntegerValueField(.eventSourceUserData) == Self.syntheticEventMagic {
      return .passthrough
    }

    let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
    guard keyCode == FinderEnhancementPolicy.keyCodeX || keyCode == FinderEnhancementPolicy.keyCodeV else {
      return .passthrough
    }

    let flags = event.flags
    let hasCommand = flags.contains(.maskCommand)
    let hasShift = flags.contains(.maskShift)
    let hasControl = flags.contains(.maskControl)
    let hasOption = flags.contains(.maskAlternate)

    guard hasCommand, !hasShift, !hasControl, !hasOption else {
      return .passthrough
    }

    let currentPasteboardCount = NSPasteboard.general.changeCount
    let validCutState = snapshotValidCutState(currentChangeCount: currentPasteboardCount)
    let focusedRole = currentFocusedAXRole()

    let decision = FinderEnhancementPolicy.keyDecision(
      isEnabled: settingsService.enableFinderEnhancement,
      isPaused: settingsService.isPaused,
      isCleaningModeActive: settingsService.isCleaningModeActive,
      isFinderFrontmost: isFinderFrontmost,
      focusedRole: focusedRole,
      keyCode: keyCode,
      hasCommand: hasCommand,
      hasShift: hasShift,
      hasControl: hasControl,
      hasOption: hasOption,
      hasValidCutState: validCutState != nil
    )

    switch decision {
    case .passthrough:
      return .passthrough

    case .interceptCut:
      DispatchQueue.main.async { [weak self] in
        self?.performHotkeyCut()
      }
      return .consume

    case .interceptPasteMove:
      DispatchQueue.main.async { [weak self] in
        self?.performHotkeyPasteMove(cutState: validCutState)
      }
      return .consume
    }
  }

  private func currentFocusedAXRole() -> String? {
    let systemWide = AXUIElementCreateSystemWide()
    var focusedRef: CFTypeRef?
    let err = AXUIElementCopyAttributeValue(
      systemWide,
      kAXFocusedUIElementAttribute as CFString,
      &focusedRef
    )
    guard err == .success, let ref = focusedRef, CFGetTypeID(ref) == AXUIElementGetTypeID() else {
      return nil
    }
    let element = unsafeBitCast(ref, to: AXUIElement.self)
    var roleRef: CFTypeRef?
    let roleErr = AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef)
    guard roleErr == .success, let role = roleRef as? String else {
      return nil
    }
    return role
  }

  // MARK: - ⌘X / ⌘V Execution

  private func performHotkeyCut() {
    cancelPendingCutProbes()
    let beforeCount = NSPasteboard.general.changeCount

    // 让 Finder 执行一次原生 ⌘C，把标准文件剪贴板数据写入系统剪贴板
    guard postSyntheticKey(keyCode: CGKeyCode(kVK_ANSI_C), flags: .maskCommand) else {
      return
    }

    // 非循环单次延时探测 Finder 写入剪贴板结果（最多 280ms）
    let delays: [TimeInterval] = [0.04, 0.09, 0.16, 0.28]
    for (idx, delay) in delays.enumerated() {
      let item = DispatchWorkItem { [weak self] in
        self?.probePasteboardAfterCut(beforeChangeCount: beforeCount, isLastAttempt: idx == delays.count - 1)
      }
      cutProbeWorkItems.append(item)
      DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }
  }

  private func probePasteboardAfterCut(beforeChangeCount: Int, isLastAttempt: Bool) {
    let pb = NSPasteboard.general
    let currentCount = pb.changeCount
    guard currentCount != beforeChangeCount else {
      if isLastAttempt {
        cancelPendingCutProbes()
      }
      return
    }

    cancelPendingCutProbes()
    let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
    guard let urls = pb.readObjects(forClasses: [NSURL.self], options: options) as? [URL],
          !urls.isEmpty else {
      return
    }

    let state = FinderCutState(
      changeCount: currentCount,
      filePaths: urls.map(\.path),
      createdAt: Date().timeIntervalSince1970,
      sourceKind: .hotkey
    )
    setCachedCutState(state)
    FinderCutStateStore.save(state)

    let summary = urls.count == 1 ? "已剪切「\(urls[0].lastPathComponent)」" : "已剪切 \(urls.count) 项"
    ToastHUD.show("\(summary)，按 ⌘V 移动", duration: 1.2)
  }

  private func performHotkeyPasteMove(cutState: FinderCutState?) {
    guard let state = cutState ?? snapshotValidCutState(currentChangeCount: NSPasteboard.general.changeCount) else {
      // 剪切态恰好已失效时退回普通 ⌘V
      _ = postSyntheticKey(keyCode: CGKeyCode(kVK_ANSI_V), flags: .maskCommand)
      return
    }

    setCachedCutState(nil)
    FinderCutStateStore.clear()

    if state.sourceKind == .hotkey {
      // ⌘X 产生的原生剪贴板数据，直接向 Finder 投递 ⌥⌘V（原生移动，带进度条与 ⌘Z 撤销）
      _ = postSyntheticKey(keyCode: CGKeyCode(kVK_ANSI_V), flags: [.maskCommand, .maskAlternate])
      return
    }

    // 右键「剪切」产生的剪贴板数据：先读当前 Finder 目录直接移动（确保无论 Finder 是否带私有 flavor 都能 100% 移走）
    if let targetDir = activeFinderDirectoryURL() {
      let (moved, failed) = FinderCutStateStore.moveItems(state.filePaths, toDirectory: targetDir)
      if !moved.isEmpty {
        NSPasteboard.general.clearContents()
        NSWorkspace.shared.activateFileViewerSelecting(moved)
        if failed > 0 {
          ToastHUD.show("已移动 \(moved.count) 项，\(failed) 项失败")
        }
        return
      }
    }

    // 兜底尝试投递 ⌥⌘V
    _ = postSyntheticKey(keyCode: CGKeyCode(kVK_ANSI_V), flags: [.maskCommand, .maskAlternate])
  }

  private func postSyntheticKey(keyCode: CGKeyCode, flags: CGEventFlags) -> Bool {
    guard AXIsProcessTrusted(),
          let source = CGEventSource(stateID: .combinedSessionState),
          let keyDown = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
          let keyUp = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else {
      return false
    }
    keyDown.flags = flags
    keyUp.flags = flags
    keyDown.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventMagic)
    keyUp.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventMagic)
    keyDown.post(tap: .cghidEventTap)
    keyUp.post(tap: .cghidEventTap)
    return true
  }

  /// 通过辅助功能读取前台 Finder 窗口当前所在目录（无需 Apple Events 额外权限）
  private func activeFinderDirectoryURL() -> URL? {
    guard let finderApp = NSRunningApplication.runningApplications(withBundleIdentifier: Self.finderBundleID).first else {
      return nil
    }
    let appElement = AXUIElementCreateApplication(finderApp.processIdentifier)
    var focusedWindowRef: CFTypeRef?
    let err = AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &focusedWindowRef)
    if err == .success, let winRef = focusedWindowRef, CFGetTypeID(winRef) == AXUIElementGetTypeID() {
      let window = unsafeBitCast(winRef, to: AXUIElement.self)
      var docRef: CFTypeRef?
      if AXUIElementCopyAttributeValue(window, kAXDocumentAttribute as CFString, &docRef) == .success,
         let docString = docRef as? String,
         let url = URL(string: docString),
         url.isFileURL {
        return url
      }
    }
    // 桌面作为前窗时可能没有 kAXDocumentAttribute，回退桌面目录
    return FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
  }

  // MARK: - Distributed Sync & Cut State Cache

  private func installDistributedObservers() {
    let center = DistributedNotificationCenter.default()

    let stateObs = center.addObserver(
      forName: Notification.Name(FinderEnhancementPolicy.cutStateDidChangeNotification),
      object: nil,
      queue: .main
    ) { [weak self] _ in
      self?.reloadCachedCutState()
    }

    let createObs = center.addObserver(
      forName: Notification.Name(FinderEnhancementPolicy.requestCreateNewFileNotification),
      object: nil,
      queue: .main
    ) { [weak self] note in
      self?.handleHostFallbackCreateFile(note: note)
    }

    let moveObs = center.addObserver(
      forName: Notification.Name(FinderEnhancementPolicy.requestExecuteCutMoveNotification),
      object: nil,
      queue: .main
    ) { [weak self] note in
      self?.handleHostFallbackMove(note: note)
    }

    let copyPathObs = center.addObserver(
      forName: Notification.Name(FinderEnhancementPolicy.didCopyPathsNotification),
      object: nil,
      queue: .main
    ) { [weak self] note in
      self?.reloadCachedCutState()
      let feedback = FinderCutStateStore.consumeCopyPathsFeedback()
      let count = feedback?.count ?? (note.userInfo?["count"] as? Int) ?? 1
      let msg = count > 1 ? "已复制 \(count) 条路径" : "已复制路径"
      ToastHUD.show(msg, duration: 1.2)
    }

    distributedObservers = [stateObs, createObs, moveObs, copyPathObs]
  }

  private func removeDistributedObservers() {
    let center = DistributedNotificationCenter.default()
    for obs in distributedObservers {
      center.removeObserver(obs)
    }
    distributedObservers.removeAll()
  }

  private func reloadCachedCutState() {
    let loaded = FinderCutStateStore.loadValidState(currentChangeCount: NSPasteboard.general.changeCount)
    setCachedCutState(loaded)
  }

  private func refreshCachedCutStateIfClipboardChanged() {
    let current = NSPasteboard.general.changeCount
    let cached = snapshotValidCutState(currentChangeCount: current)
    if cached == nil {
      // 缓存已因剪贴板变更而失效，顺带清理磁盘旧文件
      let diskState = FinderCutStateStore.loadValidState(currentChangeCount: current)
      setCachedCutState(diskState)
    }
  }

  private func setCachedCutState(_ state: FinderCutState?) {
    stateLock.lock()
    cachedCutState = state
    stateLock.unlock()
  }

  private func snapshotValidCutState(currentChangeCount: Int) -> FinderCutState? {
    stateLock.lock()
    let state = cachedCutState
    stateLock.unlock()
    guard let state else { return nil }
    guard state.isValid(currentChangeCount: currentChangeCount, now: Date().timeIntervalSince1970) else {
      return nil
    }
    return state
  }

  private func handleHostFallbackCreateFile(note: Notification) {
    let request = FinderCutStateStore.consumeCreateFileRequest()
    let resolvedTemplate: FinderNewFileTemplate?
    let resolvedDirPath: String?

    if let request {
      resolvedTemplate = request.template
      resolvedDirPath = request.directoryPath
    } else if let info = note.userInfo,
              let rawTemplate = info["template"] as? String,
              let dirPath = info["directoryPath"] as? String {
      resolvedTemplate = FinderNewFileTemplate(rawValue: rawTemplate)
      resolvedDirPath = dirPath
    } else {
      resolvedTemplate = nil
      resolvedDirPath = nil
    }

    guard let template = resolvedTemplate, let dirPath = resolvedDirPath, !dirPath.isEmpty else {
      Logger.warning("收到新建文件请求但负载无效或已过期", module: "FinderEnhancement")
      return
    }
    let dirURL = URL(fileURLWithPath: dirPath, isDirectory: true)
    let fm = FileManager.default
    let existing = Set((try? fm.contentsOfDirectory(atPath: dirURL.path)) ?? [])
    let filename = FinderEnhancementPolicy.uniqueFilename(
      baseName: template.defaultBaseName,
      fileExtension: template.fileExtension,
      existingNames: existing
    )
    let destURL = dirURL.appendingPathComponent(filename)

    do {
      if let templateName = template.bundledTemplateFileName {
        let name = (templateName as NSString).deletingPathExtension
        let ext = (templateName as NSString).pathExtension
        let appexTemplatesURL = Bundle.main.bundleURL
          .appendingPathComponent("Contents/PlugIns/ToolboxFinderSync.appex/Contents/Resources/Templates/\(name).\(ext)")
        if fm.fileExists(atPath: appexTemplatesURL.path) {
          try fm.copyItem(at: appexTemplatesURL, to: destURL)
        } else {
          Logger.error("内置模板不存在: \(appexTemplatesURL.path)", module: "FinderEnhancement")
          ToastHUD.show("新建文件失败：找不到内置模板")
          return
        }
      } else {
        try (template.initialTextData ?? Data()).write(to: destURL, options: .atomic)
      }
      Logger.info("访达新建文件成功: \(destURL.path)", module: "FinderEnhancement")
      NSWorkspace.shared.activateFileViewerSelecting([destURL])
    } catch {
      Logger.warning("访达新建文件失败 (\(destURL.path)): \(error.localizedDescription)", module: "FinderEnhancement")
      ToastHUD.show("新建文件失败：\(error.localizedDescription)")
    }
  }

  private func handleHostFallbackMove(note: Notification) {
    let dirPath = FinderCutStateStore.consumeMovePasteRequest()?.directoryPath ?? (note.object as? String)
    guard let dirPath, !dirPath.isEmpty else { return }
    guard let state = FinderCutStateStore.loadValidState() else { return }
    let targetDir = URL(fileURLWithPath: dirPath, isDirectory: true)
    let (moved, failed) = FinderCutStateStore.moveItems(state.filePaths, toDirectory: targetDir)
    if !moved.isEmpty {
      setCachedCutState(nil)
      FinderCutStateStore.clear()
      NSPasteboard.general.clearContents()
      NSWorkspace.shared.activateFileViewerSelecting(moved)
    }
    if failed > 0 {
      ToastHUD.show("部分项目移动失败（\(failed) 项）")
    }
  }

  private func cancelPendingCutProbes() {
    for item in cutProbeWorkItems {
      item.cancel()
    }
    cutProbeWorkItems.removeAll()
  }

  private func assertMainThread() {
    precondition(Thread.isMainThread, "FinderEnhancementCoordinator must be called on main thread")
  }
}

// MARK: - EventHandler

private final class FinderKeyboardHandler: EventHandler {

  weak var coordinator: FinderEnhancementCoordinator?

  init(coordinator: FinderEnhancementCoordinator) {
    self.coordinator = coordinator
  }

  var eventMask: CGEventMask {
    return 1 << CGEventType.keyDown.rawValue
  }

  var needsDefaultTap: Bool { true }
  var eventPriority: Int { 50 }

  func handleEvent(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent) -> EventTapResult {
    guard let coordinator else { return .passthrough }
    return coordinator.handleKeyEvent(type: type, event: event)
  }

  func tapDisabled() {
    Logger.warning("FinderKeyboardHandler tap disabled by system, awaiting recovery", module: "FinderEnhancement")
  }
}
