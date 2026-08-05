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

  // MARK: - UI

  private var menuBarController: MenuBarController?

  // MARK: - State

  private var coreEngineInitialized = false
  private var hoverWindowCancellable: AnyCancellable?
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

  private func setupSignalHandlers() {
    signal(SIGTERM) { _ in
      AppDelegate.sharedEdgeDock?.uninstall()
      exit(0)
    }
  }

  // MARK: - NSApplicationDelegate

  func applicationDidFinishLaunching(_ notification: Notification) {
    // 标记日志会话开始
    Logger.markSessionStart()

    // 禁用 macOS 15+ 系统原生窗口吸附（避免与悬浮分屏功能冲突）
    disableNativeWindowTiling()

    // 1. 初始化 Services
    let accessibility = AccessibilityService()
    let settings = SettingsService()
    self.accessibilityService = accessibility
    self.settingsService = settings

    // 2. 初始化 MenuBarController
    let menuBar = MenuBarController(
      accessibilityService: accessibility,
      settingsService: settings
    )
    self.menuBarController = menuBar

    // 3. 设置权限授权后的回调
    accessibility.onAllPermissionsGranted = { [weak self] in
      self?.initializeCoreEngine()
    }

    // 4. 检查权限，都已授权则初始化核心引擎
    accessibility.checkAccessibilityPermission()
    accessibility.checkScreenRecordingPermission()
    if accessibility.allPermissionsGranted {
      initializeCoreEngine()
    }

    // 5. 监听睡眠/唤醒事件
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
    Logger.info("System woke up — all components resumed", module: "AppDelegate")
  }

  func applicationWillTerminate(_ notification: Notification) {
    // Restore all hidden docked windows before exit
    edgeDockCoordinator?.uninstall()
    edgeDockCoordinator = nil
    teardownCoreEngine()
    Logger.info("Application will terminate", module: "AppDelegate")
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

    // --- 鼠标滚轮翻转功能 ---
    self.scrollWheelFlipper = ScrollWheelFlipper(settingsService: settings)
    self.scrollWheelFlipper?.register(with: tapManager)
    if settings.enableScrollWheelFlip {
      self.scrollWheelFlipper?.install()
    }

    // 互斥：窗口排列拖拽期间，暂停窗口吸附追踪
    arrangementManager.onArrangementStateChange = { [weak self] isActive in
      self?.edgeDockCoordinator?.setArrangementActive(isActive)
    }

    detector.onMissionControlActivated = { [weak tracker, weak arrangementManager, weak self] in
      tracker?.isMCActive = true
      tracker?.startTracking()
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
      self?.highlightManager?.hideHighlight()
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
    keyboardInterceptor?.uninstall()
    windowArrangementManager?.uninstall()
    edgeDockCoordinator?.uninstall()
    scrollWheelFlipper?.uninstall()
    highlightManager?.hideHighlight()
    missionControlDetector?.stopDetection()
    windowHoverTracker?.stopTracking()
    eventTapManager?.uninstall()
    eventTapManager = nil
    hoverWindowCancellable?.cancel()
    hoverWindowCancellable = nil

    Logger.info("Core engine torn down", module: "AppDelegate")
  }

  // MARK: - Native Tiling

  /// 禁用 macOS 15+ 的系统原生窗口吸附功能，避免与悬浮分屏冲突
  private func disableNativeWindowTiling() {
    let defaults = UserDefaults.standard

    // 检查是否已经设置过
    let key = "MCP_NativeTilingDisabled"
    if defaults.bool(forKey: key) {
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
          defaults.set(true, forKey: key)
          Logger.info("已禁用 macOS 原生窗口吸附 (EnableStandardClickToShowDock=NO, GloballyEnabled=NO)", module: "AppDelegate")
        }
      } catch {
        Logger.warning("禁用原生窗口吸附失败: \(error)", module: "AppDelegate")
      }
    }
  }
}
