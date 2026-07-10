// Copyright 2026 Toolbox. All rights reserved.
//
// AudioVolumeService.swift
// 音量控制协调服务
//
// 统一管理系统总音量和逐应用音量。
// 协调 SystemVolumeService、AudioAppDetector 和 ProcessTapController。

import Foundation
import Combine
import AppKit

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
        
        // 设置回调：当程序停止播放音频时，保持 Process Tap 活跃
        // 由 AudioAppDetector 的超时机制管理（30分钟无活动后自动停止）
        appDetector.onAppRemoved = { [weak self] pid in
            // 不做任何操作，保持 Process Tap 活跃
        }
        
        // 设置回调：当检测到新程序且有保存音量时，自动创建 Process Tap
        appDetector.onAppDetected = { [weak self] pid, bundleId, volume in
            guard let self = self else { return }
            if #available(macOS 14.2, *) {
                if let tap = self._tapController as? ProcessTapController {
                    if !tap.hasTap(for: pid) {
                        let objectIDs = self.appDetector.getAudioObjectIDs(for: pid)
                        if !objectIDs.isEmpty {
                            let success = tap.startTap(for: pid, audioObjectIDs: objectIDs, volume: volume)
                            if success {
                                Logger.info("Auto-applied volume for \(bundleId) (PID \(pid)): \(String(format: "%.2f", volume))", module: "AudioVolume")
                            }
                        }
                    }
                }
            }
        }

        // 设置回调：当程序超时（30分钟无音频活动）时，停止 Process Tap
        appDetector.onAppTimeout = { [weak self] bundleId in
            guard let self = self else { return }
            if #available(macOS 14.2, *) {
                if let tap = self._tapController as? ProcessTapController {
                    // 找到对应的 PID 并停止 Tap
                    for app in self.appDetector.audioApps {
                        if app.bundleId == bundleId && tap.hasTap(for: app.id) {
                            tap.stopTap(for: app.id)
                            Logger.info("Stopped tap for \(bundleId) (30min timeout)", module: "AudioVolume")
                        }
                    }
                }
            }
        }
        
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
        systemVolume.startPolling()
        appDetector.startDetecting()
    }

    func stop() {
        systemVolume.stopPolling()
        appDetector.stopDetecting()
        if #available(macOS 14.2, *) {
            tapController?.stopAllTaps()
        }
    }
    
    /// 设置轮询间隔
    func setPollingInterval(_ interval: TimeInterval) {
        appDetector.setPollingInterval(interval)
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
            let name = appDetector.audioApps[index].name
            let icon = appDetector.audioApps[index].icon
            // 保存音量和应用信息
            appDetector.saveVolume(bundleId: bundleId, volume: volume)
            appDetector.saveAppInfo(bundleId: bundleId, name: name, icon: icon)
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
                        if let name = info["name"] as? String {
                            // 通过 bundleId 获取应用图标
                            let icon = NSWorkspace.shared.icon(forFile: NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId)?.path ?? "")
                            appDetector.saveAppInfo(bundleId: bundleId, name: name, icon: icon)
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
