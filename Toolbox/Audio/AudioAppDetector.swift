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

    func saveVolume(bundleId: String, volume: Float) {
        savedVolumes[bundleId] = volume
    }

    /// 获取指定 PID 的 AudioObjectID 列表（用于创建 Process Tap）
    func getAudioObjectIDs(for pid: pid_t) -> [AudioObjectID] {
        return pidToObjectIDs[pid] ?? []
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

        // 移除不再活跃的（不在 processInfos 中的）
        let removedPIDs = currentPIDs.subtracting(newPIDs)
        if !removedPIDs.isEmpty {
            audioApps.removeAll { removedPIDs.contains($0.id) }
        }

        // 添加新出现的
        let addedPIDs = newPIDs.subtracting(currentPIDs)
        for info in processInfos where addedPIDs.contains(info.pid) {
            let volume = savedVolumes[info.bundleID] ?? defaultVolume
            audioApps.append(AudioApp(
                id: info.pid,
                bundleId: info.bundleID,
                name: info.name,
                icon: info.icon,
                volume: volume
            ))
        }

        // 过滤规则：
        // 1. 有自定义音量（非100%）→ 显示
        // 2. 音量100% + 正在播放音频 → 显示
        // 3. 音量100% + 没有播放音频 → 不显示
        audioApps.removeAll { app in
            let isDefaultVolume = app.volume > 0.99
            let processInfo = processInfos.first(where: { $0.pid == app.id })
            let isRunning = processInfo?.isRunning ?? false
            // 只有音量非100%的保存记录才算"自定义音量"
            let hasCustomVolume = (savedVolumes[app.bundleId] ?? 1.0) < 0.99
            return isDefaultVolume && !isRunning && !hasCustomVolume
        }

        // 按名称排序
        if !removedPIDs.isEmpty || !addedPIDs.isEmpty || !audioApps.isEmpty {
            audioApps.sort { $0.name < $1.name }
        }
    }
}
