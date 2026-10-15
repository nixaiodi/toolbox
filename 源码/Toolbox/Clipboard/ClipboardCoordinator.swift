// Copyright 2026 Toolbox. All rights reserved.
//
// ClipboardCoordinator.swift
// 剪切板模块组合根（F1）
//
// 职责：按功能开关统一启停 监听器/热键/面板；睡眠唤醒钩子转发；
// 对外提供 clearAllHistory 给设置页调用。面板懒创建（首次呼出才建窗，降低启动成本）。

import AppKit

/// 剪切板模块协调器
final class ClipboardCoordinator {

  /// 模块内单例引用（设置页清空按钮等场景使用；模式对齐 AppDelegate.sharedEdgeDock）
  private(set) weak static var shared: ClipboardCoordinator?

  private let store: ClipboardStore
  private let monitor: ClipboardMonitor
  private let hotkeyManager = ClipboardHotkeyManager()
  private let settingsService: SettingsService

  /// G3（2026-09-22 打字真 0）：**摘除全部键盘/修饰键监听**（⌘ 门控的
  /// flagsChanged 是打大写/切输入法的 0.1–0.3 残余税）。复制捕获改由
  /// F-12 推送桥（Int32 签名修复版）+ 面板呼出同步兜底；⌘C/菜单/右键
  /// 全部走推送——不听键盘，打字任意窗口零唤醒。
  func register(with manager: EventTapManager) {
    tapManager = manager
  }

  private weak var tapManager: EventTapManager?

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
    // G3（打字真 0）：无任何键盘/修饰键监听。复制捕获 = F-12 推送桥
    //（Int32 签名修复版 + 强制补拍；SIG32 真机 4/4 入库实证）+ 面板呼出同步。
    // 推送桥探测失败才降级 0.5s 轮询（罕见故障态，R1 合规）。
    bridge.onPasteboardChange = { [weak self] in
      self?.monitor.markPushBeat()
      self?.monitor.captureFromPush()
    }
    // F12-C 自愈：看门狗判桥死 → 重装桥 + 写入探测验证；连续 3 次软失败才降级
    monitor.onBridgeSuspectDead = { [weak self] in
      guard let self, self.isActive else { return }
      Logger.warning("剪切板自愈：重装推送桥并验证", module: "Clipboard")
      self.reinstallAndVerify()
    }
    installBridge()
    monitor.start()
    Logger.info("剪切板功能已启用（⌥V Carbon + F-12 推送 + 面板同步 + 自愈看门狗；无键盘监听）", module: "Clipboard")
  }

  /// 推送桥安装（探测失败降级轮询）。启动与自愈共用。
  private func installBridge() {
    if bridge.install() {
      monitor.disableFallbackPolling()
      startBridgeSelfCheck()
    } else {
      monitor.activateFallbackPolling()
    }
  }

  // MARK: - 自愈（F12-C + A1' + A2）

  /// 重装桥并验证：写入探测确认回调真的会来（软失败检测）。
  /// 连续 3 次软失败才降级轮询（正常 1 次重装即活，探测写会立即被 markPushBeat 收口急救轮询）。
  /// F12-D（2026-10-12）：重装后必须重新接线 onPasteboardChange——宿主只在 start()
  /// 接线一次，而 uninstall 会丢回调，不重接 = 重装后的桥「报信没人接」，
  /// 心跳永远不恢复 → 自愈循环永久失败（真机 17 次重装全失败的根因）。
  /// 软失败归零只看真心跳（markPushBeat 收口），install 成功 ≠ 桥活。
  func reinstallAndVerify() {
    bridge.uninstall()
    guard bridge.install() else {
      monitor.softFailureDetected()
      if monitor.softFailureCountExceeded {
        Logger.error("剪切板自愈：重装连续 \(monitor.softFailureCount) 次探测失败 → 降级轮询", module: "Clipboard")
        monitor.activateFallbackPolling()
      }
      return
    }
    // F12-D：重装后重新接线（uninstall 不再代管回调，此处接线是幂等双保险）
    bridge.onPasteboardChange = { [weak self] in
      self?.monitor.markPushBeat()
      self?.monitor.captureFromPush()
    }
    monitor.disableFallbackPolling()
    startBridgeSelfCheck()
    verifyByWrite()
  }

  /// 写入探测（F12-E v2，2026-10-15）：改用**私有 pasteboard**——私有板同样走
  /// daemon/swizzle 链路（setChangeCount: 是进程级方法，任何板写入都会触发），
  /// 能验证桥活着，但完全不碰用户剪贴板：零痕迹、零保存/恢复、零恢复竞态。
  /// 根因（F12-E）：旧探测写 NSPasteboard.general，3s 后 restore 的 clearContents
  /// 让 0.2s 补拍读到空板 → 基线不收口 → hasUnseenChange 永真 → 看门狗每
  /// 30~60s 误判桥死 → 再写探测 → 死循环（真机日志 16:22~16:49 每分钟一条 marker）。
  /// 3s 内无心跳 = 软失败（daemon 侧注册掉了）→ 计数，看门狗下轮再试。
  /// 降级路径（私有板不可用）：写 general + 豁免窗口（探测期 changeCount 不计入
  /// hasUnseenChange），结束后主动补拍收口基线，堵死循环。
  private func verifyByWrite() {
    // 先删上一条探测痕迹（历史里永远最多 1 条，F12-C）
    store.deleteVerificationRecords()
    let marker = "toolbox-bridge-verify-\(Int(Date().timeIntervalSince1970))"
    // 私有 pasteboard 探测（零用户剪贴板污染）。NSPasteboard(name:) 非可选、
    // 按名创建总成功；私有板写入同样走 daemon → setChangeCount: → swizzle 链路，
    // 能验证桥活着。若某系统版本私有板不触发推送（3s 无心跳即软失败），回退方案：
    // 写 general + monitor.beginProbeWindow() 豁免窗口 + endProbeWindowAndSettle() 收口。
    let probePB = NSPasteboard(name: NSPasteboard.Name("com.toolbox.bridge-verify"))
    probePB.clearContents()
    probePB.setString(marker, forType: .string)
    Logger.debug("剪切板自愈验证：私有板探测写入（不碰用户剪贴板）", module: "Clipboard")
    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
      guard let self, self.isActive else { return }
      if self.monitor.secondsSinceLastBeat() > 2.5 {
        self.monitor.softFailureDetected()
        Logger.warning(String(format: "剪切板自愈验证：写入探测 3s 无心跳（软失败 %d/%d）",
          self.monitor.softFailureCount, 3), module: "Clipboard")
        if self.monitor.softFailureCountExceeded {
          Logger.error("剪切板自愈：连续 3 次软失败 → 降级轮询（推送桥 daemon 侧注册疑似失效）", module: "Clipboard")
          self.monitor.activateFallbackPolling()
        }
      }
    }
  }

  /// A2：桥回调路径 IMP 自检挂载——每次捕获节拍顺手验证 IMP 在位，被顶掉当场重装。
  private func startBridgeSelfCheck() {
    monitor.onCaptureBeat = { [weak self] in
      guard let self, self.isActive, self.bridge.isInstalled, !self.bridge.isHealthy() else { return }
      Logger.warning("剪切板 A2 自检：推送桥 IMP 被顶掉 → 当场重装", module: "Clipboard")
      self.reinstallAndVerify()
    }
  }

  func stop() {
    guard isActive else { return }
    isActive = false
    hotkeyManager.uninstall()
    panelController?.hide()
    panelController = nil  // 连面板窗口/SwiftUI 树一起释放，做到零残留
    bridge.uninstall()
    bridge.onPasteboardChange = nil  // F12-D：回调生命周期归宿主，功能关闭时显式断开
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
    // F12-C（2026-10-09）：改 force 强补拍——推送桥静默失效时 changeCount 判断
    // 不可靠（基线可能被污染），force 跳过 count 判断、靠内容哈希去重防重复。
    // ⚠ 2026-10-10 修正：这里不能调 markPushBeat()——面板补拍不是推送心跳，
    // 调了会刷新 lastPushBeat 导致看门狗 silentFor 永远 < 30s，永远不报警。
    monitor.captureFromPush(force: true)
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
