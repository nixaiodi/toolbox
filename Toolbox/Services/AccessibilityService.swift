import ApplicationServices
import AppKit
import AVFoundation

class AccessibilityService: NSObject, ObservableObject {

  @Published var isAccessibilityTrusted: Bool = false
  @Published var isScreenRecordingGranted: Bool = false
  @Published var allPermissionsGranted: Bool = false

  var onAllPermissionsGranted: (() -> Void)?

  private var permissionCheckTimer: Timer?
  private let periodicCheckInterval: TimeInterval = 5.0
  private var hasPromptedScreenRecording = false
  private var isSleeping = false
  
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

  func checkAccessibilityPermission() -> Bool {
    let trusted = AXIsProcessTrusted()
    let previous = isAccessibilityTrusted
    DispatchQueue.main.async { [weak self] in
      self?.isAccessibilityTrusted = trusted
      if !previous && trusted { self?.updateAllGranted() }
    }
    return trusted
  }

  func checkScreenRecordingPermission() -> Bool {
    let granted: Bool
    if #available(macOS 10.15, *) {
      granted = CGPreflightScreenCaptureAccess()
    } else {
      granted = false
    }
    let previous = isScreenRecordingGranted
    DispatchQueue.main.async { [weak self] in
      self?.isScreenRecordingGranted = granted
      if granted && !previous { self?.updateAllGranted() }
      if !granted && previous { self?.allPermissionsGranted = false }
    }
    return granted
  }

  func requestAccessibilityPermission() {
    let options = [kAXTrustedCheckOptionPrompt.takeRetainedValue(): true] as CFDictionary
    let trusted = AXIsProcessTrustedWithOptions(options)
    DispatchQueue.main.async { [weak self] in
      self?.isAccessibilityTrusted = trusted
      if trusted { self?.updateAllGranted() }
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

  func checkAudioPermission() -> Bool {
    switch AVCaptureDevice.authorizationStatus(for: .audio) {
    case .authorized:
      return true
    default:
      return false
    }
  }

  func requestAudioPermission() {
    AVCaptureDevice.requestAccess(for: .audio) { granted in
      if !granted {
        Logger.warning("Audio capture permission denied", module: "Permission")
      }
    }
  }

  func startPeriodicCheck() {
    guard permissionCheckTimer == nil else { return }
    permissionCheckTimer = Timer.scheduledTimer(withTimeInterval: periodicCheckInterval, repeats: true) { [weak self] _ in
      guard !(self?.isSleeping ?? true) else { return }
      self?.performPeriodicCheck()
    }
  }

  func stopPeriodicCheck() {
    permissionCheckTimer?.invalidate()
    permissionCheckTimer = nil
  }

  private func performPeriodicCheck() {
    checkAccessibilityPermission()
    checkScreenRecordingPermission()
  }

  private func updateAllGranted() {
    let granted = isAccessibilityTrusted && isScreenRecordingGranted
    let wasGranted = allPermissionsGranted
    allPermissionsGranted = granted
    if !wasGranted && granted {
      onAllPermissionsGranted?()
      // 权限已全部授予，停止轮询以节省 CPU
      stopPeriodicCheck()
    }
  }
}
