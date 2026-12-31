// Copyright 2026 Toolbox. All rights reserved.
//
// AppDelegate.swift
// 工具箱应用代理（组合根）

import SwiftUI
import Combine

class AppDelegate: NSObject, NSApplicationDelegate {

  // MARK: - Services

  private var accessibilityService: AccessibilityService?
  private var settingsService: SettingsService?

  // MARK: - Core Engine

  private var missionControlDetector: MissionControlDetector?
  private var windowHoverTracker: WindowHoverTracker?
  private var keyboardInterceptor: KeyboardInterceptor?
  private var highlightManager: HighlightOverlayManager?
  private var actionExecutor: WindowActionExecutor?
  private var eventTapManager: EventTapManager?
  /// MC 会话期 Esc/左键探测（空闲不注册）
  private var mcSessionWatcher: MCOpenKeyWatcher?
  /// MC 键盘 Carbon 门铃（F3 / ⌃↑）
  private var mcKeyboardHotkeys: MCKeyboardHotkeys?

  // MARK: - 窗口吸附

  private var edgeDockCoordinator: EdgeDockCoordinator?

  // MARK: - 清理模式（F2）

  private var cleaningModeController: CleaningModeController?

  // MARK: - 鼠标滚轮纯方向反转（SCROLL-PURE-1）

  private var scrollWheelFlipper: ScrollWheelFlipper?

  // MARK: - 访达增强（FINDER-ENHANCE-1）

  private var finderEnhancementCoordinator: FinderEnhancementCoordinator?

  // MARK: - 截图（F3，原独立应用「轻截图」并入）

  private var screenshotModule: ScreenshotModule?

  // MARK: - 剪贴板（晾衣绳版，按需创建、关闭即销毁零驻留）

  private var clipboardCoordinator: ClipboardCoordinator?
  private static weak var sharedClipboard: ClipboardCoordinator?

  // MARK: - UI

  private var menuBarController: MenuBarController?

  // MARK: - State

  private var coreEngineInitialized = false
  private var hoverWindowCancellable: AnyCancellable?
  /// 应用激活监听：Dock 图标 / MC / ⌘Tab 激活吸附应用时自动呼出+锁定（v2 兜底路径）
  private var cancellables = Set<AnyCancellable>()
  private var isSleeping = false

  // Signal handling for graceful shutdown (kill command)
  private static weak var sharedEdgeDock: EdgeDockCoordinator?

  /// 恢复所有已吸附的窗口（供 MenuBarController 调用）
  static func restoreAllDockedWindows() {
    sharedEdgeDock?.restoreAllWindows()
  }

  /// 当前吸附的窗口数量
  static var dockedWindowCount: Int {
    sharedEdgeDock?.dockedWindowCount ?? 0
  }

  /// 手动切换晾衣绳剪贴板面板（供菜单栏鼠标入口调用）
  static func toggleClipboardPanel() {
    sharedClipboard?.togglePanel()
  }

  /// SIGTERM 的 DispatchSource（必须持有，否则会被立即取消）
  private var signalSource: DispatchSourceSignal?

  private func setupSignalHandlers() {
    guard signalSource == nil else { return }
    // 用 DispatchSourceSignal 而非 signal() 处理函数：后者在信号上下文里调用
    // AppKit / Accessibility 既非异步信号安全，也会因 uninstall() 的
    // assertOnMainThread() 在非主线程直接 trap（表现为 SIGABRT 而非正常退出）。
    signal(SIGTERM, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
    source.setEventHandler {
      AppDelegate.sharedEdgeDock?.uninstall()
      AppDelegate.sharedEdgeDock = nil
      AppDelegate.sharedClipboard?.stop()
      AppDelegate.sharedClipboard = nil
      ScreenRecordingCoordinator.stopSynchronouslyForTermination()
      // SIGTERM（构建脚本 pkill / 系统关机）不会走 applicationWillTerminate，
      // 这里必须同样把外接屏点亮，否则 DDC 软关状态会残留。
      ExternalDisplaySleepController.shared.restoreBeforeTermination()
      AppDelegate.restoreNativeWindowTilingIfDisabled()
      exit(0)
    }
    source.resume()
    signalSource = source
  }

  // MARK: - NSApplicationDelegate

  func applicationDidFinishLaunching(_ notification: Notification) {
    // 标记日志会话开始
    Logger.markSessionStart()

    // 1. 初始化 Services
    let accessibility = AccessibilityService()
    let settings = SettingsService()
    self.accessibilityService = accessibility
    self.settingsService = settings

    // 2. 窗口排列已由 macOS 系统分屏承接：不再禁用原生分屏；
    //    若历史版本曾关掉，启动时还原（幂等，无标记则 no-op）
    DispatchQueue.global(qos: .utility).async {
      AppDelegate.restoreNativeWindowTilingIfDisabled()
    }

    // 3. MenuBarController
    let menuBar = MenuBarController(
      accessibilityService: accessibility,
      settingsService: settings
    )
    self.menuBarController = menuBar

    // 4.5 外接屏息屏：无需任何系统权限，先于核心引擎启动（权限未授予也能用）
    ExternalDisplaySleepController.shared.start()
    // 4.5b 系统监控（3.0）：纯公开 API，零权限、全关即停表 0 驻留
    SystemMetricsService.shared.bind(settings: settings)
    // 尽早挂载 SIGTERM 恢复处理器，避免尚未授予辅助功能权限时息屏外接屏后被杀进程留下黑屏
    setupSignalHandlers()

    // 4.6 截图模块（F3，原独立应用「轻截图」并入）：仅需屏幕录制权限（宿主已持有），
    //     随 enableScreenshot 开关启停；热键动作时点检查 isPaused（与其他模块一致）
    let screenshot = ScreenshotModule()
    screenshot.bind(settings: settings)
    self.screenshotModule = screenshot
    if settings.enableScreenshot {
      screenshot.start()
    } else {
      Logger.info("截图功能当前为关闭状态，跳过启动", module: "AppDelegate")
    }

    // 4.7 剪贴板（晾衣绳版）：零敏感权限、低功耗按需启停；关闭或暂停即销毁实例零驻留
    bindClipboardLifecycle(settings: settings)

    // 5. 先刷新权限快照再登记需求租约，避免启动瞬间无谓起停轮询 Timer
    accessibility.refreshPermissionsNow()
    accessibility.hasRegisteredDemands = true
    bindPermissionDemands(accessibility: accessibility, settings: settings)
    accessibility.onAllPermissionsGranted = { [weak self] in
      guard let self else { return }
      if self.coreEngineInitialized {
        // B-4：吊销后补授 → 仅 resume，不重建组件
        self.resumeEngineAfterPermissionRestore()
      } else {
        self.initializeCoreEngine()
      }
    }

    // B-4：权限被吊销 → 先恢复吸附窗口、挂起引擎、常驻提示
    accessibility.onPermissionsRevoked = { [weak self] in
      guard let self else { return }
      Logger.warning("Handling permission revoke — restoring docked windows", module: "AppDelegate")
      self.edgeDockCoordinator?.restoreAllWindows()
      self.suspendEngineForPermissionLoss()
      ToastHUD.show(
        "系统权限被撤销，窗口调度已暂停\n请在「系统设置 → 隐私与安全性」重新授权",
        duration: 0
      )
    }

    // 6. 检查权限，都已授权则初始化核心引擎
    accessibility.checkAccessibilityPermission()
    accessibility.checkScreenRecordingPermission()
    if accessibility.allPermissionsGranted {
      initializeCoreEngine()
    } else {
      accessibility.startPeriodicCheck()
    }

    // 截图模块入口经 ScreenshotModule.active 静态引用被菜单栏/Popover 访问，
    // 无需向 MenuBarController 额外接线（同 AppDelegate.sharedEdgeDock 模式）

    // 监听睡眠/唤醒事件
    let center = NSWorkspace.shared.notificationCenter
    center.addObserver(self, selector: #selector(systemWillSleep), name: NSWorkspace.willSleepNotification, object: nil)
    center.addObserver(self, selector: #selector(systemDidWake), name: NSWorkspace.didWakeNotification, object: nil)

    Logger.info("Application did finish launching", module: "AppDelegate")
  }
  
  @objc private func systemWillSleep() {
    isSleeping = true
    // 合盖时：所有组件暂停，能耗归零
    // 外接屏若处于息屏/遮黑状态，先恢复，避免唤醒后留下一块黑屏
    ExternalDisplaySleepController.shared.handleSystemWillSleep()
    edgeDockCoordinator?.suspend()
    scrollWheelFlipper?.suspend()
    finderEnhancementCoordinator?.suspend()
    missionControlDetector?.stopDetection()
    windowHoverTracker?.stopTracking()
    highlightManager?.endSession()   // BUG-2i：睡眠前收口 MC 会话（隐藏红点 + 注销会话期 tap），与正常失活路径对称
    eventTapManager?.uninstall()
    Logger.info("System going to sleep — all components suspended", module: "AppDelegate")
  }

  @objc private func systemDidWake() {
    isSleeping = false
    // 开盖时：恢复所有组件（含补救休眠前未能及时完成重连的外接屏）
    ExternalDisplaySleepController.shared.handleSystemDidWake()
    edgeDockCoordinator?.resume()
    scrollWheelFlipper?.resume()
    finderEnhancementCoordinator?.resume()
    missionControlDetector?.startDetection()  // 重启MC检测（含Dock observer注册 + 状态重置）
    eventTapManager?.install()
    Logger.info("System woke up — all components resumed", module: "AppDelegate")
  }

  func applicationWillTerminate(_ notification: Notification) {
    // Restore all hidden docked windows before exit.
    // 必须在进程退出前同步完成：applicationWillTerminate 返回后 AppKit 立即
    // exit，任何挂在 RunLoop / 后台队列上的恢复任务都不会被执行
    // （2026-09-09 P0-1：退出后吸附窗口永久停在屏幕外且持久化记录已删除）。
    edgeDockCoordinator?.uninstall()
    edgeDockCoordinator = nil
    AppDelegate.sharedEdgeDock = nil
    // 退出前必须把外接屏点亮：否则进程消失后只能按显示器电源键恢复
    ExternalDisplaySleepController.shared.restoreBeforeTermination()
    ScreenRecordingCoordinator.stopSynchronouslyForTermination()
    screenshotModule?.stop()
    screenshotModule = nil
    clipboardCoordinator?.stop()
    clipboardCoordinator = nil
    AppDelegate.sharedClipboard = nil
    SystemMetricsService.shared.stopAll()
    teardownCoreEngine()
    // 历史版本可能禁用过原生分屏；退出前再兜底还原一次（幂等）
    AppDelegate.restoreNativeWindowTilingIfDisabled()
    Logger.info("Application will terminate", module: "AppDelegate")
  }

  /// B-4：权限吊销时挂起核心引擎（可逆；保持 coreEngineInitialized，补授后走 resume）
  private func suspendEngineForPermissionLoss() {
    edgeDockCoordinator?.suspend()
    scrollWheelFlipper?.suspend()
    finderEnhancementCoordinator?.suspend()
    missionControlDetector?.stopDetection()
    windowHoverTracker?.stopTracking()
    highlightManager?.endSession()   // BUG-2i：挂起即收口 MC 会话（隐藏红点 + 注销会话期 tap），与正常失活路径对称
    eventTapManager?.uninstall()
    keyboardInterceptor?.deactivate()
    Logger.info("Core engine suspended due to permission loss", module: "AppDelegate")
  }

  /// B-4：权限补授后恢复引擎（组件已存在，只 resume/install）
  private func resumeEngineAfterPermissionRestore() {
    guard coreEngineInitialized else { return }
    edgeDockCoordinator?.resume()
    scrollWheelFlipper?.resume()
    finderEnhancementCoordinator?.resume()
    missionControlDetector?.startDetection()
    eventTapManager?.install()
    Logger.info("Core engine resumed after permission restore", module: "AppDelegate")
  }

  // MARK: - Core Engine Initialization

  private func bindClipboardLifecycle(settings: SettingsService) {
    func sync() {
      let shouldRun = settings.enableClipboard && !settings.isPaused
      if shouldRun {
        if clipboardCoordinator == nil {
          let coord = ClipboardCoordinator(settingsService: settings)
          coord.start()
          clipboardCoordinator = coord
          AppDelegate.sharedClipboard = coord
        }
      } else if let existing = clipboardCoordinator {
        existing.stop()
        clipboardCoordinator = nil
        AppDelegate.sharedClipboard = nil
      }
    }
    sync()
    Publishers.CombineLatest(settings.$enableClipboard, settings.$isPaused)
      .dropFirst()
      .receive(on: DispatchQueue.main)
      .sink { _ in sync() }
      .store(in: &cancellables)
  }

  private func bindPermissionDemands(accessibility: AccessibilityService, settings: SettingsService) {
    func sync() {
      let paused = settings.isPaused
      // 只要功能开启且未暂停，就按模块需求持有权限轮询租约；全关闭则停表
      accessibility.setPollingDemand(owner: "screenshot", required: !paused && settings.enableScreenshot)
      accessibility.setPollingDemand(owner: "edgeDock", required: !paused && settings.enableEdgeDock)
      accessibility.setPollingDemand(owner: "missionControl", required: !paused && (settings.enableCmdQ || settings.enableCmdW || settings.enableMCCloseEffect))
      accessibility.setPollingDemand(owner: "finderEnhancement", required: !paused && settings.enableFinderEnhancement)
    }
    sync()
    Publishers.CombineLatest4(
      settings.$isPaused,
      settings.$enableScreenshot,
      settings.$enableEdgeDock,
      settings.$enableCmdQ
    )
    .dropFirst()
    .receive(on: DispatchQueue.main)
    .sink { _ in sync() }
    .store(in: &cancellables)
    Publishers.CombineLatest3(settings.$enableCmdW, settings.$enableMCCloseEffect, settings.$enableFinderEnhancement)
      .dropFirst()
      .receive(on: DispatchQueue.main)
      .sink { _ in sync() }
      .store(in: &cancellables)
  }

  /// 初始化核心引擎，仅执行一次
  private func initializeCoreEngine() {
    guard !coreEngineInitialized else { return }
    coreEngineInitialized = true

    guard let settings = settingsService else {
      Logger.error("SettingsService is nil during core engine initialization", module: "AppDelegate")
      return
    }

    let dockInspector = DockAXInspector()
    let detector = MissionControlDetector(dockInspector: dockInspector)
    let tracker = WindowHoverTracker(dockInspector: dockInspector)
    let executor = WindowActionExecutor()
    // macOS 27：关闭/最小化窗口后剩余缩略图重排，失效缓存迫使 hover 重新遍历
    executor.onWindowLayoutChanged = { [weak dockInspector] in
      dockInspector?.invalidateCache()
    }
    let highlight = HighlightOverlayManager()
    let interceptor = KeyboardInterceptor(
      missionControlDetector: detector,
      windowHoverTracker: tracker,
      settingsService: settings,
      actionExecutor: executor
    )

    // --- 统一 CGEvent Tap 管理器 ---
    let tapManager = EventTapManager()
    self.eventTapManager = tapManager
    // MC-R2 会话挂死看门狗：重建后只剩 MC 会话 tap（0x402）且 MC 未激活 → 不重建
    tapManager.shouldKeepTapProvider = { [weak detector] in
      detector?.getMCActive() ?? false
    }

    // --- 窗口吸附功能 ---
    self.edgeDockCoordinator = EdgeDockCoordinator(settingsService: settings)
    self.edgeDockCoordinator?.install()
    AppDelegate.sharedEdgeDock = self.edgeDockCoordinator
    setupSignalHandlers()

    // --- 清理模式（F2）：未锁定时零注册零开销，开关开启即注册消费全部键盘事件 ---
    let cleaningMode = CleaningModeController(settingsService: settings)
    cleaningMode.register(with: tapManager)
    self.cleaningModeController = cleaningMode

    // --- 鼠标滚轮方向反转与两段惯性平滑（SCROLL-PURE-1：独立专用线程，掩码仅 scrollWheel）---
    let scrollFlipper = ScrollWheelFlipper(settingsService: settings)
    scrollFlipper.install()
    self.scrollWheelFlipper = scrollFlipper

    // --- 访达增强（FINDER-ENHANCE-1：仅 Finder 前台挂载 ⌘X/⌘V，搭配原生 FinderSync 右键扩展）---
    let finderEnhancement = FinderEnhancementCoordinator(settingsService: settings)
    finderEnhancement.install(with: tapManager)
    self.finderEnhancementCoordinator = finderEnhancement

    // --- MC 会话期 Esc/左键探测（空闲不挂；F3/⌃↑ 走 Carbon 门铃）---
    let mcSessionWatcher = MCOpenKeyWatcher()
    mcSessionWatcher.detector = detector
    self.mcSessionWatcher = mcSessionWatcher
    let mcHotkeys = MCKeyboardHotkeys()
    mcHotkeys.onOpenMissionControl = { [weak detector, weak settings] in
      guard settings?.isPaused != true, settings?.isCleaningModeActive != true else { return }
      detector?.armBurstFromKey()
    }
    self.mcKeyboardHotkeys = mcHotkeys

    detector.onMissionControlActivated = { [weak tracker, weak self, weak mcSessionWatcher, weak tapManager] in
      tracker?.isMCActive = true
      tracker?.startTracking()
      MCExitEffectCoordinator.shared.prepareIfNeeded()
      self?.highlightManager?.beginSession()   // P-7：会话期注册 tap，mouseMoved 即时显点
      self?.edgeDockCoordinator?.setMCActive(true)
      self?.keyboardInterceptor?.activate()
      if let mcSessionWatcher, let tapManager, !tapManager.isRegistered(mcSessionWatcher) {
        tapManager.register(mcSessionWatcher)
      }
      // 激活后立刻 hover 一次：鼠标若已停在缩略图上，不必等 250ms 兜底或下一次 mouseMoved
      tracker?.updateHoverNow()
    }

    // 连接 MC 悬停窗口的吸附检测
    tracker.dockedWindowChecker = { [weak self] windowID, pid in
      self?.edgeDockCoordinator?.isWindowDocked(windowID: windowID, pid: pid) ?? false
    }
    tracker.dockedWindowResolver = { [weak self] title, bounds in
      self?.edgeDockCoordinator?.resolveDockedWindow(thumbnailTitle: title, thumbnailBounds: bounds)
    }

    // 连接 MC 中点击吸附窗口的贴边呼出+锁定
    highlight.onDockedWindowClicked = { [weak self] windowID, pid in
      self?.highlightManager?.dismissMissionControl()
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
        self?.edgeDockCoordinator?.peekAndLockWindow(windowID: windowID, pid: pid)
      }
    }
    detector.onMissionControlDeactivated = { [weak tracker, weak self, weak mcSessionWatcher, weak tapManager] in
      tracker?.isMCActive = false
      tracker?.stopTracking()
      self?.highlightManager?.endSession()   // P-7：会话期 tap 注销（含视觉隐藏）
      self?.edgeDockCoordinator?.setMCActive(false)
      self?.keyboardInterceptor?.deactivate()
      if let mcSessionWatcher {
        tapManager?.unregister(mcSessionWatcher)
      }
    }
    // 方案 E-③：布局全量重建后补 hover（对齐「碰顶部就好」）
    detector.onSnapshotRebuilt = { [weak tracker] in
      tracker?.updateHoverNow()
    }
    // 点击后 1.0s 若 MC 仍在：目标5 锁由 redDotsEnabled 承担，此处无需补画。
    detector.onDismissProbeStillActive = { }

    hoverWindowCancellable = tracker.$currentHoverWindow
      .receive(on: DispatchQueue.main)
      .sink { [weak self] hoverWindow in
        guard tracker.isMCActive else {
          self?.highlightManager?.hideHighlightNow()
          return
        }
        if let window = hoverWindow {
          self?.highlightManager?.showHighlight(on: window.bounds, hoverWindow: window)
          if window.isDocked {
            self?.edgeDockCoordinator?.pulseLine(for: window.windowID)
          }
        } else {
          self?.highlightManager?.hideHighlightNow()
        }
      }

    // --- 键盘拦截器（MC 激活时才注册到 EventTapManager）---
    interceptor.register(with: tapManager)

    // --- 高亮覆盖层（MC 激活时注册到 tap manager）---
    highlight.isPausedProvider = { [weak settings] in settings?.isPaused ?? false }
    highlight.shortcutFlagsProvider = { [weak settings] in
      (settings?.enableCmdW ?? true, settings?.enableCmdQ ?? true)
    }
    highlight.register(with: tapManager)

    detector.startDetection()
    // 权限齐全后停表由 AccessibilityService.evaluateGrantState 负责
    accessibilityService?.startPeriodicCheck()

    // 应用激活 → 召回吸附窗口：观察者已移入 EdgeDockCoordinator 并按需挂载
    //（G2 点击零功耗：无吸附窗时不订阅 didActivateApplication——A→B 切应用零唤醒）。
    // Dock 图标点击 / MC / ⌘Tab 三条路径仍由该通知覆盖（有吸附窗时才工作）。

    // 连接交通灯点击 → 窗口操作 + 调度中心关窗 Metal 特效
    let exitCoordinator = MCExitEffectCoordinator.shared
    exitCoordinator.settingsService = settings
    highlight.hoverTracker = tracker
    highlight.actionExecutor = executor
    highlight.effectCoordinator = exitCoordinator
    interceptor.effectCoordinator = exitCoordinator
    interceptor.onWillPerformWindowAction = { [weak highlight] in
      highlight?.hideHighlightNow()
    }

    self.missionControlDetector = detector
    // F3/⌃↑：Carbon 门铃（未命中不进进程）；会话期 Esc/左键由 mcSessionWatcher 按需挂载
    mcHotkeys.install()
    self.windowHoverTracker = tracker
    self.keyboardInterceptor = interceptor
    self.highlightManager = highlight
    self.actionExecutor = executor

    // --- MC 检测走 WindowServerEvents 811/815 创建与升层事件 + 单窗口级 level 信号 ---
    Logger.info("Core engine initialized successfully (v7.0)", module: "AppDelegate")
  }

  // MARK: - Teardown

  /// 清理所有核心引擎资源
  private func teardownCoreEngine() {
    accessibilityService?.stopPeriodicCheck()
    mcKeyboardHotkeys?.uninstall()
    mcKeyboardHotkeys = nil
    if let watcher = mcSessionWatcher {
      eventTapManager?.unregister(watcher)
    }
    mcSessionWatcher = nil
    cleaningModeController?.uninstall()
    cleaningModeController = nil
    scrollWheelFlipper?.uninstall()
    scrollWheelFlipper = nil
    finderEnhancementCoordinator?.uninstall()
    finderEnhancementCoordinator = nil
    keyboardInterceptor?.uninstall()
    edgeDockCoordinator?.uninstall()
    highlightManager?.endSession()   // P-7：会话期 tap 一并注销（eventTapManager.uninstall 也会整体拆，双保险）
    MCExitEffectCoordinator.shared.stopAll()
    missionControlDetector?.stopDetection()
    windowHoverTracker?.stopTracking()
    eventTapManager?.uninstall()
    eventTapManager = nil
    hoverWindowCancellable?.cancel()
    hoverWindowCancellable = nil

    Logger.info("Core engine torn down", module: "AppDelegate")
  }

  // MARK: - Native Tiling

  /// 历史版本「已禁用原生分屏」标记（本应用 UserDefaults）。
  /// 排列功能删除后不再写入；仅用于启动/退出时检测并还原。
  private static let nativeTilingDisabledMarkerKey = "MCP_NativeTilingDisabled"

  /// 还原系统原生窗口整理设置。
  /// 窗口排列已删除、分屏交还 macOS：若历史版本曾 `defaults write` 关掉原生分屏，
  /// 这里写回 YES 并清除标记。同步执行；幂等——无标记时直接返回。
  static func restoreNativeWindowTilingIfDisabled() {
    let defaults = UserDefaults.standard
    guard defaults.bool(forKey: nativeTilingDisabledMarkerKey) else { return }

    for (key, label) in [("GloballyEnabled", "GloballyEnabled"),
                         ("EnableStandardClickToShowDock", "EnableStandardClickToShowDock")] {
      let process = Process()
      process.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
      process.arguments = ["write", "com.apple.WindowManager", key, "-bool", "YES"]
      do {
        try process.run()
        process.waitUntilExit()
        if process.terminationStatus != 0 {
          Logger.warning("还原原生窗口整理失败 (\(label)) status=\(process.terminationStatus)", module: "AppDelegate")
        }
      } catch {
        Logger.warning("还原原生窗口整理失败 (\(label)): \(error)", module: "AppDelegate")
      }
    }

    defaults.removeObject(forKey: nativeTilingDisabledMarkerKey)
    Logger.info("已还原 macOS 原生窗口整理 (GloballyEnabled=YES, EnableStandardClickToShowDock=YES)", module: "AppDelegate")
  }
}
