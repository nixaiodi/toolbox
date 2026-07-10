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
    /// PID -> AudioObjectIDs 映射（供 ProcessTapController 使用）
    var pidToObjectIDs: [pid_t: [AudioObjectID]] = [:]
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

        // 构建新的 AudioApp 列表
        let currentPIDs = Set(audioApps.map { $0.id })
        let newPIDs = Set(processInfos.map { $0.pid })

        // 移除不再活跃的
        let removedPIDs = currentPIDs.subtracting(newPIDs)
        if !removedPIDs.isEmpty {
            audioApps.removeAll { removedPIDs.contains($0.id) }
            // 通知停止对应的 Process Tap
            for pid in removedPIDs {
                onAppRemoved?(pid)
            }
        }

        // 添加新出现的
        let addedPIDs = newPIDs.subtracting(currentPIDs)
        for info in processInfos where addedPIDs.contains(info.pid) {
            // 只添加有自定义音量的程序（音量不是100%）
            let volume = savedVolumes[info.bundleID] ?? defaultVolume
            if volume < 0.99 {
                audioApps.append(AudioApp(
                    id: info.pid,
                    bundleId: info.bundleID,
                    name: info.name,
                    icon: info.icon,
                    volume: volume
                ))
                // 自动应用保存的音量设置（创建 Process Tap）
                onAppDetected?(info.pid, info.bundleID, volume)
            }
        }

        // 按名称排序
        if !removedPIDs.isEmpty || !addedPIDs.isEmpty {
            audioApps.sort { $0.name < $1.name }
        }
    }
}
