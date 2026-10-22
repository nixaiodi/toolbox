// Copyright 2026 Toolbox. All rights reserved.
//
// EdgeDockActivationGate.swift
// 「应用激活是否应召回该应用全部吸附窗」的纯逻辑判据。
//
// EDGE-MULTI-1（2026-10-22 李工报修）：同一应用（Chrome 多窗口 / ADSPower 多开的
// SunBrowser）吸附多个窗口后，点击其中一条线会把**其它**吸附窗口一起呼出。
//
// 根因：peekWindow 为了让呼出的窗口到最前会 activate 目标应用；随后
// NSWorkspace.didActivateApplicationNotification 触发 recallDockedWindows(bundle)，
// 把同 bundle 下所有「已吸附且未锁定」的会话一起呼出。旧注释以为「peekAndLockWindow
// 先置 isLocked 再 activate」能防递归，但那只锁住了被点击的那一个窗口，同应用的其它
// 吸附窗仍满足候选条件。
//
// 本门禁：如果这次激活是我们在极短时间窗内自己 activate 的同 bundle 应用，
// 就不召回（这是「自己触发的回声」）；其余激活（Dock 图标 / ⌘Tab / 应用自行启动）
// 保持原有召回行为不变。

import Foundation

enum EdgeDockActivationGate {

  /// 自己 activate 后等待激活通知的时间窗。
  /// 激活通知通常在同一 RunLoop 周期内到达；1.0s 留足余量，同时不会太长时间
  /// 误吞用户紧接着的 Dock 图标点击（那种点击只有同 bundle 才会被抑制）。
  static let selfActivationWindow: TimeInterval = 1.0

  /// 自己 activate 留下的标记。
  struct SelfActivation {
    let bundleID: String
    let at: TimeInterval
  }

  /// 是否应执行「召回该应用全部吸附窗」。
  /// - Parameters:
  ///   - bundleID: 本次激活的应用 bundle id。
  ///   - now: 当前时间（调用方用 CFAbsoluteTimeGetCurrent()，禁止用 CFAbsoluteTime()）。
  ///   - selfActivation: 最近一次「我们自己 activate」的标记；调用方负责消费后清空。
  /// - Returns: true = 走正常召回；false = 这是自己 peek 的回声，抑制召回。
  static func shouldRecall(onActivationOf bundleID: String,
                           now: TimeInterval,
                           selfActivation: SelfActivation?) -> Bool {
    guard let selfActivation else { return true }
    guard selfActivation.bundleID == bundleID else { return true }
    // 超出时间窗 = 标记已过期，用户后续的真实激活照常召回
    return now - selfActivation.at >= selfActivationWindow
  }

  /// 用户点击「该应用自己的窗口」引起的激活不触发召回。
  ///
  /// EDGE-MULTI-2（2026-10-22 李工报修）：一个应用有多个窗口时（Chrome 多窗口 /
  /// ADSPower 多开的 SunBrowser 各是独立 pid 但同 bundle），用户点其中一个**可见窗口**
  /// 会激活该应用 → 激活观察者按 bundle 召回该应用所有已吸附窗口 → 另一个吸附的
  /// 窗口被一起呼出。判据：激活瞬间光标下的 AX 元素属于该应用（pid 相同）= 用户点的是
  /// 应用自己的窗口，不召回；光标在 Dock / 别的应用 / 判不出 → 保持原召回行为。
  static func shouldRecallForCursor(activatedPID: pid_t,
                                    cursorElementPID: pid_t?) -> Bool {
    guard let cursorElementPID else { return true }
    return cursorElementPID != activatedPID
  }

  /// 通知到达后应当保留的标记（调用方据此回写属性）。
  ///
  /// 评审 P2（2026-10-22）：不能「读到就无条件清空」——若标记有效期内先到达的是
  /// **其它 bundle** 的激活通知，清空后同 bundle 的回声就失去防护、缺陷复现。
  /// 规则：同 bundle → 本次已消费，清空；不同 bundle 且未过期 → 保留给随后的回声；
  /// 已过期 → 清空（不影响召回，只是不留垃圾）。
  static func remainingSelfActivation(after bundleID: String,
                                      now: TimeInterval,
                                      selfActivation: SelfActivation?) -> SelfActivation? {
    guard let selfActivation else { return nil }
    if selfActivation.bundleID == bundleID { return nil }
    if now - selfActivation.at >= selfActivationWindow { return nil }
    return selfActivation
  }
}
