import AppKit
import CoreGraphics

/// 屏幕录制权限引导（better-shot/macshot 成熟模式）：
/// preflight 失败 → 图示引导窗 + 0.75s 临时轮询 Timer；
/// 授权达成立即 invalidate 并回调重试原操作 —— 这是全应用唯一合法的临时轮询（铁律①例外项，已注明归属会话）。
@MainActor
final class PermissionGate: NSObject {

    private var pollTimer: Timer?
    private var onboardingWindow: NSWindow?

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
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 190),
            styleMask: [.titled, .closable],
            backing: .buffered, defer: false
        )
        window.title = "工具箱需要屏幕录制权限（截图功能）"
        window.center()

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
        stack.addArrangedSubview(text)

        let button = NSButton(title: "打开系统设置 · 屏幕录制", target: self, action: #selector(openSettings))
        button.bezelStyle = .rounded
        stack.addArrangedSubview(button)

        window.contentView?.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: window.contentView!.topAnchor, constant: 18),
            stack.leadingAnchor.constraint(equalTo: window.contentView!.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: window.contentView!.trailingAnchor, constant: -20),
        ])

        window.level = .floating
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        onboardingWindow = window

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

    private func teardown() {
        pollTimer?.invalidate()
        pollTimer = nil
        onboardingWindow?.close()
        onboardingWindow = nil
    }
}
