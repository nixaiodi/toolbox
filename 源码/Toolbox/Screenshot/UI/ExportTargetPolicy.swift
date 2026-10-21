import Foundation

/// 截图导出目标解析（纯逻辑，可单测；F4-14）。
///
/// 背景（2026-10-21 用户报修「UU远程窗口全屏时截图，粘贴出来还是上一张，重截也失败」）：
/// 会话开始时 `SessionCoordinator.activeView` 被固定成「热键按下瞬间鼠标所在那块屏」的
/// 覆盖层视图，之后不再跟随交互更新。多屏下用户按完热键把鼠标移到另一块屏框选时，
/// 导出仍在读起始那块屏的视图——它没有 `confirmedRect` → `exportSnapshot()` 返回 nil
/// → 导出静默失败，剪贴板原封不动留着上一张。全屏远程窗口铺满副屏时最容易踩中。
///
/// 因此导出目标必须按「谁确认了选区」来选，而不是按会话起始鼠标位置。
enum ExportTargetPolicy {

    /// 候选视图判定输入（数组顺序 = 会话内屏序，纯值、可测）
    struct Candidate: Equatable {
        /// 是否已确认选区（confirmedRect != nil）
        var hasSelection: Bool
        /// 该视图所在窗口是否 key（用户此刻正在操作的那块屏）
        var isKeyWindow: Bool
        /// 是否为最近一次确认选区的视图
        var isLastConfirmed: Bool
    }

    /// 选导出目标视图下标；没有任何候选持有有效选区时返回 nil（上层据此保留失败日志）。
    ///
    /// 优先级：显式来源（工具栏/视图回调传入，且确有选区）→ 最近确认选区的视图 →
    /// key 窗口且已有选区 → 任意已有选区的视图。
    /// ⚠ 显式来源没有选区时必须继续往下找：那正是「工具栏所在屏 ≠ 选区所在屏」的故障态。
    static func pick(preferred: Int?, candidates: [Candidate]) -> Int? {
        func usable(_ i: Int) -> Bool {
            candidates.indices.contains(i) && candidates[i].hasSelection
        }
        if let preferred, usable(preferred) { return preferred }
        if let i = candidates.firstIndex(where: { $0.hasSelection && $0.isLastConfirmed }) { return i }
        if let i = candidates.firstIndex(where: { $0.hasSelection && $0.isKeyWindow }) { return i }
        if let i = candidates.firstIndex(where: { $0.hasSelection }) { return i }
        return nil
    }
}
