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

  /// Carbon-only 热键（2026-09-21 能耗改造）：呼出走系统门铃，不再挂 F-5 全局 keyDown。
  /// ⌘C/⌘X 快路径恢复（2026-09-21 CLIP-1 决策）：推送桥在本机 macOS 上深度不稳定
  /// （同会话图片能入库、文本不能），⌘C 键盘路径是唯一可靠触发源，listen-only。
  func register(with manager: EventTapManager) {
    copyKeyWatcher.onPossibleCopy = { [weak self] in self?.monitor.captureAfterCopy() }
    manager.register(copyKeyWatcher)
    tapManager = manager
  }

  private weak var tapManager: EventTapManager?
  /// ⌘C/⌘X 快路径：键盘复制立即触发捕获（listen-only，唯一可靠触发）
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
    // ⌘C/⌘X 快路径：stop() 会摘掉，start() 必须重注册（BUG-2b 教训）。
    // EventTapManager.register 按 === 身份去重，重复注册幂等。
    tapManager?.register(copyKeyWatcher)
    // ⚠ 2026-09-21 最终决策：**彻底停用 F-12 swizzle**——真机实测该 swizzle 会把
    // 本进程剪贴板缓存永久搞坏（invalidate 后 types=[]，任何读取失效，连带 ⌘C
    // 快路径也读不到内容；无 swizzle 的探针进程一切正常）。
    // 触发链：⌘C/⌘X 键盘 listen-only（即时）+ 打开面板时同步检查（菜单/右键
    // 复制在呼出面板时补录）。无 swizzle、无 Timer，缓存保持健康态。
    monitor.disableFallbackPolling()
    monitor.start()
    Logger.info("剪切板功能已启用（⌥V Carbon + ⌘C 快路径 + 面板呼出同步；无 swizzle 无轮询）", module: "Clipboard")
  }

  func stop() {
    guard isActive else { return }
    isActive = false
    hotkeyManager.uninstall()
    tapManager?.unregister(copyKeyWatcher)
    panelController?.hide()
    panelController = nil  // 连面板窗口/SwiftUI 树一起释放，做到零残留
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
    // 打开面板时补一次同步检查：菜单/右键复制（无键盘触发源）在呼出面板时补录。
    // 无 swizzle 时 changeCount/内容读取缓存健康，此检查可靠。
    monitor.captureFromPush()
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
