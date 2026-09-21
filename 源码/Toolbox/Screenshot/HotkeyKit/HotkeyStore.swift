import Foundation

/// 用户自定义热键的持久化（M3 设置界面）。
/// 存储：UserDefaults["fs.hotkeys.v1"] = {actionRaw: {keyCode, modifiers}}
/// 启动注册链：优先生效用户覆盖，冲突时仍走回退链。
public enum HotkeyStore {

    struct StoredCombo: Codable {
        var keyCode: UInt32
        var modifiers: UInt32
    }

    static let key = "fs.hotkeys.v1"

    /// 读取全部覆盖（无则空表）。
    public static func loadAll() -> [HotkeyAction: HotkeyCombo] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let raw = try? JSONDecoder().decode([String: StoredCombo].self, from: data)
        else { return [:] }
        var out: [HotkeyAction: HotkeyCombo] = [:]
        for (k, v) in raw {
            if let action = HotkeyAction(rawValue: k) {
                out[action] = HotkeyCombo(keyCode: v.keyCode, modifiers: v.modifiers)
            }
        }
        return out
    }

    /// 写入/更新某个动作的自定义组合。
    public static func save(_ combo: HotkeyCombo, for action: HotkeyAction) {
        var raw = decodeRaw()
        raw[action.rawValue] = StoredCombo(keyCode: combo.keyCode, modifiers: combo.modifiers)
        encodeRaw(raw)
    }

    /// 清除某动作的覆盖（恢复默认候选链）。
    public static func remove(_ action: HotkeyAction) {
        var raw = decodeRaw()
        raw.removeValue(forKey: action.rawValue)
        encodeRaw(raw)
    }

    // MARK: - 私有

    private static func decodeRaw() -> [String: StoredCombo] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let raw = try? JSONDecoder().decode([String: StoredCombo].self, from: data)
        else { return [:] }
        return raw
    }

    private static func encodeRaw(_ raw: [String: StoredCombo]) {
        if let data = try? JSONEncoder().encode(raw) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}

public extension HotkeyManager {

    /// 自适应注册：优先使用用户自定义组合，其次默认，再走回退修饰键链。
    @discardableResult
    func registerWithOverrides() -> [EffectiveHotkey] {
        let overrides = HotkeyStore.loadAll()
        var effective: [EffectiveHotkey] = []
        for action in HotkeyAction.allCases {
            var candidates: [HotkeyCombo] = []
            if let custom = overrides[action] { candidates.append(custom) }
            candidates.append(contentsOf: action.fallbackCombos)

            var lastError: Error?
            for (idx, combo) in candidates.enumerated() where !candidates[..<idx].contains(combo) {
                do {
                    _ = try register(action, combo: combo)
                    effective.append(EffectiveHotkey(action: action, combo: combo,
                                                     usedFallback: idx > 0))
                    lastError = nil
                    break
                } catch { lastError = error }
            }
            if lastError != nil {
                NSLog("⚠️ 热键全部候选均失败: \(action.rawValue)")
            }
        }
        return effective
    }
}
