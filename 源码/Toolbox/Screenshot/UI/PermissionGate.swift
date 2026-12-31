import AppKit
import CoreGraphics

/// 屏幕录制权限引导（better-shot/macshot 成熟模式）：
/// preflight 失败 → 图示引导窗 + 0.75s 临时轮询 Timer；
/// 授权达成立即 invalidate 并回调重试原操作 —— 这是全应用唯一合法的临时轮询（铁律①例外项，已注明归属会话）。
///
/// 生命周期约定（2026-09-09 P1-3）：引导窗是 `.closable` 的，用户点 × 必须
/// 等同于 teardown——否则 `onboardingWindow` 永不为 nil，`guard onboardingWindow == nil`
/// 会把此后所有引导请求静默吞掉（按热键毫无反馈），0.75s 轮询也会一直跑下去。
@MainActor
final class PermissionGate: NSObject {

    /// 用户放弃引导时的回调（2026-09-20 BUG-2e）。
    /// 宿主据此复位"会话已开始"状态——引导窗被 × 关掉时，原实现只会 teardown
    /// 引导窗自身，而 `SessionCoordinator.active` 已是 true 且唯一复位点是它的
    /// `teardown()`，于是会话永久僵尸化：之后再按截图热键只会弹「已有截图会话
    /// 进行中（Esc 取消当前会话）」，而 Esc 也无效，只能重启 App。
    var onAbandon: (@MainActor () -> Void)?

    private var pollTimer: Timer?
    private var onboardingWindow: NSWindow?
    /// 用户关闭引导窗的通知观察者（teardown 时一并注销）
    private var closeObserver: NSObjectProtocol?

    /// 返回当前是否已授权；未授权时弹引导窗并在授权后自动调用 onGranted。
    @discardableResult
    func ensure(onRetry: @escaping @MainActor () -> Void = {},
                onGranted: @escaping @MainActor () -> Void) -> Bool {
        if CGPreflightScreenCaptureAccess() {
            onGranted()
            return true
        }
        presentOnboarding(retry: onRetry, granted: onGranted)
        return false
    }

    private func presentOnboarding(retry: @escaping @MainActor () -> Void,
                                   granted: @escaping @MainActor () -> Void) {
        guard onboardingWindow == nil else { return }   // 引导窗已在展示中，仅等待授权

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 196),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        window.title = "工具箱需要屏幕录制权限（截图功能）"
        window.titlebarAppearsTransparent = true
        window.isOpaque = false
        window.backgroundColor = .clear
        window.center()

        let glassRoot = ToolboxGlassView(
            frame: NSRect(x: 0, y: 0, width: 420, height: 196),
            cornerRadius: 0,
            style: .regular,
            interactive: false
        )
        window.contentView = glassRoot
        let host = glassRoot.contentHost

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false

        let text = NSTextField(wrappingLabelWithString: """
        工具箱「截图」功能需要「屏幕录制」权限才能捕获屏幕内容。
        截图仅在本地处理，不会上传。

        1. 点击下方按钮打开系统设置
        2. 在列表中勾选「工具箱」（如未出现请点 + 手动添加）
        3. 授权后本窗口会自动继续
        """)
        text.font = .systemFont(ofSize: 13)
        text.textColor = ToolboxGlassTheme.labelPrimary
        stack.addArrangedSubview(text)

        let button = ToolboxGlassButton(
            title: "打开系统设置 · 屏幕录制",
            variant: .tinted(ToolboxGlassTheme.accentBlue),
            target: self,
            action: #selector(openSettings)
        )
        button.translatesAutoresizingMaskIntoConstraints = false
        button.heightAnchor.constraint(equalToConstant: 30).isActive = true
        stack.addArrangedSubview(button)

        host.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: host.topAnchor, constant: 34),
            stack.leadingAnchor.constraint(equalTo: host.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: host.trailingAnchor, constant: -20),
        ])

        window.level = .floating
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        onboardingWindow = window

        // 用户点 ×（或 ⌘W）关闭引导窗 = 放弃本次引导：必须 teardown，
        // 否则引用不清空 → 后续所有引导请求被 guard 吞掉、轮询永不停止。
        //
        // ⚠ 区分「用户关闭」与「程序化 teardown」（2026-09-20 BUG-2e）：
        // teardown() 总是**先摘观察者再 close()**，所以程序化收尾（授权达成、
        // 模块停用 cancelOnboarding）不会走到这里；能走到这里的只有用户操作。
        // 因此本闭包可以安全地兼作「用户放弃」信号，额外通知宿主复位会话状态。
        closeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let abandoned = self.onboardingWindow != nil   // 程序化路径已置 nil
                self.teardown()
                if abandoned { self.onAbandon?() }
            }
        }

        // —— 唯一合法的临时轮询：0.75s，tolerance 10%，授权即销毁 ——
        let timer = Timer.scheduledTimer(withTimeInterval: 0.75, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard CGPreflightScreenCaptureAccess() else { return }
                self?.teardown()
                retry()   // 重试链路最终会走到 onGranted，避免重复执行
            }
        }
        timer.tolerance = 0.075
        pollTimer = timer
    }

    @objc private func openSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    /// 模块停用时由宿主调用：收掉引导窗与轮询，断开授权回调链。
    /// 不这么做的话，用户在「关闭截图功能」之后补授权，旧回调仍会重试原操作
    /// （2026-09-09 P1-3 第三点）。
    func cancelOnboarding() {
        teardown()
    }

    /// 幂等收尾：先摘观察者再关窗，避免 close() 触发 willClose 递归回到这里。
    private func teardown() {
        pollTimer?.invalidate()
        pollTimer = nil
        if let observer = closeObserver {
            NotificationCenter.default.removeObserver(observer)
            closeObserver = nil
        }
        let window = onboardingWindow
        onboardingWindow = nil
        window?.close()
    }
}
