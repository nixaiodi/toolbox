import Foundation
import CoreGraphics

/// 纯逻辑：Mission Control 缩略图 → 「应关闭哪个 AX 窗口」的判定策略。
///
/// 为什么单独抽出来：`WindowActionExecutor.closeWindow` 依赖 AX / CGWindowServer
/// 运行时，命令行进程无辅助功能权限，无法端到端测试；而判定逻辑本身是纯数学的。
/// 抽成纯函数后即可由 `build.sh` 门禁离线回归（含 30 条真机失败样本 + 构造用例）。
///
/// 设计原则（2026-09-29 MDI-1b）：**关错窗 = 丢数据，远重于关不掉**。
/// 凡「身份不可靠 / 真歧义 / 真窗可能被过滤」的情形一律 `.refuse`，宁可吞键。
enum WindowCloseMatchPolicy {

    struct Candidate {
        /// 调用方索引（用于回查 AX 元素）
        let id: Int
        let title: String
        let width: CGFloat
        let height: CGFloat

        var aspect: CGFloat { width / max(height, 1) }

        /// 剔除 Finder 桌面背景层等超大「非窗」块
        var isReasonableSize: Bool { width < 3000 && height < 2000 }

        func deviation(from thumbAspect: CGFloat) -> CGFloat { abs(aspect - thumbAspect) }
    }

    enum Decision: Equatable {
        /// 关闭 id 对应的窗口；tier 用于日志判读
        case close(id: Int, tier: String, deviation: CGFloat)
        /// 拒绝关闭
        case refuse(reason: String)
    }

    /// L1 紧容差：缩略图等比缩放 ⇒ 命中者宽高比应与缩略图近似相等
    static let tightTolerance: CGFloat = 0.05
    /// L3 硬上限：形状差到一定程度就不再猜（关错窗 > 关不掉）
    static let l3Ceiling: CGFloat = 0.35
    /// L2 并列判定：相对差（避免绝对差偏袒宽扁窗）
    static let tieRelativeTolerance: CGFloat = 0.005
    /// L3 与次优的最小可见差距
    static let minLead: CGFloat = 0.02

    static func decide(candidates: [Candidate],
                       thumbAspect: CGFloat,
                       windowName: String?) -> Decision {
        guard !candidates.isEmpty else { return .refuse(reason: "no AX candidates") }

        let allSorted = candidates.sorted {
            $0.deviation(from: thumbAspect) < $1.deviation(from: thumbAspect)
        }
        let pool = candidates.contains(where: { $0.isReasonableSize })
            ? candidates.filter { $0.isReasonableSize }
            : candidates
        let sorted = pool.sorted {
            $0.deviation(from: thumbAspect) < $1.deviation(from: thumbAspect)
        }

        // P0-2：若「最接近缩略图的那个窗」是被尺寸过滤器踢掉的，说明真窗很可能就是它，
        // 池内最优只是次优 → 拒绝（否则会在「高置信」的 L1 上关错窗且日志无异常）。
        if pool.count != candidates.count,
           let globalBest = allSorted.first,
           let poolBest = sorted.first,
           globalBest.deviation(from: thumbAspect) + 0.05 < poolBest.deviation(from: thumbAspect) {
            return .refuse(reason: "closest window (aspect=\(fmt(globalBest.aspect)), Δ=\(fmt(globalBest.deviation(from: thumbAspect)))) excluded by reasonable-size filter; pool best Δ=\(fmt(poolBest.deviation(from: thumbAspect)))")
        }

        guard let best = sorted.first else { return .refuse(reason: "empty pool") }

        // ---- L1：紧容差唯一命中 ----
        let tight = sorted.filter { $0.deviation(from: thumbAspect) <= tightTolerance }
        if tight.count == 1 {
            return .close(id: tight[0].id, tier: "L1", deviation: tight[0].deviation(from: thumbAspect))
        }

        // ---- L2：紧容差多命中 ----
        if tight.count > 1 {
            let top = tight[0].deviation(from: thumbAspect)
            let tied = tight.filter {
                ($0.deviation(from: thumbAspect) - top) / max($0.aspect, 0.01) < tieRelativeTolerance
            }
            if tied.count > 1 {
                // 真并列：只有「唯一的标题命中」才能破平（MC 期 windowName 常为空）
                if let name = windowName, !name.isEmpty {
                    let named = tied.filter { $0.title == name }
                    if named.count == 1 {
                        return .close(id: named[0].id, tier: "L2-title", deviation: named[0].deviation(from: thumbAspect))
                    }
                    if named.count > 1 {
                        return .refuse(reason: "\(named.count) tied candidates share title '\(name)' — cannot disambiguate")
                    }
                }
                return .refuse(reason: "ambiguous: \(tied.count) candidates tied within tolerance, no usable title (windowName=\(windowName.map { "'\($0)'" } ?? "nil"))")
            }
            // 领先者明显更近 → 安全
            return .close(id: sorted[0].id, tier: "L2", deviation: sorted[0].deviation(from: thumbAspect))
        }

        // ---- L3：无紧容差命中 → 最近者，但必须够近且领先 ----
        guard best.deviation(from: thumbAspect) <= l3Ceiling else {
            return .refuse(reason: "nearest candidate too dissimilar (Δ=\(fmt(best.deviation(from: thumbAspect))) > \(l3Ceiling))")
        }
        if sorted.count > 1, sorted[1].deviation(from: thumbAspect) - best.deviation(from: thumbAspect) < minLead {
            return .refuse(reason: "ambiguous: best Δ=\(fmt(best.deviation(from: thumbAspect))) vs next Δ=\(fmt(sorted[1].deviation(from: thumbAspect))) (< \(minLead) apart)")
        }
        return .close(id: best.id, tier: "L3", deviation: best.deviation(from: thumbAspect))
    }

    /// 缩略图宽高比是否可信。DockAXInspector.displayBounds 在无有效框时会兜底返回
    /// 鼠标处 32×32 小盒（aspect=1.0），此时 aspect 语义失效，不应参与匹配。
    static func isThumbAspectTrustworthy(bounds: CGRect) -> Bool {
        return !(abs(bounds.size.width - 32) < 0.5 && abs(bounds.size.height - 32) < 0.5)
            && bounds.size.width > 8 && bounds.size.height > 8
    }

    private static func fmt(_ v: CGFloat) -> String { String(format: "%.4f", v) }
}
