import Carbon.HIToolbox
import Foundation

public enum HotkeyError: Error, CustomStringConvertible {
    case conflict(action: String, combo: HotkeyCombo)   // 已被其他应用/自身占用
    case systemFailure(OSStatus)

    public var description: String {
        switch self {
        case let .conflict(action, combo):
            return "热键冲突：\(action)（键码 \(combo.keyCode)，修饰 \(combo.modifiers)）已被占用"
        case let .systemFailure(status):
            return "热键注册失败：OSStatus \(status)"
        }
    }
}

/// Carbon RegisterEventHotKey 封装。
/// 设计要点（能耗铁律①）：纯事件回调，无任何轮询；注册即常驻监听，注销即完全释放。
/// 宿主通过 init(handlers:) 注入动作闭包；本类不持有 App 壳类型（铁律②）。
public final class HotkeyManager {

    private struct Registration {
        let action: HotkeyAction
        let combo: HotkeyCombo
        let ref: EventHotKeyRef?
    }

    private var registrations: [HotkeyAction: Registration] = [:]
    private var handlerInstalled = false
    private var eventHandlerRef: EventHandlerRef?
    /// 供 C 回调读取的当前实例（Carbon 回调无法携带泛型上下文，用 unmanaged 指针回传）
    private var callbackContext: UnsafeMutableRawPointer { Unmanaged.passUnretained(self).toOpaque() }
    private let queue = DispatchQueue(label: "com.feathersnap.hotkeys")

    public var onAction: ((HotkeyAction) -> Void)?

    public init() {}

    deinit { unregisterAll() }

    // MARK: - 注册 / 注销

    /// 注册单个动作；返回冲突或系统错误。已存在的同动作注册会被新组合替换。
    ///
    /// 失败必须**不破坏原有热键**（2026-09-09 P1-8）：原实现开头就 `unregister(action)`，
    /// 于是用户在设置页选到被占用的组合时会静默丢掉旧热键（面板仍显示旧组合，
    /// 因为 HotkeyStore 只在成功时写入、失败时也不 refresh）。现在改为
    /// 「先注册新的 → 成功后再注销旧的」；组合相同时直接幂等返回
    /// （Carbon 不允许同进程重复注册同一组合，必须先判断，否则会自己撞自己）。
    @discardableResult
    public func register(_ action: HotkeyAction, combo: HotkeyCombo? = nil) throws -> HotkeyCombo {
        let combo = combo ?? action.defaultCombo

        if let existing = registrations[action], existing.combo == combo {
            return combo   // 幂等：该动作已经是这个组合
        }

        var hotKeyRef: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: Self.signature, id: UInt32(action.idValue))
        let status = RegisterEventHotKey(
            combo.keyCode,
            combo.modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )

        guard status == noErr else {
            // -9878 errEventNotHandled 等通常意味着组合键被占用
            // 此时旧注册仍原样生效，用户不会丢功能
            if status == Int32(-9878) { throw HotkeyError.conflict(action: action.rawValue, combo: combo) }
            throw HotkeyError.systemFailure(status)
        }
        do {
            try installHandlerIfNeeded()
        } catch {
            // 事件处理器安装失败：回滚刚注册的热键，避免"已注册但无人分发"的僵尸态
            if let ref = hotKeyRef { UnregisterEventHotKey(ref) }
            throw error
        }

        // 新组合已生效，这时才注销旧注册
        if let old = registrations[action], let oldRef = old.ref {
            UnregisterEventHotKey(oldRef)
        }
        registrations[action] = Registration(action: action, combo: combo, ref: hotKeyRef)
        return combo
    }

    /// 批量注册默认表；返回失败清单（不中断其余注册）。
    @discardableResult
    public func registerDefaults() -> [(HotkeyAction, Error)] {
        var failures: [(HotkeyAction, Error)] = []
        for action in HotkeyAction.allCases {
            do { _ = try register(action) } catch { failures.append((action, error)) }
        }
        return failures
    }

    /// 自适应注册：默认组合被占用时依次尝试回退修饰键（⌥X → ⌃⌥X → ⇧⌥X → ⌃⇧⌥X）。
    /// 返回每个动作的最终生效组合；全部失败的动作不在返回值中。
    public struct EffectiveHotkey {
        public let action: HotkeyAction
        public let combo: HotkeyCombo
        public let usedFallback: Bool
    }

    @discardableResult
    public func registerDefaultsAdaptive() -> [EffectiveHotkey] {
        var effective: [EffectiveHotkey] = []
        for action in HotkeyAction.allCases {
            var lastError: Error?
            for (idx, combo) in action.fallbackCombos.enumerated() {
                do {
                    _ = try register(action, combo: combo)
                    effective.append(EffectiveHotkey(action: action, combo: combo, usedFallback: idx > 0))
                    lastError = nil
                    break
                } catch { lastError = error }
            }
            if let err = lastError {
                NSLog("⚠️ 热键全部候选均失败 \(action.rawValue): \(err)")
            }
        }
        return effective
    }

    public func unregister(_ action: HotkeyAction) {
        guard let reg = registrations.removeValue(forKey: action), let ref = reg.ref else { return }
        UnregisterEventHotKey(ref)
    }

    public func unregisterAll() {
        for (_, reg) in registrations { if let ref = reg.ref { UnregisterEventHotKey(ref) } }
        registrations.removeAll()
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
            eventHandlerRef = nil
            handlerInstalled = false
        }
    }

    public func registeredCombos() -> [HotkeyAction: HotkeyCombo] {
        registrations.mapValues(\.combo)
    }

    // MARK: - 事件分发

    private func installHandlerIfNeeded() throws {
        guard !handlerInstalled else { return }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            hotkeyEventCallback,
            1,
            &spec,
            selfPtr,
            &eventHandlerRef
        )
        guard status == noErr else { throw HotkeyError.systemFailure(status) }
        handlerInstalled = true
    }

    fileprivate func dispatch(id: UInt32) {
        guard let action = HotkeyAction.matchingID(id) else { return }
        // 回调线程即主 RunLoop 事件线程，直接同步派发
        onAction?(action)
    }

    /// 'fshp' — FeatherSnap。static 供 Carbon C 回调校验事件归属：
    /// 同进程存在多个 RegisterEventHotKey 使用方（如剪贴板模块），
    /// 每个 handler 都会收到所有热键事件，必须按签名过滤，否则互相误触发。
    static let signature: OSType = OSType(0x66736870)
}

/// 顶层 C 可调用回调（无捕获，满足 C 函数指针转换）
private func hotkeyEventCallback(
    _ callRef: EventHandlerCallRef?,
    _ eventRef: EventRef?,
    _ userData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let eventRef else { return OSStatus(eventNotHandledErr) }
    var hotKeyID = EventHotKeyID()
    let status = GetEventParameter(
        eventRef,
        EventParamName(kEventParamDirectObject),
        EventParamType(typeEventHotKeyID),
        nil,
        MemoryLayout<EventHotKeyID>.size,
        nil,
        &hotKeyID
    )
    guard status == noErr else { return status }
    // 签名不符 = 其他模块注册的热键，交还事件流（2026-08-24 跨模块串扰修复）
    guard hotKeyID.signature == HotkeyManager.signature else { return OSStatus(eventNotHandledErr) }
    guard let userData else { return OSStatus(eventNotHandledErr) }
    let manager = Unmanaged<HotkeyManager>.fromOpaque(userData).takeUnretainedValue()
    manager.dispatch(id: hotKeyID.id)
    return noErr
}

private extension HotkeyAction {
    var idValue: Int { HotkeyAction.allCases.firstIndex(of: self)! + 1 }
    static func matchingID(_ id: UInt32) -> HotkeyAction? {
        allCases.first(where: { $0.idValue == Int(id) })
    }
}
