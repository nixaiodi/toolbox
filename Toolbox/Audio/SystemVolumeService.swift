// Copyright 2026 Toolbox. All rights reserved.
//
// SystemVolumeService.swift
// 系统音量控制服务
//
// 通过 CoreAudio C API 读写 macOS 默认输出设备的音量。
// - getVolume(): 读取当前系统音量 (0.0~1.0)
// - setVolume(_:): 设置系统音量
// - 使用 AudioObjectAddPropertyListener 事件驱动，替代轮询

import Foundation
import CoreAudio
import AudioToolbox

/// 系统音量控制服务
class SystemVolumeService: ObservableObject {

  // MARK: - Published Properties

  /// 系统音量 (0.0~1.0)
  @Published var volume: Float = 0.5 {
    didSet {
      // 仅在非主动设置时写入硬件（避免 setVolume 触发的循环）
      if !isSettingVolume {
        writeVolumeToHardware(volume)
      }
    }
  }

  // MARK: - Private Properties

  private var isSettingVolume = false
  private var currentDeviceID: AudioDeviceID = 0
  private var isListening = false

  // MARK: - Public Methods

  /// 读取当前系统输出设备音量
  func getVolume() -> Float {
    guard let deviceID = getDefaultOutputDeviceID() else { return 0.5 }

    var vol: Float32 = 0.5
    var size = UInt32(MemoryLayout<Float32>.size)
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioDevicePropertyVolumeScalar,
      mScope: kAudioDevicePropertyScopeOutput,
      mElement: kAudioObjectPropertyElementMain
    )

    let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &vol)
    if status != noErr {
      Logger.warning("Failed to read system volume: status=\(status)", module: "SystemVolume")
    }
    return vol
  }

  /// 设置系统输出设备音量
  /// - Parameter vol: 音量值 0.0~1.0
  func setVolume(_ vol: Float) {
    let clamped = max(0.0, min(1.0, vol))
    isSettingVolume = true
    volume = clamped
    writeVolumeToHardware(clamped)
    // 延迟重置标志，防止 didSet 循环
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
      self?.isSettingVolume = false
    }
  }

  /// 启动事件监听，替代轮询定时器
  func startListening() {
    guard !isListening else { return }

    // 初始读取当前音量
    let currentVol = getVolume()
    isSettingVolume = true
    volume = currentVol
    isSettingVolume = false

    // 注册属性监听器
    addListeners()
    isListening = true
    Logger.info("SystemVolumeService: event-driven listener started", module: "SystemVolume")
  }

  /// 停止监听
  func stopListening() {
    removeListeners()
    isListening = false
  }

  /// 兼容旧接口
  func startPolling() { startListening() }
  func stopPolling() { stopListening() }

  /// 合盖时：移除 Property Listener
  func suspend() {
    stopListening()
    Logger.info("SystemVolumeService suspended", module: "SystemVolume")
  }

  /// 开盖时：重新安装 Property Listener
  func resume() {
    startListening()
    Logger.info("SystemVolumeService resumed", module: "SystemVolume")
  }

  // MARK: - Deinit

  deinit {
    removeListeners()
  }

  // MARK: - Private Methods

  /// 获取默认输出设备 ID
  private func getDefaultOutputDeviceID() -> AudioDeviceID? {
    var deviceID: AudioDeviceID = 0
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyDefaultOutputDevice,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain
    )

    let status = AudioObjectGetPropertyData(
      AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID
    )
    if status != noErr || deviceID == 0 {
      Logger.warning("Failed to get default output device: status=\(status)", module: "SystemVolume")
      return nil
    }
    return deviceID
  }

  /// 将音量值写入硬件设备
  private func writeVolumeToHardware(_ vol: Float) {
    guard let deviceID = getDefaultOutputDeviceID() else { return }

    var volumeValue = Float32(vol)
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioDevicePropertyVolumeScalar,
      mScope: kAudioDevicePropertyScopeOutput,
      mElement: kAudioObjectPropertyElementMain
    )

    let status = AudioObjectSetPropertyData(
      deviceID, &address, 0, nil, UInt32(MemoryLayout<Float32>.size), &volumeValue
    )
    if status != noErr {
      Logger.warning("Failed to set system volume: status=\(status)", module: "SystemVolume")
    }
  }

  // MARK: - Property Listeners

  /// 注册音量变化 + 默认设备变化的监听器
  private func addListeners() {
    guard let deviceID = getDefaultOutputDeviceID() else { return }
    currentDeviceID = deviceID

    // 监听当前设备的音量变化
    var volumeAddress = AudioObjectPropertyAddress(
      mSelector: kAudioDevicePropertyVolumeScalar,
      mScope: kAudioDevicePropertyScopeOutput,
      mElement: kAudioObjectPropertyElementMain
    )

    let selfPtr = Unmanaged.passUnretained(self).toOpaque()

    AudioObjectAddPropertyListener(
      deviceID, &volumeAddress,
      SystemVolumeService.volumeChangedCallback, selfPtr
    )

    // 监听默认输出设备切换（如蓝牙/有线切换）
    var defaultDeviceAddress = AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyDefaultOutputDevice,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain
    )

    AudioObjectAddPropertyListener(
      AudioObjectID(kAudioObjectSystemObject), &defaultDeviceAddress,
      SystemVolumeService.defaultDeviceChangedCallback, selfPtr
    )

    Logger.debug("Audio property listeners added for device \(deviceID)", module: "SystemVolume")
  }

  /// 移除所有监听器
  private func removeListeners() {
    let selfPtr = Unmanaged.passUnretained(self).toOpaque()

    // 移除设备音量监听
    if currentDeviceID != 0 {
      var volumeAddress = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyVolumeScalar,
        mScope: kAudioDevicePropertyScopeOutput,
        mElement: kAudioObjectPropertyElementMain
      )
      AudioObjectRemovePropertyListener(
        currentDeviceID, &volumeAddress,
        SystemVolumeService.volumeChangedCallback, selfPtr
      )
    }

    // 移除默认设备切换监听
    var defaultDeviceAddress = AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyDefaultOutputDevice,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain
    )
    AudioObjectRemovePropertyListener(
      AudioObjectID(kAudioObjectSystemObject), &defaultDeviceAddress,
      SystemVolumeService.defaultDeviceChangedCallback, selfPtr
    )

    currentDeviceID = 0
    Logger.debug("Audio property listeners removed", module: "SystemVolume")
  }

  /// 音量变化回调（C 函数指针）
  private static let volumeChangedCallback: AudioObjectPropertyListenerProc = {
    (_, _, _, clientData) -> OSStatus in
    guard let clientData = clientData else { return noErr }
    let service = Unmanaged<SystemVolumeService>.fromOpaque(clientData).takeUnretainedValue()
    service.handleVolumeChanged()
    return noErr
  }

  /// 默认设备切换回调（C 函数指针）
  private static let defaultDeviceChangedCallback: AudioObjectPropertyListenerProc = {
    (_, _, _, clientData) -> OSStatus in
    guard let clientData = clientData else { return noErr }
    let service = Unmanaged<SystemVolumeService>.fromOpaque(clientData).takeUnretainedValue()
    service.handleDefaultDeviceChanged()
    return noErr
  }

  /// 处理音量变化事件
  private func handleVolumeChanged() {
    guard !isSettingVolume else { return }
    let hardwareVol = getVolume()
    // 仅在差异超过 0.01 时更新，避免浮点精度抖动
    if abs(hardwareVol - volume) > 0.01 {
      DispatchQueue.main.async { [weak self] in
        guard let self = self, !self.isSettingVolume else { return }
        self.isSettingVolume = true
        self.volume = hardwareVol
        self.isSettingVolume = false
      }
    }
  }

  /// 处理默认设备切换
  private func handleDefaultDeviceChanged() {
    Logger.info("Default output device changed, re-attaching listeners", module: "SystemVolume")
    // 移除旧设备监听，绑定新设备
    removeListeners()
    addListeners()
    // 同步新设备音量
    handleVolumeChanged()
  }
}
