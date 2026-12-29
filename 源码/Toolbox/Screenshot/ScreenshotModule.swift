// Copyright 2026 Toolbox. All rights reserved.
//
// ScreenshotModule.swift
// 工具箱 截图模块（F3）组合根
//
// 轻截图（FeatherSnap）并入工具箱的集成引导层：
// - 原独立 App 的 AppDelegate 启动逻辑收拢于此（热键注册、权限门、历史清理、设置窗激活）
// - 不再自建菜单栏图标与 NSApp 生命周期：入口由 MenuBarController 右键菜单 /
//   Popover「截图」标签页提供；生命周期随宿主 AppDelegate（启停/暂停）
// - Kit 层（CaptureKit/HotkeyKit/AnnotateKit）零改动直接迁移，
//   仅剥离跨模块 import（同单模块编译）；设置保持 fs.* 键原位；
//   历史库自 F4-4 起由宿主注入统一数据目录 <root>/ScreenshotHistory（首次启动自动迁移）

import AppKit
import Combine

/// 截图模块门面：宿主只需认识这一层
@MainActor
final class ScreenshotModule {

    /// 模块单例引用（同 AppDelegate.sharedEdgeDock 模式）：菜单栏/Popover 入口经此访问。
    /// stop 后置空——入口自动退化为不可用，无需逐处判空接线。
    /// nonisolated：宿主（MenuBarController 等非严格并发类型）需在任意上下文读取；
    /// 写入只发生在 start/stop（主线程生命周期回调），运行时安全性由调用约定保证。
    nonisolated(unsafe) static private(set) weak var active: ScreenshotModule?

    // MARK: - 内部组件（原 FeatherSnapApp.AppDelegate 持有物）

    private let hotkeys = HotkeyManager()
    private lazy var coordinator = SessionCoordinator()
    private let pins = PinController()
    private let permission = PermissionGate()

    private var started = false
    private var cancellables = Set<AnyCancellable>()
    private var sleepObserver: NSObjectProtocol?
    /// 宿主设置服务（bind 时注入；「暂停功能」语义与其他模块一致）
    private weak var settings: SettingsService?

    private static let retentionDomain = "screenshot"

    /// 热键注册结果（供设置页展示生效组合与回退提示）
    private(set) var fallbackHotkeys: [HotkeyManager.EffectiveHotkey] = []

    // MARK: - 生命周期

    /// 启动模块：接线 + 注册热键。重复调用安全。
    func start() {
        guard !started else { return }
        started = true
        Self.active = self

        coordinator.onPermissionRequest = { [weak self] onGranted in
            self?.requestScreenPermissionThen(onGranted)
        }
        coordinator.onFeedback = { message in
            ToastHUD.show(message, duration: 2.2)
        }
        coordinator.onStartRecording = { [weak self] globalRect, screen, displayID, scale in
            guard let settings = self?.settings else { return }
            ScreenRecordingCoordinator.startRegionDirectly(
                globalRect: globalRect,
                screen: screen,
                displayID: displayID,
                scaleFactor: scale,
                settings: settings
            )
        }
        coordinator.pinController = pins
        // BUG-2e（2026-09-20）：用户在权限引导窗点 × 放弃时，必须结束这次
        // "已开始"的会话——否则 coordinator.isActive 永真，截图热键被
        // 「已有截图会话进行中」永久拒绝（Esc 也无效），只能重启 App 恢复。
        permission.onAbandon = { [weak self] in
            guard let self else { return }
            if coordinator.isActive { coordinator.teardown() }
            Logger.info("屏幕录制权限引导被用户关闭，已复位截图会话状态", module: "Screenshot")
        }
        pins.coordinator = coordinator
        // F-4：截图历史归档功能已整删（无查看入口、后台默默写盘，用户裁定不再保留）
        SessionCoordinator.onDidSaveToFolder = { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.started, self.settings?.isPaused != true else { return }
                RetentionCleanupCoordinator.shared.triggerIfNeeded(domain: Self.retentionDomain)
            }
        }
        syncRetentionCleanupRegistration(runImmediately: true)

        hotkeys.onAction = { [weak self] action in
            MainActor.assumeIsolated {
                self?.handle(action)
            }
        }

        fallbackHotkeys = hotkeys.registerWithOverrides()
        for hk in fallbackHotkeys where hk.usedFallback {
            NSLog("⚠️ 截图默认热键被占用，已回退: \(hk.action.rawValue) → \(hk.combo.displayFull)")
        }
        Logger.info("截图模块已启动（\(fallbackHotkeys.count) 个热键就绪）", module: "Screenshot")
        if sleepObserver == nil {
            sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.coordinator.isActive else { return }
                    self.coordinator.teardown()
                    Logger.info("系统即将休眠，已自动收尾进行中的截图会话", module: "Screenshot")
                }
            }
        }
    }

    /// 停用模块：注销全部热键并结束进行中的会话（贴图保留——用户可能还要看）。
    func stop() {
        guard started else { return }
        started = false
        Self.active = nil
        SessionCoordinator.onDidSaveToFolder = nil
        RetentionCleanupCoordinator.shared.unregister(domain: Self.retentionDomain)
        if let observer = sleepObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            sleepObserver = nil
        }
        hotkeys.unregisterAll()
        if coordinator.isActive {
            coordinator.teardown()
        }
        // 权限引导链必须一起断开：否则停用后用户补授权，0.75s 轮询仍会
        // 重试原操作（全屏路径没有 active 检查，会真的截图并写剪贴板）。
        permission.cancelOnboarding()
        Logger.info("截图模块已停用", module: "Screenshot")
    }

    /// 订阅设置开关：enableScreenshot 关→stop / 开→start
    func bind(settings: SettingsService) {
        self.settings = settings
        settings.$enableScreenshot
            .dropFirst()
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] enabled in
                enabled ? self?.start() : self?.stop()
            }
            .store(in: &cancellables)

        settings.$isPaused
            .dropFirst()
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.syncRetentionCleanupRegistration(runImmediately: true)
            }
            .store(in: &cancellables)

        settings.$screenshotRetentionDays
            .dropFirst()
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] period in
                guard let self, self.started, self.settings?.isPaused != true else { return }
                RetentionCleanupCoordinator.shared.updatePeriod(
                    domain: Self.retentionDomain,
                    period: period,
                    forceRun: true
                )
            }
            .store(in: &cancellables)
    }

    private func syncRetentionCleanupRegistration(runImmediately: Bool) {
        guard started, let settings, !settings.isPaused else {
            RetentionCleanupCoordinator.shared.unregister(domain: Self.retentionDomain)
            return
        }
        RetentionCleanupCoordinator.shared.register(
            domain: Self.retentionDomain,
            period: settings.screenshotRetentionDays,
            runImmediatelyIfActive: runImmediately
        ) { period in
            Self.pruneExpiredScreenshots(period: period)
        }
    }

    private static func pruneExpiredScreenshots(period: RetentionCleanupPeriod) {
        RetentionCleanupCoordinator.pruneFiles(
            in: SaveFolder.url,
            allowedExtensions: ["png"],
            period: period
        ) { deletedCount in
            if deletedCount > 0 {
                Logger.info("截图定时清理：已移除 \(deletedCount) 张过期截图（策略：\(period.displayName)）", module: "Screenshot")
            }
        }
    }

    // MARK: - 动作入口（菜单栏 / Popover 调用）

    func handle(_ action: HotkeyAction) {
        // 与其他模块一致：录制热键、全局「暂停功能」或清理模式锁键盘时不触发截图
        guard !HotkeyRecordingHelper.isRecording,
              settings?.isPaused != true,
              settings?.isCleaningModeActive != true else { return }
        // 单行低频日志（同 [FSBAR] 先例）：验证签名过滤后路由正确性的现场证据
        Logger.info("截图动作触发: \(action.rawValue)", module: "Screenshot")
        switch action {
        case .region:     coordinator.start()
        case .pin:        coordinator.pinActiveSelection()
        }
    }

    /// 菜单栏右键菜单入口（target-action 需 @objc；动作时点统一走 handle 的暂停检查）
    @objc func captureRegion()     { handle(.region) }

    // MARK: - 热键设置（面板「截图」页行内录制调用）

    /// 应用新组合：注册 + 持久化 + HUD 反馈。失败（被占用等）返回 false，原组合保持。
    @discardableResult
    func applyCombo(_ action: HotkeyAction, combo: HotkeyCombo) -> Bool {
        // 禁止将两个截图动作绑定到同一个组合键，也禁止与剪贴板/系统保留键撞车
        for other in HotkeyAction.allCases where other != action {
            if effectiveCombos[other] == combo {
                ToastHUD.show("❌ 该组合已被「\(other.displayName)」占用", duration: 2.2)
                return false
            }
        }
        if settings?.enableClipboard == true && HotkeyRecordingHelper.currentClipboardCombo(settings: settings) == combo {
            ToastHUD.show("❌ 该组合已被剪贴板热键占用", duration: 2.2)
            return false
        }
        if let reserved = HotkeyRecordingHelper.conflictsWithSystemOrModuleReserved(combo) {
            ToastHUD.show("❌ \(reserved)", duration: 2.2)
            return false
        }
        do {
            let final = try hotkeys.register(action, combo: combo)
            HotkeyStore.save(final, for: action)
            ToastHUD.show("✓ \(action.displayName)已设为 \(final.displayFull)", duration: 2.2)
            Logger.info("热键已更新: \(action.rawValue) → \(final.displayFull)", module: "Screenshot")
            return true
        } catch {
            ToastHUD.show("❌ 该组合已被占用，换一个试试", duration: 2.2)
            Logger.warning("热键设置失败: \(action.rawValue) \(combo.displayFull)", module: "Screenshot")
            return false
        }
    }

    /// 恢复所有热键为默认组合并清除自定义覆盖
    func resetCombosToDefaults() {
        for action in HotkeyAction.allCases {
            HotkeyStore.remove(action)
        }
        fallbackHotkeys = hotkeys.registerWithOverrides()
        ToastHUD.show("✓ 已恢复默认截图快捷键", duration: 2.2)
        Logger.info("截图快捷键已重置为默认组合", module: "Screenshot")
    }

    func openSaveFolder() {
        SaveFolder.reveal()
    }

    /// 当前生效热键表（Popover 展示用）：实际已注册生效的组合优先于持久化覆盖，
    /// 确保启动冲突回退时面板如实显示当前生效组合。
    var effectiveCombos: [HotkeyAction: HotkeyCombo] {
        var combos = HotkeyStore.loadAll()
        for (a, c) in hotkeys.registeredCombos() { combos[a] = c }
        return combos
    }

    // MARK: - 权限引导流（原 AppDelegate.requestScreenPermissionThen 原样迁移）

    /// 权限引导流：preflight 失败 → 引导窗 + 0.75s 临时轮询（唯一合法的临时轮询，授权达成立即销毁）
    private func requestScreenPermissionThen(_ onGranted: @escaping @MainActor () -> Void) {
        _ = permission.ensure {
            self.requestScreenPermissionThen(onGranted)
        } onGranted: {
            onGranted()
        }
    }
}
