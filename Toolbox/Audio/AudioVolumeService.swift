// Copyright 2026 Toolbox. All rights reserved.
//
// AudioVolumeService.swift
// 音量控制协调服务
//
// 统一管理系统总音量和逐应用音量。
// 协调 SystemVolumeService、AudioAppDetector 和 ProcessTapController。

import Foundation
import Combine

/// 音量控制协调服务
class AudioVolumeService: ObservableObject {

    // MARK: - Sub-services

    let systemVolume: SystemVolumeService
    let appDetector: AudioAppDetector
    /// ProcessTapController 实例（仅 macOS 14.2+ 创建，以 AnyObject? 存储避免部署目标冲突）
    private let _tapController: AnyObject?

    @available(macOS 14.2, *)
    var tapController: ProcessTapController? { _tapController as? ProcessTapController }

    // MARK: - Private Properties

    private var cancellables = Set<AnyCancellable>()
    private var deactivateWorkItem: DispatchWorkItem?
    private var appDetectionActive = false
    private let configDir: URL
    private let configFile: URL

    // MARK: - Initialization

    init() {
        self.systemVolume = SystemVolumeService()
        self.appDetector = AudioAppDetector()
        if #available(macOS 14.2, *) {
            self._tapController = ProcessTapController()
        } else {
            self._tapController = nil
        }

        let home = FileManager.default.homeDirectoryForCurrentUser
        self.configDir = home.appendingPathComponent(".missioncontrolpro", isDirectory: true)
        self.configFile = configDir.appendingPathComponent("volumes.json")

        setupBindings()
        loadConfig()

        // 子服务变化转发到自身
        systemVolume.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }.store(in: &cancellables)

        appDetector.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }.store(in: &cancellables)
    }

    // MARK: - Public Methods

    func start() {
        // 启动时不启动任何 CoreAudio 活动（含系统音量监听）。
        // 全部改为按需：打开面板时由 MenuBarController 的 NSPopoverDelegate 触发
        // activateAppDetection()，关闭面板后由 scheduleDeactivateAppDetection() 在宽限期内停止。
        // 这样"未打开面板"时进程完全不碰 CoreAudio，彻底规避菜单栏录制指示点常驻。
    }

    func stop() {
        deactivateWorkItem?.cancel()
        deactivateWorkItem = nil
        appDetectionActive = false
        systemVolume.stopPolling()
        appDetector.stopDetecting()
        if #available(macOS 14.2, *) {
            tapController?.stopAllTaps()
        }
    }

    // MARK: - On-demand App Audio Detection

    /// 用户打开音量面板时调用：按需启动应用音频检测（枚举进程 + 可能创建 Tap）。
    /// 未打开面板时完全不触碰 CoreAudio，避免菜单栏录音指示点常驻。
    func activateAppDetection() {
        deactivateWorkItem?.cancel()
        deactivateWorkItem = nil
        guard !appDetectionActive else { return }
        appDetectionActive = true
        systemVolume.startPolling()   // 按需启动系统音量监听（仅面板打开期间运行，关闭后停）
        appDetector.startDetecting()
        
        // 延迟恢复已保存的音量设置（等待应用检测完成）
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.restoreSavedVolumes()
        }
        
        Logger.info("App audio detection activated (on-demand)", module: "AudioVolume")
    }

    /// 用户关闭音量面板后延迟停止：30s 宽限期避免快速切换导致频繁启停。
    func scheduleDeactivateAppDetection(delay: TimeInterval = 30) {
        deactivateWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.deactivateAppDetection()
        }
        deactivateWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func deactivateAppDetection() {
        deactivateWorkItem = nil
        guard appDetectionActive else { return }
        appDetectionActive = false
        systemVolume.stopPolling()
        appDetector.stopDetecting()
        if #available(macOS 14.2, *), let tap = tapController {
            // 只停止音量为100%的Tap（无实际缩放效果），保持有自定义音量的Tap
            for app in appDetector.audioApps {
                if app.volume > 0.99, tap.hasTap(for: app.id) {
                    tap.stopTap(for: app.id)
                    Logger.info("Stopped tap for PID \(app.id) (volume=100%)", module: "AudioVolume")
                }
            }
        }
        Logger.info("App audio detection deactivated (on-demand)", module: "AudioVolume")
    }

    /// 设置系统总音量
    func setMasterVolume(_ volume: Float) {
        systemVolume.setVolume(volume)
        appDetector.defaultVolume = volume
        saveConfig()
    }

    /// 设置指定应用的音量（核心方法：创建/更新 Process Tap）
    func setAppVolume(pid: Int32, volume: Float) {
        // 更新本地数据
        if let index = appDetector.audioApps.firstIndex(where: { $0.id == pid }) {
            appDetector.audioApps[index].volume = volume
            let bundleId = appDetector.audioApps[index].bundleId
            appDetector.saveVolume(bundleId: bundleId, volume: volume)
        }

        // 确保有活跃的 Tap（仅 macOS 14.2+）
        if #available(macOS 14.2, *), let tap = tapController {
            if !tap.hasTap(for: pid) {
                let objectIDs = appDetector.getAudioObjectIDs(for: pid)
                if !objectIDs.isEmpty {
                    let success = tap.startTap(for: pid, audioObjectIDs: objectIDs, volume: volume)
                    if !success {
                        Logger.warning("Failed to start tap for PID \(pid)", module: "AudioVolume")
                    }
                }
            } else {
                tap.setVolume(for: pid, volume: volume)
            }
        }

        // 音量回到满档(≈1.0)时，Tap 已无实际缩放效果：销毁以释放 IOProc 与录音指示器
        if #available(macOS 14.2, *), let tap = tapController,
           volume > 0.99, tap.hasTap(for: pid) {
            tap.stopTap(for: pid)
        }

        saveConfig()
    }

    var masterVolume: Float { systemVolume.volume }
    var apps: [AudioApp] { appDetector.audioApps }

    func persistConfig() { saveConfig() }

    // MARK: - Private Methods

    private func setupBindings() {
        systemVolume.$volume
            .receive(on: DispatchQueue.main)
            .sink { [weak self] vol in
                self?.appDetector.defaultVolume = vol
            }
            .store(in: &cancellables)
    }
    
    /// 恢复已保存的音量设置（为所有已检测到且有保存音量的应用创建Tap）
    private func restoreSavedVolumes() {
        guard appDetectionActive else { return }
        
        for app in appDetector.audioApps {
            // 只为有自定义音量（非100%）的应用创建Tap
            if app.volume < 0.99 {
                if #available(macOS 14.2, *), let tap = tapController {
                    if !tap.hasTap(for: app.id) {
                        let objectIDs = appDetector.getAudioObjectIDs(for: app.id)
                        if !objectIDs.isEmpty {
                            let success = tap.startTap(for: app.id, audioObjectIDs: objectIDs, volume: app.volume)
                            if success {
                                Logger.info("Restored volume for \(app.name) (PID \(app.id)): \(String(format: "%.2f", app.volume))", module: "AudioVolume")
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Config Persistence

    private func loadConfig() {
        guard FileManager.default.fileExists(atPath: configFile.path) else { return }
        do {
            let data = try Data(contentsOf: configFile)
            if let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if let appVolumes = json["appVolumes"] as? [String: [String: Any]] {
                    for (bundleId, info) in appVolumes {
                        if let vol = info["volume"] as? Float {
                            appDetector.saveVolume(bundleId: bundleId, volume: vol)
                        }
                    }
                }
            }
        } catch {
            Logger.warning("Failed to load volume config: \(error)", module: "AudioVolume")
        }
    }

    private func saveConfig() {
        try? FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)

        var appVolumes: [String: [String: Any]] = [:]
        for app in appDetector.audioApps {
            appVolumes[app.bundleId] = [
                "name": app.name,
                "volume": app.volume,
                "pid": app.id
            ]
        }

        let config: [String: Any] = [
            "masterVolume": systemVolume.volume,
            "appVolumes": appVolumes
        ]

        do {
            let data = try JSONSerialization.data(withJSONObject: config, options: .prettyPrinted)
            try data.write(to: configFile, options: .atomic)
        } catch {
            Logger.warning("Failed to save volume config: \(error)", module: "AudioVolume")
        }
    }
}
