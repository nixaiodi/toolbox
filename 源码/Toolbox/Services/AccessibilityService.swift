import ApplicationServices
import AppKit

class AccessibilityService: NSObject, ObservableObject {

  @Published var isAccessibilityTrusted: Bool = false
  @Published var isScreenRecordingGranted: Bool = false
  @Published var allPermissionsGranted: Bool = false

  var onAllPermissionsGranted: (() -> Void)?
  /// B-4：权限从「齐全」变为「缺失」时回调（主线程）
  var onPermissionsRevoked: (() -> Void)?

  private var permissionCheckTimer: Timer?
  private let periodicCheckInterval: TimeInterval = 5.0
  private var hasPromptedScreenRecording = false
  private var isSleeping = false
  /// 共用权限轮询租约（当所有需要系统权限的模块全部关闭时停止 5s 轮询）
  private var pollingLeaseRegistry = SharedServiceLeaseRegistry()
  
  override init() {
    super.init()
    let center = NSWorkspace.shared.notificationCenter
    center.addObserver(self, selector: #selector(systemWillSleep), name: NSWorkspace.willSleepNotification, object: nil)
    center.addObserver(self, selector: #selector(systemDidWake), name: NSWorkspace.didWakeNotification, object: nil)
  }

  deinit {
    NSWorkspace.shared.notificationCenter.removeObserver(self)
    stopPeriodicCheck()
  }
  
  @objc private func systemWillSleep() {
    isSleeping = true
  }
  
  @objc private func systemDidWake() {
    isSleeping = false
  }

  /// 立即查询辅助功能授权；返回值供需要同步判断的调用点使用，
  /// 启停/轮询等"只关心状态回写"的调用点有意忽略它（2026-09-09 P2-2）。
  @discardableResult
  func checkAccessibilityPermission() -> Bool {
    let trusted = AXIsProcessTrusted()
    let apply = { [weak self] in
      guard let self else { return }
      self.isAccessibilityTrusted = trusted
      self.evaluateGrantState()
    }
    if Thread.isMainThread {
      apply()
    } else {
      DispatchQueue.main.async(execute: apply)
    }
    return trusted
  }

  /// 立即查询屏幕录制授权；返回值供需要同步判断的调用点使用，
  /// 启停/轮询等"只关心状态回写"的调用点有意忽略它（2026-09-09 P2-2）。
  @discardableResult
  func checkScreenRecordingPermission() -> Bool {
    let granted: Bool
    if #available(macOS 10.15, *) {
      granted = CGPreflightScreenCaptureAccess()
    } else {
      granted = false
    }
    let apply = { [weak self] in
      guard let self else { return }
      self.isScreenRecordingGranted = granted
      self.evaluateGrantState()
    }
    if Thread.isMainThread {
      apply()
    } else {
      DispatchQueue.main.async(execute: apply)
    }
    return granted
  }

  func requestAccessibilityPermission() {
    let options = [kAXTrustedCheckOptionPrompt.takeRetainedValue(): true] as CFDictionary
    let trusted = AXIsProcessTrustedWithOptions(options)
    DispatchQueue.main.async { [weak self] in
      self?.isAccessibilityTrusted = trusted
      if trusted { self?.evaluateGrantState() }
    }
  }

  func requestScreenRecordingPermission() {
    guard #available(macOS 10.15, *) else { return }
    if !hasPromptedScreenRecording {
      // 首次请求：触发系统权限对话框（自动将应用添加到列表），不打开设置
      _ = CGRequestScreenCaptureAccess()
      hasPromptedScreenRecording = true
    } else {
      // 后续请求：系统对话框不会再弹出，直接打开设置页面
      openScreenRecordingSettings()
    }
  }

  func openAccessibilitySettings() {
    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
  }

  func openScreenRecordingSettings() {
    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
  }

  /// 申请/释放权限兜底轮询租约（模块开启且需要对应权限时申请，关闭时释放）
  func setPollingDemand(owner: String, required: Bool) {
    guard Thread.isMainThread else {
      DispatchQueue.main.async { [weak self] in
        self?.setPollingDemand(owner: owner, required: required)
      }
      return
    }
    if required {
      _ = pollingLeaseRegistry.acquire(service: .accessibilityPolling, owner: owner)
      if !allPermissionsGranted {
        startPeriodicCheck()
      }
    } else {
      if pollingLeaseRegistry.release(service: .accessibilityPolling, owner: owner) {
        stopPeriodicCheck()
      }
    }
  }

  func startPeriodicCheck() {
    guard Thread.isMainThread else {
      DispatchQueue.main.async { [weak self] in self?.startPeriodicCheck() }
      return
    }
    guard permissionCheckTimer == nil, !allPermissionsGranted else { return }
    // 若已有显式租约表但当前无任何模块需要权限，跳过轮询
    let hasExplicitNoDemand = !pollingLeaseRegistry.isActive(.accessibilityPolling) && hasRegisteredDemands
    guard !hasExplicitNoDemand else { return }
    let timer = Timer.scheduledTimer(withTimeInterval: periodicCheckInterval, repeats: true) { [weak self] _ in
      guard !(self?.isSleeping ?? true) else { return }
      self?.performPeriodicCheck()
    }
    timer.tolerance = 1.0
    permissionCheckTimer = timer
  }

  /// 是否接入了模块需求登记（未登记前保持兼容行为）
  var hasRegisteredDemands = false

  func stopPeriodicCheck() {
    permissionCheckTimer?.invalidate()
    permissionCheckTimer = nil
  }

  /// Popover 每次显示时调用（事件驱动，零常驻成本）——B-4 补授盲区
  func refreshPermissionsNow() {
    performPeriodicCheck()
  }

  private func performPeriodicCheck() {
    // check* 内部异步回主线程后会 evaluateGrantState
    checkAccessibilityPermission()
    checkScreenRecordingPermission()
  }

  /// 统一评估授权态：齐全→初始化/停表；从有变无→吊销回调并重启轮询（B-4）
  private func evaluateGrantState() {
    let granted = isAccessibilityTrusted && isScreenRecordingGranted
    let wasGranted = allPermissionsGranted
    allPermissionsGranted = granted
    if !wasGranted && granted {
      onAllPermissionsGranted?()
      stopPeriodicCheck()
      ToastHUD.hideSticky()
      return
    }
    // 全权限态 → 缺失：吊销处理（B-4）
    if wasGranted && !granted {
      Logger.warning(
        "Permissions revoked (AX=\(isAccessibilityTrusted) Screen=\(isScreenRecordingGranted))",
        module: "Permissions"
      )
      onPermissionsRevoked?()
      startPeriodicCheck()
    }
  }
}
