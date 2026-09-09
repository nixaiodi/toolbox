// Copyright 2026 Toolbox. All rights reserved.
//
// ScreenshotModule.swift
// 工具箱 截图模块（F3）组合根
//
// 轻截图（FeatherSnap）并入工具箱的集成引导层：
// - 原独立 App 的 AppDelegate 启动逻辑收拢于此（热键注册、权限门、历史清理、设置窗激活）
// - 不再自建菜单栏图标与 NSApp 生命周期：入口由 MenuBarController 右键菜单 /
//   Popover「截图」标签页提供；生命周期随宿主 AppDelegate（启停/暂停）
// - Kit 层（CaptureKit/HotkeyKit/AnnotateKit/HistoryKit）零改动直接迁移，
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
    /// 宿主设置服务（bind 时注入；「暂停功能」语义与其他模块一致）
    private weak var settings: SettingsService?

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
        coordinator.pinController = pins
        HistoryStore.migrateLegacyIfNeeded()   // F4-4：并入前旧库一次性迁入统一数据目录（幂等，无定时器）
        HistoryStore.prune()   // 启动时事件驱动清理旧记录（无定时器）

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
    }

    /// 停用模块：注销全部热键并结束进行中的会话（贴图保留——用户可能还要看）。
    func stop() {
        guard started else { return }
        started = false
        Self.active = nil
        hotkeys.unregisterAll()
        if coordinator.isActive {
            coordinator.teardown()
        }
        // 权限引导链必须一起断开：否则停用后用户补授权，0.75s 轮询仍会
        // 重试原操作（全屏路径没有 active 检查，会真的截图并写剪贴板）。
        permission.cancelOnboarding()
        Logger.info("截图模块已停用", module: "Screenshot")
    }

    /// 订阅设置开关：enableScreenshot 关→stop / 开→start（与剪贴板模块同一模式）
    func bind(settings: SettingsService) {
        self.settings = settings
        // F4-4：历史库目录注入统一数据目录，存储位置设置变更时即时跟随
        HistoryStore.relocate(to: ToolboxStorage.screenshotHistoryDirectory)
        settings.$toolboxStorageRoot
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                HistoryStore.relocate(to: ToolboxStorage.screenshotHistoryDirectory)
            }
            .store(in: &cancellables)
        settings.$enableScreenshot
            .dropFirst()
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] enabled in
                enabled ? self?.start() : self?.stop()
            }
            .store(in: &cancellables)
    }

    // MARK: - 动作入口（菜单栏 / Popover 调用）

    func handle(_ action: HotkeyAction) {
        // 与其他模块一致：全局「暂停功能」时热键不动作
        guard settings?.isPaused != true else { return }
        // 单行低频日志（同 [FSBAR] 先例）：验证签名过滤后路由正确性的现场证据
        Logger.info("截图动作触发: \(action.rawValue)", module: "Screenshot")
        switch action {
        case .region:     coordinator.start(mode: .region)
        case .fullScreen: coordinator.start(mode: .fullScreen)
        case .lastRegion: coordinator.start(mode: .lastRegion)
        case .pin:        coordinator.pinActiveSelection()
        }
    }

    /// 菜单栏右键菜单入口（target-action 需 @objc；动作时点统一走 handle 的暂停检查）
    @objc func captureRegion()     { handle(.region) }
    @objc func captureFullScreen() { handle(.fullScreen) }
    @objc func captureLastRegion() { handle(.lastRegion) }

    // MARK: - 热键设置（面板「截图」页行内录制调用）

    /// 应用新组合：注册 + 持久化 + HUD 反馈。失败（被占用等）返回 false，原组合保持。
    @discardableResult
    func applyCombo(_ action: HotkeyAction, combo: HotkeyCombo) -> Bool {
        do {
            let final = try hotkeys.register(action, combo: combo)
            HotkeyStore.save(final, for: action)
            HUD.show("✓ \(action.displayName)已设为 \(final.displayFull)", duration: 2.2)
            Logger.info("热键已更新: \(action.rawValue) → \(final.displayFull)", module: "Screenshot")
            return true
        } catch {
            HUD.show("❌ 该组合已被占用，换一个试试", duration: 2.2)
            Logger.warning("热键设置失败: \(action.rawValue) \(combo.displayFull)", module: "Screenshot")
            return false
        }
    }

    func openSaveFolder() {
        SaveFolder.reveal()
    }

    /// 当前生效热键表（Popover 展示用）：持久化覆盖优先于启动注册表
    var effectiveCombos: [HotkeyAction: HotkeyCombo] {
        var combos = hotkeys.registeredCombos()
        for (a, c) in HotkeyStore.loadAll() { combos[a] = c }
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
