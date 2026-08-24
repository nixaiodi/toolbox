import Foundation

/// 热键组合（Carbon 键码 + Carbon 修饰键位掩码）
public struct HotkeyCombo: Equatable, Hashable, Sendable, Codable {
    public var keyCode: UInt32
    public var modifiers: UInt32

    /// ⌥ Option
    public static let option: UInt32 = 0x0800
    /// ⇧ Shift
    public static let shift: UInt32 = 0x0200
    /// ⌃ Control
    public static let control: UInt32 = 0x1000
    /// ⌘ Command
    public static let command: UInt32 = 0x0100

    public init(keyCode: UInt32, modifiers: UInt32) {
        self.keyCode = keyCode
        self.modifiers = modifiers
    }
}

/// 热键动作集合。后续里程碑在此扩展，不改动注册机制。
public enum HotkeyAction: String, Sendable, CaseIterable {
    case region         // ⌥A 区域截图
    case fullScreen     // ⌥F 全屏截图
    case lastRegion     // ⌥D 上次区域重截
    case pin            // ⌥T 贴图（截图会话中钉住当前选区；设置页可改，如 ⌘T）

    var defaultCombo: HotkeyCombo {
        switch self {
        case .region:     return HotkeyCombo(keyCode: 0x00, modifiers: HotkeyCombo.option) // A
        case .fullScreen: return HotkeyCombo(keyCode: 0x03, modifiers: HotkeyCombo.option) // F
        case .lastRegion: return HotkeyCombo(keyCode: 0x02, modifiers: HotkeyCombo.option) // D
        case .pin:        return HotkeyCombo(keyCode: 0x11, modifiers: HotkeyCombo.option) // T
        }
    }

    /// 冲突时的回退候选（依次尝试；键码不变只换修饰键）
    public var fallbackCombos: [HotkeyCombo] {
        let k = defaultCombo.keyCode
        return [
            defaultCombo,
            HotkeyCombo(keyCode: k, modifiers: HotkeyCombo.control | HotkeyCombo.option),
            HotkeyCombo(keyCode: k, modifiers: HotkeyCombo.shift | HotkeyCombo.option),
            HotkeyCombo(keyCode: k, modifiers: HotkeyCombo.control | HotkeyCombo.shift | HotkeyCombo.option),
        ]
    }

    /// 设置界面显示名
    public var displayName: String {
        switch self {
        case .region: return "区域截图"
        case .fullScreen: return "全屏截图"
        case .lastRegion: return "上次区域"
        case .pin: return "贴图"
        }
    }

    /// 菜单栏显示用字母
    public var displayLetter: String {
        switch self {
        case .region: return "A"
        case .fullScreen: return "F"
        case .lastRegion: return "D"
        case .pin: return "T"
        }
    }
}

public extension HotkeyCombo {
    /// 菜单栏显示串，如 "⌥A"、"⌃⌥A"
    var displayString: String {
        var s = ""
        if modifiers & HotkeyCombo.control != 0 { s += "⌃" }
        if modifiers & HotkeyCombo.option != 0 { s += "⌥" }
        if modifiers & HotkeyCombo.shift != 0 { s += "⇧" }
        if modifiers & HotkeyCombo.command != 0 { s += "⌘" }
        return s
    }
}
