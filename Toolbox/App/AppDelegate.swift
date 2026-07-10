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
  private var audioVolumeService: AudioVolumeService?

  // MARK: - Core Engine

  private var missionControlDetector: MissionControlDetector?
  private var windowHoverTracker: WindowHoverTracker?
  private var keyboardInterceptor: KeyboardInterceptor?
  private var highlightManager: HighlightOverlayManager?
  private var actionExecutor: WindowActionExecutor?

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
  private var healthCheckTimer: Timer?
  private var isSleeping = false

  // Signal handling for graceful shutdown (kill command)
  private static weak var sharedEdgeDock: EdgeDockCoordinator?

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
    let audioVolume = AudioVolumeService()
    self.accessibilityService = accessibility
    self.settingsService = settings
    self.audioVolumeService = audioVolume

    // 2. 初始化 MenuBarController
    let menuBar = MenuBarController(
      accessibilityService: accessibility,
      settingsService: settings,
      audioVolumeService: audioVolume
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

    // 5. 启动音量控制服务（不依赖辅助功能权限）
    audioVolume.start()
    
    // 6. 监听睡眠/唤醒事件
    let center = NSWorkspace.shared.notificationCenter
    center.addObserver(self, selector: #selector(systemWillSleep), name: NSWorkspace.willSleepNotification, object: nil)
    center.addObserver(self, selector: #selector(systemDidWake), name: NSWorkspace.didWakeNotification, object: nil)

    Logger.info("Application did finish launching", module: "AppDelegate")
  }
  
  @objc private func systemWillSleep() {
    isSleeping = true
    healthCheckTimer?.invalidate()
    Logger.info("System going to sleep, health check paused", module: "AppDelegate")
  }
  
  @objc private func systemDidWake() {
    isSleeping = false
    // 唤醒后重启健康检查
    healthCheckTimer = Timer.scheduledTimer(
      withTimeInterval: 30.0,
      repeats: true
    ) { [weak self] _ in
      guard !(self?.isSleeping ?? true) else { return }
      self?.performHealthCheck()
    }
    Logger.info("System woke up, health check resumed", module: "AppDelegate")
  }

  func applicationWillTerminate(_ notification: Notification) {
    // Restore all hidden docked windows before exit
    edgeDockCoordinator?.uninstall()
    edgeDockCoordinator = nil
    teardownCoreEngine()
    audioVolumeService?.stop()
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
    }
    detector.onMissionControlDeactivated = { [weak tracker, weak arrangementManager, weak self] in
      tracker?.isMCActive = false
      tracker?.stopTracking()
      self?.highlightManager?.hideHighlight()
      arrangementManager?.setMCActive(false)
      self?.edgeDockCoordinator?.setMCActive(false)
    }

    hoverWindowCancellable = tracker.$currentHoverWindow
      .receive(on: DispatchQueue.main)
      .sink { [weak self] hoverWindow in
        if let window = hoverWindow {
          self?.highlightManager?.showHighlight(on: window.bounds)
        } else {
          self?.highlightManager?.hideHighlight()
        }
      }

    if !interceptor.install() {
      Logger.error("Failed to install keyboard interceptor", module: "AppDelegate")
    }

    detector.startDetection()
    accessibilityService?.startPeriodicCheck()

    healthCheckTimer = Timer.scheduledTimer(
      withTimeInterval: 30.0,
      repeats: true
    ) { [weak self] _ in
      guard !(self?.isSleeping ?? true) else { return }
      self?.performHealthCheck()
    }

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
    healthCheckTimer?.invalidate()
    healthCheckTimer = nil
    accessibilityService?.stopPeriodicCheck()
    keyboardInterceptor?.uninstall()
    windowArrangementManager?.uninstall()
    edgeDockCoordinator?.uninstall()
    scrollWheelFlipper?.uninstall()
    missionControlDetector?.stopDetection()
    windowHoverTracker?.stopTracking()
    highlightManager?.hideHighlight()
    hoverWindowCancellable?.cancel()
    hoverWindowCancellable = nil

    Logger.info("Core engine torn down", module: "AppDelegate")
  }

  // MARK: - Health Check

  /// 定期检查 Event Tap 健康状态
  private func performHealthCheck() {
    guard let interceptor = keyboardInterceptor else { return }

    if !interceptor.isEventTapEnabled() {
      Logger.warning("Event Tap health check: tap is disabled, attempting reinstall", module: "HealthCheck")

      interceptor.uninstall()
      if interceptor.install() {
        Logger.info("Event Tap reinstalled successfully", module: "HealthCheck")
      } else {
        Logger.error("Event Tap reinstall failed", module: "HealthCheck")
      }
    }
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

    // 通过 defaults write 禁用系统原生窗口吸附
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
    process.arguments = ["write", "com.apple.WindowManager", "EnableStandardClickToShowDock", "-bool", "NO"]

    do {
      try process.run()
      process.waitUntilExit()

      let process2 = Process()
      process2.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
      process2.arguments = ["write", "com.apple.WindowManager", "GloballyEnabled", "-bool", "NO"]
      try process2.run()
      process2.waitUntilExit()

      defaults.set(true, forKey: key)
      Logger.info("已禁用 macOS 原生窗口吸附 (EnableStandardClickToShowDock=NO, GloballyEnabled=NO)", module: "AppDelegate")
    } catch {
      Logger.warning("禁用原生窗口吸附失败: \(error)", module: "AppDelegate")
    }
  }
}
