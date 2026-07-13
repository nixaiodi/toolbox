// Copyright 2026 Toolbox. All rights reserved.
//
// AudioProcessMonitor.swift
// 基于 CoreAudio Process Object API 的音频进程检测器
//
// 使用 kAudioHardwarePropertyProcessObjectList 枚举所有音频进程，
// 使用 kAudioProcessPropertyPID 获取 PID，
// 通过 responsibility_get_pid_responsible_for_pid 将 helper 进程映射到主应用。

import Foundation
import CoreAudio
import AppKit
import CoreGraphics

/// 音频进程信息
struct AudioProcessInfo {
    let pid: pid_t
    let audioObjectIDs: [AudioObjectID]
    let bundleID: String
    let name: String
    let icon: NSImage?
}

/// 音频进程检测器
class AudioProcessMonitor: NSObject {

    // MARK: - Types

    typealias ProcessChangeHandler = ([AudioProcessInfo]) -> Void
    typealias ResponsibilityFunc = @convention(c) (pid_t) -> pid_t

    // MARK: - Properties

    private var onChange: ProcessChangeHandler?
    private var propertyListenerInstalled = false
    private var refreshTask: Task<Void, Never>?
    private var lastPIDs: Set<pid_t> = []
    /// 当前轮询间隔（秒）
    private var currentInterval: TimeInterval = 30
    /// 是否处于睡眠状态
    private var isSleeping = false

    // MARK: - Caches (减少重复系统调用)

    /// CGWindowListCopyWindowInfo 缓存（1s 有效期内复用）
    private var cachedWindowPIDs: Set<pid_t> = []
    private var cachedWindowPIDs_TIME: Date = .distantPast
    private let windowPIDCacheDuration: TimeInterval = 1.0

    /// PID → 父应用 PID 缓存（每次 refresh 清空，防止 PID 复用导致映射错误）
    private var resolvedParentCache: [pid_t: pid_t?] = [:]
    
    /// 系统守护进程/服务 的 bundle ID 前缀或完整 ID（排除）
    private let excludedPatterns: Set<String> = [
        "com.apple.controlcenter",
        "com.apple.loginwindow",
        "com.apple.corespeech",
        "com.apple.cloudpaird",
        "com.apple.mediaremoted",
        "com.apple.telephonyutilities",
        "com.apple.mediaanalysisd",
        "com.apple.cmio.continuitycaptureagent",
        "com.apple.universalaccessd",
        "com.apple.audiomxd",
        "com.apple.accessibility.heard",
        "com.apple.avconferenced",
        "com.apple.powerchime",
        "com.apple.quicklook.quicklookuiservice",
        "systemsoundserverd",
    ]

    deinit {
      removePropertyListener()
      removeSleepObservers()
      refreshTask?.cancel()
      refreshTask = nil
    }

    /// 启动监控（事件驱动，不主动轮询）
    func start(handler: @escaping ProcessChangeHandler) {
        self.onChange = handler
        installPropertyListener()
        installSleepObservers()
        refreshProcesses()
        Logger.info("AudioProcessMonitor started (event-driven)", module: "AudioMonitor")
    }
    
    /// 设置轮询间隔
    /// - Parameter interval: 轮询间隔（秒）。<=0 表示停止轮询（依赖 Property Listener），>0 表示启动轮询
    func setPollingInterval(_ interval: TimeInterval) {
        currentInterval = interval
        refreshTask?.cancel()
        refreshTask = nil

        if interval > 0 {
            // 面板打开：启动轮询以保持 UI 刷新
            startPolling()
        } else {
            // 面板关闭：停止轮询，完全依赖 Property Listener
            Logger.info("Polling stopped (event-driven only)", module: "AudioMonitor")
        }
        Logger.info("Polling interval set to \(interval)s", module: "AudioMonitor")
    }

    /// 启动轮询任务
    /// 面板关闭时 interval <= 0 表示停止轮询（依赖 Property Listener）
    /// 面板打开时 interval > 0 表示启动轮询以保持 UI 刷新
    private func startPolling() {
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(self?.currentInterval ?? 1) * 1_000_000_000)
                guard !(self?.isSleeping ?? true) else { continue }
                self?.refreshProcesses()
            }
        }
    }

    /// 停止监控
    func stop() {
        refreshTask?.cancel()
        refreshTask = nil
        removePropertyListener()
        removeSleepObservers()
    }

    // MARK: - Sleep/Wake Observers

    private func installSleepObservers() {
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(self, selector: #selector(systemWillSleep), name: NSWorkspace.willSleepNotification, object: nil)
        center.addObserver(self, selector: #selector(systemDidWake), name: NSWorkspace.didWakeNotification, object: nil)
    }

    private func removeSleepObservers() {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    @objc private func systemWillSleep() {
        isSleeping = true
        suspend()
        Logger.info("System going to sleep, AudioProcessMonitor suspended", module: "AudioMonitor")
    }

    @objc private func systemDidWake() {
        isSleeping = false
        resume()
        // 唤醒后立即刷新一次
        refreshProcesses()
        Logger.info("System woke up, AudioProcessMonitor resumed", module: "AudioMonitor")
    }

    /// 合盖时：移除 Property Listener + 停止轮询
    func suspend() {
        refreshTask?.cancel()
        refreshTask = nil
        removePropertyListener()
        Logger.info("AudioProcessMonitor suspended", module: "AudioMonitor")
    }

    /// 开盖时：重新安装 Property Listener（轮询由面板打开时触发）
    func resume() {
        installPropertyListener()
        Logger.info("AudioProcessMonitor resumed", module: "AudioMonitor")
    }

    // MARK: - CoreAudio Property Listener

    private func installPropertyListener() {
        guard !propertyListenerInstalled else { return }

        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            DispatchQueue.main
        ) { [weak self] _, _ in
            self?.refreshProcesses()
        }

        if status == noErr {
            propertyListenerInstalled = true
        } else {
            Logger.warning("Property Listener 安装失败 (status=\(status))，回退到30s轮询", module: "AudioMonitor")
            propertyListenerInstalled = false
            // 回退：启动低频轮询作为兜底
            currentInterval = 30
            startPolling()
        }
    }

    private func removePropertyListener() {
        guard propertyListenerInstalled else { return }

        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        AudioObjectRemovePropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            DispatchQueue.main,
            { [weak self] _, _ in self?.refreshProcesses() }
        )
        propertyListenerInstalled = false
    }

    // MARK: - Process Enumeration

    /// 刷新音频进程列表
    func refreshProcesses() {
        resolvedParentCache.removeAll()  // 防止 PID 复用导致映射错误
        let processInfos = enumerateAudioProcesses()
        let currentPIDs = Set(processInfos.map { $0.pid })
        if currentPIDs != lastPIDs {
            lastPIDs = currentPIDs
            if !processInfos.isEmpty {
                let names = processInfos.map { "\($0.name)(\($0.pid))" }.joined(separator: ", ")
                Logger.info("Audio processes changed: \(processInfos.count) [\(names)]", module: "AudioMonitor")
            } else {
                Logger.info("No audio processes", module: "AudioMonitor")
            }
        }
        onChange?(processInfos)
    }

    /// 枚举当前所有音频进程
    private func enumerateAudioProcesses() -> [AudioProcessInfo] {
        // 1. 获取 ProcessObjectList
        var size: UInt32 = 0
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        var status = AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size
        )
        guard status == noErr, size > 0 else { return [] }

        let count = Int(size) / MemoryLayout<AudioObjectID>.size
        var objectIDs = [AudioObjectID](repeating: 0, count: count)
        status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &objectIDs
        )
        guard status == noErr else {
            Logger.warning("ProcessObjectList: GetPropertyData failed (\(status))", module: "AudioMonitor")
            return []
        }

        // 2. 按 PID 分组（同一应用可能有多个 AudioObjectID，如 Safari + WebKit helpers）
        var pidToObjectIDs: [pid_t: [AudioObjectID]] = [:]
        var pidToBundleID: [pid_t: String] = [:]

        let selfPid = ProcessInfo.processInfo.processIdentifier

        for objID in objectIDs {
            guard let pid = getProcessPID(objID) else { continue }
            guard pid != selfPid else { continue }

            // 检查进程是否真正在运行音频流（不只是注册了对象）
            guard isProcessRunningAudio(objID) else { continue }

            let bundleID = getProcessBundleID(objID) ?? ""

            // 排除系统守护进程
            if isExcluded(bundleID: bundleID, pid: pid) {
                Logger.info("排除系统进程: bundleID=\(bundleID), pid=\(pid)", module: "AudioMonitor")
                continue
            }

            // 解析 helper 进程到主应用
            let resolvedPid = resolveToParentPID(pid) ?? pid
            let resolvedBundleID = pidToBundleID[resolvedPid]
                ?? NSRunningApplication(processIdentifier: resolvedPid)?.bundleIdentifier
                ?? bundleID

            pidToObjectIDs[resolvedPid, default: []].append(objID)
            if pidToBundleID[resolvedPid] == nil {
                pidToBundleID[resolvedPid] = resolvedBundleID
            }
        }

        // 3. 构建基础列表：必须是正在运行的 .regular 应用
        let runningApps = NSWorkspace.shared.runningApplications
        var pidToApp: [pid_t: NSRunningApplication] = [:]
        for app in runningApps {
            if pidToApp[app.processIdentifier] == nil {
                pidToApp[app.processIdentifier] = app
            }
        }

        // 获取当前有可见窗口的应用 PID（用于过滤后台空闲应用）
        let pidsWithWindows = getOnScreenWindowPIDs()

        // 每个 PID 的原始信息
        struct RawEntry {
            let pid: pid_t
            let audioObjIDs: [AudioObjectID]
            let app: NSRunningApplication
            let bundleID: String
            let name: String
        }

        var rawEntries: [RawEntry] = []

        for (pid, audioObjIDs) in pidToObjectIDs {
            guard let app = pidToApp[pid] else {
                Logger.info("PID \(pid) 无对应 NSRunningApplication，跳过", module: "AudioMonitor")
                continue
            }
            guard app.activationPolicy == .regular else { continue }

            let bundleID = app.bundleIdentifier ?? pidToBundleID[pid] ?? "unknown_\(pid)"
            let name = app.localizedName ?? "未知应用"

            rawEntries.append(RawEntry(
                pid: pid,
                audioObjIDs: audioObjIDs,
                app: app,
                bundleID: bundleID,
                name: name
            ))
        }

        // 4. 按 bundleID 去重（同一应用可能有多个音频进程，如企业微信主进程+辅助进程）
        var bundleIDToEntries: [String: [RawEntry]] = [:]
        for entry in rawEntries {
            bundleIDToEntries[entry.bundleID, default: []].append(entry)
        }

        var result: [AudioProcessInfo] = []

        for (bundleID, entries) in bundleIDToEntries {
            // 选择主进程：优先选有可见窗口的，其次选 audioObjectIDs 最多的
            let best = entries.max { a, b in
                let aHasWindow = pidsWithWindows.contains(a.pid)
                let bHasWindow = pidsWithWindows.contains(b.pid)
                if aHasWindow != bHasWindow { return !aHasWindow }  // 有窗口的优先
                return a.audioObjIDs.count < b.audioObjIDs.count    // objectIDs 多的优先
            }!

            // 合并所有进程的 AudioObjectIDs
            let allObjIDs = entries.flatMap { $0.audioObjIDs }

            // 过滤：只显示有可见窗口的应用（排除仅注册音频但未使用的应用）
            // 例外：如果应用当前是活跃应用（前台），也显示
            let hasWindow = pidsWithWindows.contains(best.pid)
            let isActive = best.app.isActive
            if !hasWindow && !isActive {
                Logger.info("应用 \(best.name)(\(best.pid)) 无可见窗口且非活跃，过滤", module: "AudioMonitor")
                continue
            }

            result.append(AudioProcessInfo(
                pid: best.pid,
                audioObjectIDs: allObjIDs,
                bundleID: bundleID,
                name: best.name,
                icon: best.app.icon
            ))
        }

        return result.sorted { $0.name < $1.name }
    }

    // MARK: - CoreAudio Helpers

    /// 获取进程的 PID
    private func getProcessPID(_ objectID: AudioObjectID) -> pid_t? {
        var pid: pid_t = 0
        var size = UInt32(MemoryLayout<pid_t>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyPID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(objectID, &addr, 0, nil, &size, &pid)
        return status == noErr ? pid : nil
    }

    /// 获取进程的 Bundle ID
    private func getProcessBundleID(_ objectID: AudioObjectID) -> String? {
        var cfStr: CFString?
        var size = UInt32(MemoryLayout<CFString?>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyBundleID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(objectID, &addr, 0, nil, &size, &cfStr)
        guard status == noErr, let s = cfStr else { return nil }
        return s as String
    }
    
    /// 检查进程是否真正在运行音频流
    private func isProcessRunningAudio(_ objectID: AudioObjectID) -> Bool {
        var isRunning: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyIsRunning,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(objectID, &addr, 0, nil, &size, &isRunning)
        return status == noErr && isRunning != 0
    }

    // MARK: - Process Resolution

    /// 解析 helper 进程到其父应用 PID（带缓存）
    /// 使用 Apple 私有 API responsibility_get_pid_responsible_for_pid
    private func resolveToParentPID(_ pid: pid_t) -> pid_t? {
        // 检查缓存
        if let cached = resolvedParentCache[pid] {
            return cached
        }

        var result: pid_t?

        // 尝试 Apple 私有 API（缓存函数指针，避免重复 dlsym）
        let fn = Self.responsibilityFn
        if let fn = fn {
            let parentPid = fn(pid)
            if parentPid > 0 && parentPid != pid {
                // 确认父进程是一个 .app
                if let app = NSRunningApplication(processIdentifier: parentPid),
                   app.bundleURL?.pathExtension == "app" {
                    result = parentPid
                }
            }
        }

        // Fallback: 通过 sysctl 遍历进程树
        if result == nil {
            result = resolveViaSysctl(pid)
        }

        resolvedParentCache[pid] = result
        return result
    }

    /// 缓存的 responsibility_get_pid_responsible_for_pid 函数指针
    private static var responsibilityFn: ResponsibilityFunc? = {
        let sym = dlsym(dlopen(nil, RTLD_NOW), "responsibility_get_pid_responsible_for_pid")
        guard let sym = sym else { return nil }
        return unsafeBitCast(sym, to: ResponsibilityFunc.self)
    }()

    /// 通过 sysctl 遍历进程树找到 .app 父进程
    private func resolveViaSysctl(_ pid: pid_t) -> pid_t? {
        var currentPid = pid
        var visited = Set<pid_t>()
        visited.insert(currentPid)

        for _ in 0..<10 { // 最多向上 10 层
            var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, currentPid]
            var info = kinfo_proc()
            var size = MemoryLayout<kinfo_proc>.size

            guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return nil }

            let ppid = info.kp_eproc.e_ppid
            guard ppid > 0, !visited.contains(ppid) else { return nil }
            visited.insert(ppid)

            if let app = NSRunningApplication(processIdentifier: ppid),
               app.bundleURL?.pathExtension == "app" {
                return ppid
            }

            currentPid = ppid
        }

        return nil
    }

    // MARK: - Filtering

    /// 获取当前有可见屏幕窗口的应用 PID 集合（带 1s 缓存）
    /// CGWindowListCopyWindowInfo 是 macOS 最重的系统 API 之一，必须缓存
    private func getOnScreenWindowPIDs() -> Set<pid_t> {
        let now = Date()
        if now.timeIntervalSince(cachedWindowPIDs_TIME) < windowPIDCacheDuration {
            return cachedWindowPIDs
        }

        guard let windowList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return cachedWindowPIDs // 返回上次缓存
        }

        var pids = Set<pid_t>()
        for window in windowList {
            if let ownerPID = window[kCGWindowOwnerPID as String] as? pid_t {
                pids.insert(ownerPID)
            }
        }
        cachedWindowPIDs = pids
        cachedWindowPIDs_TIME = now
        return pids
    }

    /// 判断是否为排除的系统进程
    private func isExcluded(bundleID: String, pid: pid_t) -> Bool {
        let lower = bundleID.lowercased()
        return excludedPatterns.contains(lower) ||
               lower.hasPrefix("com.apple.") && isAppleSystemService(lower)
    }

    /// 判断 Apple 系统服务（保守策略：排除已知系统服务，保留 Safari 等用户应用）
    private func isAppleSystemService(_ bundleID: String) -> Bool {
        let allowed = [
            "com.apple.safari",
            "com.apple.music",
            "com.apple.podcasts",
            "com.apple.tvmusic",
            "com.apple.facetime",
            "com.apple.messages",
            "com.apple.zoomwindow",
        ]
        // 也允许 WebKit 和 Safari 子进程（Safari 的音频由 WebKit WebContent 产生）
        let allowedPrefixes = [
            "com.apple.webkit.",
            "com.apple.safari.",
        ]
        if allowed.contains(bundleID) { return false }
        for prefix in allowedPrefixes {
            if bundleID.hasPrefix(prefix) { return false }
        }
        return true
    }
}
