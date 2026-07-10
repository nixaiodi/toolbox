// Copyright 2026 Toolbox. All rights reserved.
//
// AudioAppDetector.swift
// 音频应用检测器（基于 CoreAudio Process Tap API）
//
// 通过 AudioProcessMonitor 获取正在产生音频的应用列表，
// 并将其转换为 AudioApp 模型供 UI 使用。

import AppKit
import CoreAudio

/// 音频应用检测器
class AudioAppDetector: ObservableObject {

    // MARK: - Published Properties

    @Published var audioApps: [AudioApp] = []

    // MARK: - Properties

    private let monitor = AudioProcessMonitor()
    /// 默认音量
    var defaultVolume: Float = 0.5
    /// 已记录的应用音量
    private var savedVolumes: [String: Float] = [:]
    /// 用户调整过音量的应用信息（用于在没有播放音频时也能显示）
    private var savedAppInfo: [String: (name: String, icon: NSImage?)] = [:]
    /// PID -> AudioObjectIDs 映射（供 ProcessTapController 使用）
    var pidToObjectIDs: [pid_t: [AudioObjectID]] = [:]
    /// bundleId -> 最后一次检测到播放音频的时间
    private var lastAudioTime: [String: Date] = [:]
    /// 当程序超时（30分钟无音频活动）时的回调（用于停止 Process Tap）
    var onAppTimeout: ((String) -> Void)?
    /// 当程序停止播放音频时的回调（用于停止 Process Tap）
    var onAppRemoved: ((pid_t) -> Void)?
    /// 当检测到新程序且有保存音量时的回调（用于自动创建 Process Tap）
    var onAppDetected: ((pid_t, String, Float) -> Void)?

    // MARK: - Public API

    func startDetecting() {
        monitor.start { [weak self] processInfos in
            DispatchQueue.main.async {
                self?.handleProcessUpdate(processInfos)
            }
        }
    }

    func stopDetecting() {
        monitor.stop()
    }
    
    /// 设置轮询间隔
    func setPollingInterval(_ interval: TimeInterval) {
        monitor.setPollingInterval(interval)
    }

    func saveVolume(bundleId: String, volume: Float) {
        savedVolumes[bundleId] = volume
    }
    
    /// 保存应用信息（用于在没有播放音频时也能显示）
    func saveAppInfo(bundleId: String, name: String, icon: NSImage?) {
        savedAppInfo[bundleId] = (name: name, icon: icon)
    }

    /// 获取指定 PID 的 AudioObjectID 列表（用于创建 Process Tap）
    func getAudioObjectIDs(for pid: pid_t) -> [AudioObjectID] {
        return pidToObjectIDs[pid] ?? []
    }
    
    /// 获取当前正在播放音频的 PID 集合
    var activeAudioPIDs: Set<pid_t> {
        return Set(audioApps.map { $0.id })
    }

    // MARK: - Private

    private func handleProcessUpdate(_ processInfos: [AudioProcessInfo]) {
        // 更新 PID -> ObjectIDs 映射
        var newMapping: [pid_t: [AudioObjectID]] = [:]
        for info in processInfos {
            newMapping[info.pid] = info.audioObjectIDs
        }
        pidToObjectIDs = newMapping
        
        // 保存正在播放音频的程序信息（包括图标）
        let now = Date()
        for info in processInfos {
            savedAppInfo[info.bundleID] = (name: info.name, icon: info.icon)
            lastAudioTime[info.bundleID] = now
        }

        // 检查超时：超过30分钟没有音频活动的程序，停止 Process Tap
        let timeout: TimeInterval = 30 * 60 // 30分钟
        var timedOutBundleIds: [String] = []
        for (bundleId, lastTime) in lastAudioTime {
            if now.timeIntervalSince(lastTime) > timeout {
                // 检查是否还有自定义音量
                if let volume = savedVolumes[bundleId], volume < 0.99 {
                    timedOutBundleIds.append(bundleId)
                }
            }
        }
        for bundleId in timedOutBundleIds {
            onAppTimeout?(bundleId)
            lastAudioTime.removeValue(forKey: bundleId)
        }
        
        // 构建新的 AudioApp 列表
        var newApps: [AudioApp] = []
        
        // 1. 添加正在播放音频的程序（使用最新的图标）
        let playingBundleIds = Set(processInfos.map { $0.bundleID })
        for info in processInfos {
            let savedVolume = savedVolumes[info.bundleID]
            let volume = savedVolume ?? defaultVolume
            newApps.append(AudioApp(
                id: info.pid,
                bundleId: info.bundleID,
                name: info.name,
                icon: info.icon,
                volume: volume
            ))
            
            // 如果有自定义音量，自动创建 Process Tap
            if let saved = savedVolume, saved < 0.99 {
                let currentPIDs = Set(audioApps.map { $0.id })
                if !currentPIDs.contains(info.pid) {
                    onAppDetected?(info.pid, info.bundleID, volume)
                }
            }
        }
        
        // 2. 保留用户调整过音量但当前没有播放音频的程序（30分钟内）
        for (bundleId, savedVolume) in savedVolumes {
            guard savedVolume < 0.99 else { continue }
            if playingBundleIds.contains(bundleId) { continue }
            if newApps.contains(where: { $0.bundleId == bundleId }) { continue }
            
            // 检查是否超时
            if let lastTime = lastAudioTime[bundleId], now.timeIntervalSince(lastTime) > timeout {
                continue // 已超时，不显示
            }
            
            if let appInfo = savedAppInfo[bundleId] {
                if let existingApp = audioApps.first(where: { $0.bundleId == bundleId }) {
                    var updatedApp = existingApp
                    if let icon = appInfo.icon {
                        updatedApp = AudioApp(
                            id: existingApp.id,
                            bundleId: existingApp.bundleId,
                            name: existingApp.name,
                            icon: icon,
                            volume: existingApp.volume
                        )
                    }
                    newApps.append(updatedApp)
                } else {
                    let fakePID = -Int32(bundleId.hashValue & 0x7FFFFFFF)
                    newApps.append(AudioApp(
                        id: fakePID,
                        bundleId: bundleId,
                        name: appInfo.name,
                        icon: appInfo.icon,
                        volume: savedVolume
                    ))
                }
            }
        }
        
        audioApps = newApps.sorted { $0.name < $1.name }
    }
}
