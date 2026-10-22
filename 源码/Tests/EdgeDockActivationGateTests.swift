// Copyright 2026 Toolbox. All rights reserved.
//
// EdgeDockActivationGateTests.swift
// 保护 EDGE-MULTI-1（2026-10-22）的召回契约：
// 1. 没有 self-activation 标记 → 正常召回（Dock 图标 / ⌘Tab / 应用自行启动不受影响）；
// 2. 自己 activate 同 bundle 后 1.0s 内的激活回声 → 抑制召回（点一条线不弹其它吸附窗）；
// 3. 时间窗到期 / 不同 bundle → 恢复正常召回（不能把用户真实操作吞掉）。

import Foundation

@main
struct EdgeDockActivationGateTests {
  static func main() {
    let chrome = "com.google.Chrome"
    let sun = "com.adspower.SunBrowser"
    let w = EdgeDockActivationGate.selfActivationWindow

    // 无标记：任何激活都召回
    precondition(
      EdgeDockActivationGate.shouldRecall(onActivationOf: chrome, now: 1000, selfActivation: nil),
      "无 self-activation 标记时必须召回"
    )

    // 同 bundle、时间窗内：抑制
    precondition(
      !EdgeDockActivationGate.shouldRecall(
        onActivationOf: chrome, now: 100.2,
        selfActivation: .init(bundleID: chrome, at: 100.0)
      ),
      "自己 peek Chrome 后 0.2s 的激活回声必须抑制（否则点一条线弹其它 Chrome 吸附窗）"
    )
    precondition(
      !EdgeDockActivationGate.shouldRecall(
        onActivationOf: sun, now: 100.99,
        selfActivation: .init(bundleID: sun, at: 100.0)
      ),
      "时间窗内（0.99s）的 ADSPower SunBrowser 回声必须抑制"
    )

    // 时间窗边界与过期：恢复召回
    precondition(
      EdgeDockActivationGate.shouldRecall(
        onActivationOf: chrome, now: 100.0 + w,
        selfActivation: .init(bundleID: chrome, at: 100.0)
      ),
      "恰好到达时间窗边界（1.0s）视为过期，必须恢复召回"
    )
    precondition(
      EdgeDockActivationGate.shouldRecall(
        onActivationOf: chrome, now: 105.0,
        selfActivation: .init(bundleID: chrome, at: 100.0)
      ),
      "过期标记不得抑制用户后续真实激活"
    )

    // 不同 bundle：标记与本次激活无关，照常召回
    precondition(
      EdgeDockActivationGate.shouldRecall(
        onActivationOf: sun, now: 100.1,
        selfActivation: .init(bundleID: chrome, at: 100.0)
      ),
      "不同应用被激活时必须照常召回（标记只针对同一 bundle）"
    )

    // 标记消费规则（评审 P2）：不能读到就无条件清空
    let sa = EdgeDockActivationGate.SelfActivation(bundleID: chrome, at: 200.0)
    precondition(
      EdgeDockActivationGate.remainingSelfActivation(after: chrome, now: 200.1, selfActivation: sa) == nil,
      "同 bundle 通知 = 已消费，必须清空标记"
    )
    precondition(
      EdgeDockActivationGate.remainingSelfActivation(after: sun, now: 200.1, selfActivation: sa) != nil,
      "不同 bundle 的通知不得清掉未过期标记（否则随后的同 bundle 回声会复现缺陷）"
    )
    precondition(
      EdgeDockActivationGate.remainingSelfActivation(after: sun, now: 201.0, selfActivation: sa) == nil,
      "已过期标记应清空，不留垃圾"
    )
    precondition(
      EdgeDockActivationGate.remainingSelfActivation(after: chrome, now: 200.0, selfActivation: nil) == nil,
      "无标记时保持 nil"
    )

    // 光标元素判据（EDGE-MULTI-2）：点应用自己的窗口不召回
    let appPID: pid_t = 4242
    precondition(
      EdgeDockActivationGate.shouldRecallForCursor(activatedPID: appPID, cursorElementPID: nil),
      "判不出光标下元素时必须保持原召回行为"
    )
    precondition(
      !EdgeDockActivationGate.shouldRecallForCursor(activatedPID: appPID, cursorElementPID: appPID),
      "光标在该应用自己的窗口上（点窗口激活）不得召回其它吸附窗（ADSPower 多开核心场景）"
    )
    precondition(
      EdgeDockActivationGate.shouldRecallForCursor(activatedPID: appPID, cursorElementPID: 9999),
      "光标在别的应用/Dock 上（Dock 图标、⌘Tab）仍应召回"
    )

    print("EDGE_DOCK_ACTIVATION_GATE_OK")
  }
}
