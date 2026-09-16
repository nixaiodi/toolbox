// Copyright 2026 Toolbox. All rights reserved.
//
// AppDelegate.swift
// 工具箱 v3.0 应用代理（组合根）
//
// v3.0 变化：
// - 移除 onIdleCheck / cacheAllWindowsBounds（不再需要 bounds 缓存）
// - 新增 MC 激活时设置 tracker.isMCActive = true
// - MC 退出时设置 tracker.isMCActive = false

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

  // MARK: - 窗口排列

  private var windowArrangementManager: WindowArrangementManager?

  // MARK: - 窗口吸附

  private var edgeDockCoordinator: EdgeDockCoordinator?

  // MARK: - 鼠标滚轮翻转

  private var scrollWheelFlipper: ScrollWheelFlipper?

  // MARK: - 清理模式（F2）

  private var cleaningModeController: CleaningModeController?

  // MARK: - 剪切板（F1）

  private var clipboardCoordinator: ClipboardCoordinator?
  private var clipboardEnableCancellable: AnyCancellable?
  private var clipboardHotkeyCancellable: AnyCancellable?

  // MARK: - 截图（F3，原独立应用「轻截图」并入）

  private var screenshotModule: ScreenshotModule?

  // MARK: - UI

  private var menuBarController: MenuBarController?

  // MARK: - State

  private var coreEngineInitialized = false
  private var hoverWindowCancellable: AnyCancellable?
  private var nativeTilingCancellable: AnyCancellable?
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

  /// SIGTERM 的 DispatchSource（必须持有，否则会被立即取消）
  private var signalSource: DispatchSourceSignal?

  private func setupSignalHandlers() {
    // 用 DispatchSourceSignal 而非 signal() 处理函数：后者在信号上下文里调用
    // AppKit / Accessibility 既非异步信号安全，也会因 uninstall() 的
    // assertOnMainThread() 在非主线程直接 trap（表现为 SIGABRT 而非正常退出）。
    signal(SIGTERM, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
    source.setEventHandler {
      AppDelegate.sharedEdgeDock?.uninstall()
      AppDelegate.sharedEdgeDock = nil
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

    // 1. 初始化 Services（提前：原生分屏接管决策需要读取用户设置）
    let accessibility = AccessibilityService()
    let settings = SettingsService()
    self.accessibilityService = accessibility
    self.settingsService = settings

    // 2. 禁用 macOS 15+ 系统原生窗口吸附（仅当用户开启「接管系统原生分屏」）
    if settings.manageNativeTiling {
      disableNativeWindowTiling()
    } else {
      // 用户已关闭接管：确保系统设置处于还原状态（兜底上次强退未还原的情况）
      DispatchQueue.global(qos: .utility).async {
        AppDelegate.restoreNativeWindowTilingIfDisabled()
      }
    }

    // 3. 订阅开关变化：切换时立即生效（P0-8 可逆化）
    nativeTilingCancellable = settings.$manageNativeTiling
      .dropFirst()
      .removeDuplicates()
      .receive(on: DispatchQueue.main)
      .sink { [weak self] enabled in
        if enabled {
          self?.disableNativeWindowTiling()
        } else {
          DispatchQueue.global(qos: .utility).async {
            AppDelegate.restoreNativeWindowTilingIfDisabled()
          }
        }
      }

    // 4. MenuBarController
    let menuBar = MenuBarController(
      accessibilityService: accessibility,
      settingsService: settings
    )
    self.menuBarController = menuBar

    // 4.5 剪切板模块（F1）：不依赖权限，随功能开关启停
    setupClipboard(settings: settings)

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

    // 5. 设置权限授权后的回调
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
      // B-4：未齐全时从启动即轮询，补授后自动初始化（此前只在引擎 init 后才 start）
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
    edgeDockCoordinator?.suspend()
    windowArrangementManager?.suspend()
    scrollWheelFlipper?.suspend()
    missionControlDetector?.stopDetection()
    windowHoverTracker?.stopTracking()
    eventTapManager?.uninstall()
    clipboardCoordinator?.suspend()
    Logger.info("System going to sleep — all components suspended", module: "AppDelegate")
  }

  @objc private func systemDidWake() {
    isSleeping = false
    // 开盖时：恢复所有组件
    edgeDockCoordinator?.resume()
    windowArrangementManager?.resume()
    scrollWheelFlipper?.resume()
    missionControlDetector?.startDetection()  // 重启MC检测（含Dock observer注册 + 状态重置）
    eventTapManager?.install()
    if settingsService?.enableClipboardHistory == true {
      clipboardCoordinator?.resume()  // 唤醒重启监听（内部重新基线 changeCount）
    }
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
    clipboardCoordinator?.stop()
    clipboardCoordinator = nil
    screenshotModule?.stop()
    screenshotModule = nil
    teardownCoreEngine()
    // P0-8：用户关闭了「接管系统原生分屏」时，退出前还原系统设置
    AppDelegate.restoreNativeWindowTilingIfDisabled()
    Logger.info("Application will terminate", module: "AppDelegate")
  }

  // MARK: - 剪切板（F1）

  /// 初始化剪切板模块：按开关启停；快捷键变化即时重注册
  private func setupClipboard(settings: SettingsService) {
    let store = ClipboardStore()
    let monitor = ClipboardMonitor(store: store, settingsService: settings)
    let coordinator = ClipboardCoordinator(settingsService: settings, store: store, monitor: monitor)
    self.clipboardCoordinator = coordinator

    if settings.enableClipboardHistory {
      coordinator.start()
    } else {
      Logger.info("剪切板功能当前为关闭状态，跳过启动", module: "AppDelegate")
    }

    clipboardEnableCancellable = settings.$enableClipboardHistory
      .dropFirst()
      .removeDuplicates()
      .receive(on: DispatchQueue.main)
      .sink { enabled in
        if enabled {
          coordinator.start()
        } else {
          coordinator.stop()
        }
      }

    clipboardHotkeyCancellable = Publishers.CombineLatest(
      settings.$clipboardHotkeyCode,
      settings.$clipboardHotkeyModifiers
    )
    .dropFirst()
    .receive(on: DispatchQueue.main)
    .sink { [weak coordinator] _, _ in
      coordinator?.applyHotkey()
    }
  }

  /// B-4：权限吊销时挂起核心引擎（可逆；保持 coreEngineInitialized，补授后走 resume）
  private func suspendEngineForPermissionLoss() {
    edgeDockCoordinator?.suspend()
    windowArrangementManager?.suspend()
    scrollWheelFlipper?.suspend()
    missionControlDetector?.stopDetection()
    windowHoverTracker?.stopTracking()
    eventTapManager?.uninstall()
    keyboardInterceptor?.deactivate()
    Logger.info("Core engine suspended due to permission loss", module: "AppDelegate")
  }

  /// B-4：权限补授后恢复引擎（组件已存在，只 resume/install）
  private func resumeEngineAfterPermissionRestore() {
    guard coreEngineInitialized else { return }
    edgeDockCoordinator?.resume()
    windowArrangementManager?.resume()
    if settingsService?.enableScrollWheelFlip == true {
      scrollWheelFlipper?.install()
    }
    missionControlDetector?.startDetection()
    eventTapManager?.install()
    Logger.info("Core engine resumed after permission restore", module: "AppDelegate")
  }

  // MARK: - Core Engine Initialization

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

    // --- 窗口排列功能 ---
    let arrangementManager = WindowArrangementManager(settingsService: settings)
    arrangementManager.install()

    // --- 窗口吸附功能 ---
    self.edgeDockCoordinator = EdgeDockCoordinator(settingsService: settings)
    self.edgeDockCoordinator?.install()
    AppDelegate.sharedEdgeDock = self.edgeDockCoordinator
    setupSignalHandlers()

    // --- F-5：剪切板热键兜底挂到统一 EventTapManager（Carbon 被抢派发的界面保证呼出） ---
    self.clipboardCoordinator?.register(with: tapManager)

    // --- 鼠标滚轮翻转功能 ---
    self.scrollWheelFlipper = ScrollWheelFlipper(settingsService: settings)
    self.scrollWheelFlipper?.register(with: tapManager)
    if settings.enableScrollWheelFlip {
      self.scrollWheelFlipper?.install()
    }

    // --- 清理模式（F2）：未锁定时零注册零开销，开关开启即注册消费全部键盘事件 ---
    let cleaningMode = CleaningModeController(settingsService: settings)
    cleaningMode.register(with: tapManager)
    self.cleaningModeController = cleaningMode

    // 互斥：窗口排列拖拽期间，暂停窗口吸附追踪
    arrangementManager.onArrangementStateChange = { [weak self] isActive in
      self?.edgeDockCoordinator?.setArrangementActive(isActive)
    }

    detector.onMissionControlActivated = { [weak tracker, weak arrangementManager, weak self] in
      tracker?.isMCActive = true
      tracker?.startTracking()
      self?.highlightManager?.beginSession()   // P-7：会话期注册 tap，mouseMoved 即时显点
      arrangementManager?.setMCActive(true)
      self?.edgeDockCoordinator?.setMCActive(true)
      self?.keyboardInterceptor?.activate()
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
    detector.onMissionControlDeactivated = { [weak tracker, weak arrangementManager, weak self] in
      tracker?.isMCActive = false
      tracker?.stopTracking()
      self?.highlightManager?.endSession()   // P-7：会话期 tap 注销（含视觉隐藏）
      arrangementManager?.setMCActive(false)
      self?.edgeDockCoordinator?.setMCActive(false)
      self?.keyboardInterceptor?.deactivate()
    }

    hoverWindowCancellable = tracker.$currentHoverWindow
      .receive(on: DispatchQueue.main)
      .sink { [weak self] hoverWindow in
        if let window = hoverWindow {
          self?.highlightManager?.showHighlight(on: window.bounds)
          // 悬停的窗口如果被吸附，脉冲边缘线条提示
          if window.isDocked {
            self?.edgeDockCoordinator?.pulseLine(for: window.windowID)
          }
        } else {
          self?.highlightManager?.hideHighlight()
        }
      }

    // --- 键盘拦截器（MC 激活时才注册到 EventTapManager）---
    interceptor.register(with: tapManager)

    // --- 高亮覆盖层（MC 激活时注册到 tap manager）---
    highlight.register(with: tapManager)

    detector.startDetection()
    // 权限齐全后停表由 AccessibilityService.evaluateGrantState 负责
    accessibilityService?.startPeriodicCheck()

    // 连接交通灯点击 → 窗口操作
    highlight.hoverTracker = tracker
    highlight.actionExecutor = executor

    self.missionControlDetector = detector
    self.windowHoverTracker = tracker
    self.keyboardInterceptor = interceptor
    self.highlightManager = highlight
    self.actionExecutor = executor
    self.windowArrangementManager = arrangementManager

    Logger.info("Core engine initialized successfully (v7.0)", module: "AppDelegate")
  }

  // MARK: - Teardown

  /// 清理所有核心引擎资源
  private func teardownCoreEngine() {
    accessibilityService?.stopPeriodicCheck()
    cleaningModeController?.uninstall()
    cleaningModeController = nil
    keyboardInterceptor?.uninstall()
    windowArrangementManager?.uninstall()
    edgeDockCoordinator?.uninstall()
    scrollWheelFlipper?.uninstall()
    highlightManager?.endSession()   // P-7：会话期 tap 一并注销（eventTapManager.uninstall 也会整体拆，双保险）
    missionControlDetector?.stopDetection()
    windowHoverTracker?.stopTracking()
    eventTapManager?.uninstall()
    eventTapManager = nil
    hoverWindowCancellable?.cancel()
    hoverWindowCancellable = nil

    Logger.info("Core engine torn down", module: "AppDelegate")
  }

  // MARK: - Native Tiling

  /// 「已禁用原生窗口吸附」标记（本应用 UserDefaults）
  private static let nativeTilingDisabledMarkerKey = "MCP_NativeTilingDisabled"

  /// 禁用 macOS 15+ 的系统原生窗口吸附功能，避免与悬浮分屏冲突
  private func disableNativeWindowTiling() {
    let defaults = UserDefaults.standard

    // 检查是否已经设置过
    if defaults.bool(forKey: Self.nativeTilingDisabledMarkerKey) {
      Logger.debug("原生窗口吸附已在此前会话中禁用，跳过", module: "AppDelegate")
      return
    }

    // 异步执行 defaults write，避免阻塞 launchd 导致 watchdog 超时
    DispatchQueue.global(qos: .utility).async {
      let semaphore = DispatchSemaphore(value: 0)
      let timeout: TimeInterval = 5.0

      let process = Process()
      process.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
      process.arguments = ["write", "com.apple.WindowManager", "EnableStandardClickToShowDock", "-bool", "NO"]
      process.terminationHandler = { _ in semaphore.signal() }

      do {
        try process.run()
        let result = semaphore.wait(timeout: .now() + timeout)
        if result == .timedOut {
          process.terminate()
          Logger.warning("禁用原生窗口吸附超时 (5s)", module: "AppDelegate")
          return
        }

        let process2 = Process()
        process2.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
        process2.arguments = ["write", "com.apple.WindowManager", "GloballyEnabled", "-bool", "NO"]
        process2.terminationHandler = { _ in semaphore.signal() }

        try process2.run()
        let result2 = semaphore.wait(timeout: .now() + timeout)
        if result2 == .timedOut {
          process2.terminate()
          Logger.warning("禁用原生窗口吸附超时 (5s)", module: "AppDelegate")
          return
        }

        DispatchQueue.main.async {
          defaults.set(true, forKey: Self.nativeTilingDisabledMarkerKey)
          Logger.info("已禁用 macOS 原生窗口吸附 (EnableStandardClickToShowDock=NO, GloballyEnabled=NO)", module: "AppDelegate")
        }
      } catch {
        Logger.warning("禁用原生窗口吸附失败: \(error)", module: "AppDelegate")
      }
    }
  }

  /// 还原系统原生窗口整理设置（P0-8 可逆化）。
  /// 仅当用户关闭了「接管系统原生分屏」时执行：把启动时改写的两项写回系统
  /// 默认开启，并清除禁用标记。同步执行（退出路径需要保证完成后再退）；
  /// 幂等——重复调用只会重复写相同的值，无副作用。
  static func restoreNativeWindowTilingIfDisabled() {
    let defaults = UserDefaults.standard
    // 未显式关闭接管（含键不存在）时不做任何事，保持既有行为
    guard defaults.object(forKey: AppSettings.manageNativeTiling) as? Bool == false else { return }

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
