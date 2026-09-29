// Copyright 2026 Toolbox. All rights reserved.
//
// WindowCloseMatchPolicyTests.swift
// MDI-1b 关窗判定回归资产：Mission Control 缩略图 → 「应关闭哪个 AX 窗口」。
//
// 为什么必须门禁化：⌘W 的判定逻辑是纯数学的，但**关错窗 = 丢数据**，而真机
// 端到端测试需要辅助功能权限（命令行进程没有）。故把判定抽成纯函数后离线回归。
//
// 两类用例：
//  A. 真机样本（2026-09-29 debug.log 中改前全部 `close aborted` 的宽高比组合）：
//     修复后必须全部给出 close，否则等于没修好「⌘W 被吞」。
//  B. 对抗用例：真歧义 / 真窗被尺寸过滤 / 形状完全不像 / 32×32 兜底框 →
//     必须全部 refuse（宁可吞键，不可关错窗）。

import Foundation

@main
struct WindowCloseMatchPolicyTests {
  static var failures = 0

  static func expect(_ cond: Bool, _ desc: String) {
    if cond { print("  ✓ \(desc)") } else { print("  ✗ FAIL: \(desc)"); failures += 1 }
  }

  // 便捷：由 aspect 列表造候选（宽固定 1000，高 = 1000/aspect）
  static func cands(_ aspects: [CGFloat]) -> [WindowCloseMatchPolicy.Candidate] {
    aspects.enumerated().map { i, a in
      WindowCloseMatchPolicy.Candidate(id: i, title: "", width: 1000, height: 1000 / max(a, 0.001))
    }
  }
  static func cands(_ specs: [(CGFloat, String)]) -> [WindowCloseMatchPolicy.Candidate] {
    specs.enumerated().map { i, s in
      WindowCloseMatchPolicy.Candidate(id: i, title: s.1, width: 1000, height: 1000 / max(s.0, 0.001))
    }
  }
  static func isClose(_ d: WindowCloseMatchPolicy.Decision) -> Bool {
    if case .close = d { return true }
    return false
  }

  static func main() {
    print("=== A. 真机样本：改前全部 abort，修复后必须全部 close ===")
    // 逐条来自 ~/Library/Logs/Toolbox/debug.log 的 `close aborted — ambiguous aspect
    // candidates …, thumb=…` 行（2026-09-29，企业微信 PID 83253）。
    let realSamples: [([CGFloat], CGFloat)] = [
      ([1.460, 2.200], 2.200),
      ([1.460, 2.754, 2.200], 2.200),
      ([1.460, 2.754, 2.200], 2.754),
      ([2.754, 1.460, 2.200], 2.754),
    ]
    var closeCount = 0
    for (aspects, thumb) in realSamples {
      let d = WindowCloseMatchPolicy.decide(candidates: cands(aspects), thumbAspect: thumb, windowName: nil)
      print("  aspects=\(aspects) thumb=\(thumb) -> \(d)")
      if isClose(d) { closeCount += 1 }
      // 命中者必须是宽高比精确等于 thumb 的那一个（真机 Δ = 0.0000）
      if case .close(let id, _, let dev) = d {
        let want = aspects.firstIndex { abs($0 - thumb) < 1e-9 }
        expect(id == want, "命中精确相等的候选 (got id=\(id), want \(want.map(String.init) ?? "nil"))")
        expect(dev < 1e-9, "偏差为 0 (got \(dev))")
      }
    }
    expect(closeCount == realSamples.count, "全部 \(realSamples.count) 种真机组合都给出 close")

    print("\n=== B1. 真歧义（两窗同形状）→ refuse ===")
    let ambiguous = WindowCloseMatchPolicy.decide(candidates: cands([1.5, 1.5]), thumbAspect: 1.5, windowName: nil)
    expect(!isClose(ambiguous), "两候选同为 1.5 → refuse（got \(ambiguous)）")

    print("\n=== B2. 真歧义但标题可唯一破平 → close ===")
    let byTitle = WindowCloseMatchPolicy.decide(candidates: cands([(1.5, "A"), (1.5, "B")]), thumbAspect: 1.5, windowName: "B")
    if case .close(let id, let tier, _) = byTitle {
      expect(id == 1, "命中标题 B 的窗口")
      expect(tier == "L2-title", "tier=L2-title")
    } else {
      expect(false, "应有标题破平 (got \(byTitle))")
    }

    print("\n=== B3. 同标题并列 → refuse ===")
    let sameTitle = WindowCloseMatchPolicy.decide(candidates: cands([(1.5, "X"), (1.5, "X")]), thumbAspect: 1.5, windowName: "X")
    expect(!isClose(sameTitle), "同标题无法区分 → refuse（got \(sameTitle)）")

    print("\n=== B4. 形状完全不像（超 L3 上限）→ refuse ===")
    let tooFar = WindowCloseMatchPolicy.decide(candidates: cands([1.0, 3.0]), thumbAspect: 5.0, windowName: nil)
    expect(!isClose(tooFar), "最近者 Δ=2.0 > 0.35 → refuse（got \(tooFar)）")

    print("\n=== B5. 真窗被尺寸过滤（P0-2）→ refuse ===")
    let big = WindowCloseMatchPolicy.Candidate(id: 0, title: "", width: 3840, height: 2160)  // 会被 >3000 过滤
    let small = WindowCloseMatchPolicy.Candidate(id: 1, title: "", width: 800, height: 800)
    let filtered = WindowCloseMatchPolicy.decide(candidates: [big, small], thumbAspect: 1.777, windowName: nil)
    expect(!isClose(filtered), "最接近窗被尺寸过滤 → refuse（got \(filtered)）")

    print("\n=== B6. L3 合法使用（够近且明显领先）→ close ===")
    let l3ok = WindowCloseMatchPolicy.decide(candidates: cands([1.30, 2.50]), thumbAspect: 1.60, windowName: nil)
    if case .close(let id, let tier, _) = l3ok {
      expect(id == 0, "L3 选中更近的 1.30")
      expect(tier == "L3", "tier=L3")
    } else {
      expect(false, "Δ=0.30 ≤ 0.35 且领先 0.9 → 应 close（got \(l3ok)）")
    }

    print("\n=== B7. L3 次优太近（无法区分）→ refuse ===")
    let l3amb = WindowCloseMatchPolicy.decide(candidates: cands([1.30, 1.31]), thumbAspect: 1.60, windowName: nil)
    expect(!isClose(l3amb), "两候选几乎同形 → refuse（got \(l3amb)）")

    print("\n=== B8. 空候选 → refuse（不得崩）===")
    let empty = WindowCloseMatchPolicy.decide(candidates: [], thumbAspect: 1.5, windowName: nil)
    expect(!isClose(empty), "空候选 → refuse（got \(empty)）")

    print("\n=== B9. 32×32 兜底框的 aspect 不可信 ===")
    expect(!WindowCloseMatchPolicy.isThumbAspectTrustworthy(bounds: CGRect(x: 0, y: 0, width: 32, height: 32)),
           "32×32 兜底框 → 不可信")
    expect(WindowCloseMatchPolicy.isThumbAspectTrustworthy(bounds: CGRect(x: 0, y: 0, width: 320, height: 200)),
           "正常缩略图框 → 可信")
    expect(!WindowCloseMatchPolicy.isThumbAspectTrustworthy(bounds: .zero), "零框 → 不可信")

    print("\n=== B10. 单候选精确命中 → close ===")
    expect(isClose(WindowCloseMatchPolicy.decide(candidates: cands([2.2]), thumbAspect: 2.2, windowName: nil)),
           "单候选精确命中 → close")

    if failures == 0 {
      print("WINDOW_CLOSE_POLICY_OK")
    } else {
      print("WINDOW_CLOSE_POLICY_FAILED: \(failures) 项")
      exit(1)
    }
  }
}
