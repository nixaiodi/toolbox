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

    /// 完整可读文案：修饰键 + **实际键名**（如 "⌥F1"）。
    /// ⚠ 设置页/菜单一律用本属性展示——此前误用 displayString+动作固定字母，
    /// 导致改键为非字母键后仍显示旧默认（2026-08-24 李工实测踩坑）。
    var displayFull: String {
        displayString + HotkeyKeyName.name(keyCode)
    }
}

public extension HotkeyCombo {
    /// 允许「无修饰键单键」注册的键码白名单：F1–F12（2026-09-03 李工需求：单键 F1 触发截图）。
    /// 仅放行功能键区——字母/数字等单键若注册为全局热键会劫持系统打字
    /// （任何输入框按该键都触发截图且字符无法输入），不予支持。
    static let singleKeyAllowedKeyCodes: Set<UInt32> = [
        122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111   // F1…F12
    ]

    /// 无修饰键且键码在白名单内（F1–F12 可单键注册）
    var isAllowedSingleKey: Bool {
        modifiers == 0 && Self.singleKeyAllowedKeyCodes.contains(keyCode)
    }
}

/// 键码 → 可读键名（含 F 键区）。仅展示用，注册链不受影响。
public enum HotkeyKeyName {
    public static func name(_ keyCode: UInt32) -> String {
        names[Int(keyCode)] ?? "Key(\(keyCode))"
    }

    public static let names: [Int: String] = [
        0: "A", 1: "S", 2: "D", 3: "F", 4: "H", 5: "G", 6: "Z", 7: "X",
        8: "C", 9: "V", 11: "B", 12: "Q", 13: "W", 14: "E", 15: "R",
        16: "Y", 17: "T", 31: "O", 32: "U", 34: "I", 35: "P", 37: "L",
        38: "J", 40: "K", 45: "N", 46: "M",
        18: "1", 19: "2", 20: "3", 21: "4", 23: "5", 22: "6", 26: "7", 28: "8", 25: "9", 29: "0",
        27: "-", 24: "=", 33: "[", 30: "]", 41: ";", 39: "'", 43: ",", 44: "/", 47: ".",
        49: "空格", 36: "↩", 51: "⌫", 53: "Esc", 48: "Tab",
        123: "←", 124: "→", 125: "↓", 126: "↑", 115: "Home", 119: "End",
        116: "PgUp", 121: "PgDn",
        // F 键区（李工 2026-08-24 实测设置 ⌥F1 场景）
        122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6",
        98: "F7", 100: "F8", 101: "F9", 109: "F10", 103: "F11", 111: "F12",
    ]
}
