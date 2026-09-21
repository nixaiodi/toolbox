// Copyright 2026 Toolbox. All rights reserved.
//
// ClipboardCoordinator.swift
// 剪切板模块组合根（F1）
//
// 职责：按功能开关统一启停 监听器/热键/面板；睡眠唤醒钩子转发；
// 对外提供 clearAllHistory 给设置页调用。面板懒创建（首次呼出才建窗，降低启动成本）。

import Foundation

/// 剪切板模块协调器
final class ClipboardCoordinator {

  /// 模块内单例引用（设置页清空按钮等场景使用；模式对齐 AppDelegate.sharedEdgeDock）
  private(set) weak static var shared: ClipboardCoordinator?

  private let store: ClipboardStore
  private let monitor: ClipboardMonitor
  private let hotkeyManager = ClipboardHotkeyManager()
  private let settingsService: SettingsService

  /// F-5：热键兜底挂到统一 EventTapManager（AppDelegate 创建 tap 后注入；
  /// 键盘 keyDown 已在统一 tap 掩码内，不新增 tap、不新增唤醒源）
  func register(with manager: EventTapManager) {
    hotkeyManager.register(with: manager)
    // ⌘C/⌘X 快路径：必须显式注册（审查同款教训——漏注册即死代码）
    copyKeyWatcher.onPossibleCopy = { [weak self] in self?.monitor.captureAfterCopy() }
    manager.register(copyKeyWatcher)
    tapManager = manager
  }

  private weak var tapManager: EventTapManager?
  /// ⌘C/⌘X 快路径：键盘复制立即触发捕获（事件驱动，能量耗优先）
  private lazy var copyKeyWatcher: CopyKeyWatcher = {
    let watcher = CopyKeyWatcher()
    watcher.onPossibleCopy = { [weak self] in self?.monitor.captureAfterCopy() }
    return watcher
  }()

  /// F-12：pboard invalidation 推送桥（私有 swizzle 见 PasteboardEventBridge；
  /// R7 四前提：无公开等价物 + 启动探测三件套 + 失败回退 + 收敛单一文件）
  private let bridge = PasteboardEventBridge.shared

  /// 面板懒创建：首次呼出才构建窗口
  private var panelController: ClipboardPanelController?

  private(set) var isActive = false

  init(settingsService: SettingsService, store: ClipboardStore, monitor: ClipboardMonitor) {
    self.settingsService = settingsService
    self.store = store
    self.monitor = monitor
    ClipboardCoordinator.shared = self

    hotkeyManager.onHotkey = { [weak self] in
      self?.togglePanel()
    }
  }

  // MARK: - 启停（功能开关唯一入口）

  func start() {
    guard !isActive else { return }
    isActive = true
    // F4-3：统一由数据根目录派生剪切板目录（默认根 = ~/Library/Application Support/Toolbox）
    store.open(at: ToolboxStorage.clipboardDirectory)
    applyHotkey()
    // BUG-2b（2026-09-20）：⌘C/⌘X 快路径必须在此**重新**注册。
    // stop() 会把它从统一 tap 上摘掉，而 register(with:) 只在
    // initializeCoreEngine 期间调用一次——此前"关→开"后 copyKeyWatcher
    // 永久掉线：面板仍能呼出，但所有复制静默不再入库，直到重启 App。
    // EventTapManager.register 按 `===` 身份去重，重复注册是幂等的。
    tapManager?.register(copyKeyWatcher)
    // F-12：pboard invalidation 推送主路径——覆盖菜单/右键/按钮/截图等一切粘贴板写入。
    // 探测三件套任一失败自动降级 0.5s 轮询（公开 API 路径）；每次 start 重探测
    // = 失败后下次开关循环自带重试。
    bridge.onPasteboardChange = { [weak self] in self?.monitor.captureFromPush() }
    if bridge.install() {
      monitor.disableFallbackPolling()   // 重装成功：停掉可能残留的降级轮询
    } else {
      monitor.activateFallbackPolling()
    }
    monitor.start()
    Logger.info("剪切板功能已启用", module: "Clipboard")
  }

  func stop() {
    guard isActive else { return }
    isActive = false
    hotkeyManager.uninstall()
    tapManager?.unregister(copyKeyWatcher)
    panelController?.hide()
    panelController = nil  // 连面板窗口/SwiftUI 树一起释放，做到零残留
    bridge.uninstall()   // swizzle 恢复原始实现（停止 = 能耗归零路径）
    monitor.stop()
    store.close()
    Logger.info("剪切板功能已停用（能耗归零）", module: "Clipboard")
  }

  /// 快捷键设置变化时重注册（仅在功能开启状态下生效）
  func applyHotkey() {
    guard isActive else { return }
    hotkeyManager.install(
      keyCode: settingsService.clipboardHotkeyCode,
      modifiers: settingsService.clipboardHotkeyModifiers
    )
  }

  // MARK: - 睡眠/唤醒（AppDelegate 钩子转发）

  func suspend() {
    monitor.suspend()
  }

  func resume() {
    guard isActive else { return }
    bridge.rebaseline()   // 唤醒重基线：休眠期间的外部复制不补录（防误读）
    monitor.resume()
  }

  // MARK: - 面板

  func togglePanel() {
    guard isActive else { return }
    let controller = ensurePanel()
    controller.toggle()
  }

  /// 设置页「立即清空」：清库 + 刷新已打开的面板
  func clearAllHistory() {
    store.clearAll { [weak self] in
      guard let self else { return }
      self.panelController?.reloadAfterClear()
      Logger.info("剪切板历史已手动清空", module: "Clipboard")
    }
  }

  // MARK: - 存储位置

  /// 当前生效的数据根目录展示路径（F4-3：设置值为空 = 默认根目录）
  var storageDirectoryPath: String {
    ToolboxStorage.root.path
  }

  /// 更换工具箱数据根目录并迁移全部模块数据。completion 主队列回调；参数为错误信息，nil 表示成功。
  ///
  /// 完整性保障：迁移期间暂停捕获与热键；面板释放（重开后下次呼出重建）；
  /// 失败自动按原设置回滚重开并恢复运行。剪切板库固定落在 <新根>/Clipboard；
  /// 截图保存/历史目录由 ToolboxStorage 实时派生，随设置生效自动跟随。
  func changeStorageDirectory(to newRoot: URL, completion: @escaping (String?) -> Void) {
    let wasActive = isActive
    if wasActive {
      hotkeyManager.uninstall()
      panelController?.hide()
      panelController = nil
      monitor.stop()
      Logger.info("数据目录迁移开始，捕获已暂停", module: "Clipboard")
    }

    let previousRoot = settingsService.toolboxStorageRoot

    store.migrate(to: ToolboxStorage.clipboardDirectory(inRoot: newRoot)) { [weak self] error in
      guard let self else { return }
      if let error {
        // 回滚到原位置并恢复运行
        if wasActive {
          self.store.open(at: previousRoot.isEmpty
            ? ToolboxStorage.defaultRoot
            : URL(fileURLWithPath: previousRoot, isDirectory: true))
          self.applyHotkey()
          self.monitor.start()
        }
        Logger.error("存储迁移失败已回滚: \(error)", module: "Clipboard")
        completion(error)
        return
      }

      self.settingsService.toolboxStorageRoot = newRoot.path
      if wasActive {
        self.applyHotkey()
        self.monitor.start()
        Logger.info("存储迁移完成，捕获已恢复", module: "Clipboard")
      }
      completion(nil)
    }
  }

  // MARK: - Private

  private func ensurePanel() -> ClipboardPanelController {
    if let controller = panelController {
      return controller
    }
    let controller = ClipboardPanelController(store: store, settingsService: settingsService)
    // 事件驱动捕获后无面板可见性相关轮询（onVisibilityChange 不再接线）
    monitor.onNewItem = { [weak controller] item in
      controller?.prepend(item: item)
    }
    panelController = controller
    return controller
  }
}
