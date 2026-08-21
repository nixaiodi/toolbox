// Copyright 2026 Toolbox. All rights reserved.
//
// EdgeDockWindowCompatibility.swift
// EdgeDock 为特殊窗口保留的兼容性策略：只接受 1.1.1 验证过的行为，
// 避免后续增强把小米互联等镜像窗口重新带回露边/钳位回归。

import Foundation

enum EdgeDockPeekMotion {
  case animated
  case jump
}

enum EdgeDockHideMotion {
  case deepThenVisual
  case directVisual
}

enum EdgeDockRestoreMotion {
  case animated
  case jump
}

enum EdgeDockWindowCompatibility {

  /// 小米互联镜像窗口的 bundle ID，用于隐藏/peek 策略分支。
  static let xiaomiBundleID = "com.xiaomi.hyperConnect"

  /// 小米互联的固定尺寸镜像窗口不能先写超远离屏坐标：macOS 会将 deepX
  /// 钳制为保留约 40pt 可见区域。该窗口必须直接写合法的 visualX。
  static func hideMotion(bundleID: String?) -> EdgeDockHideMotion {
    return bundleID == xiaomiBundleID ? .directVisual : .deepThenVisual
  }

  /// 是否必须使用低频、单次跳变的 peek。
  ///
  /// 小米互联的手机镜像窗口会在短时间收到连续 AXPosition 写入后进入
  /// 自身的贴边保护状态。实机日志显示：普通 peek 的 60fps 动画结束后，
  /// 后续隐藏无论走 AX 还是 CGSMoveWindow，X 都会被钳制在目标内侧
  /// 约 40pt（例如目标 -371，实际恒定 -331）。加长重试和切换写入通道
  /// 均已被 2026-08-10 的实测证伪。
  ///
  /// 因此这里必须从源头避免触发：特殊窗口 peek 只写一次最终坐标。不要
  /// 把它改回逐帧动画，也不要用“更多重试”替代该策略，否则小米互联的
  /// 二次隐藏会再次露出约 40pt。
  static func peekMotion(bundleID: String) -> EdgeDockPeekMotion {
    return bundleID == xiaomiBundleID ? .jump : .animated
  }

  /// 只执行与 bundle 对应的一条 peek 路径。
  ///
  /// 仅保留给纯策略测试使用。Coordinator 的实际 peek 不使用闭包包装，
  /// 避免改变 peekedSessionID → 快捷键锁定的原始执行时序。
  static func performPeek(
    bundleID: String,
    jump: () -> Void,
    animated: () -> Void
  ) {
    switch peekMotion(bundleID: bundleID) {
    case .jump:
      jump()
    case .animated:
      animated()
    }
  }

  /// 解除吸附（restore）的运动策略。
  ///
  /// 小米互联镜像窗口解除吸附必须单次 jump：不写尺寸、不写屏幕外动画起点、
  /// 不做 60fps 滑入动画。2026-08-21 实机日志证明：对可见状态的镜像窗口
  /// 连续写入 AXSize/AXPosition（动画起点 + 60fps 滑入 ≈ 24 次写）会触发
  /// 可见区保护争抢，每次 AX 调用阻塞 1~2 秒，解除吸附全程卡死主线程
  /// 7.5 秒并导致系统级输入停顿、事件 tap 被系统禁用。
  ///
  /// 与 peek 同理：必须从源头避免连续写入，而不是加长重试。
  static func restoreMotion(bundleID: String?) -> EdgeDockRestoreMotion {
    return bundleID == xiaomiBundleID ? .jump : .animated
  }

  /// 让已失效的 generation 明显大于当前正常计数，
  /// 避免旧回调把新状态误判为有效。
  static func invalidatedGeneration(_ current: UInt?) -> UInt {
    return (current ?? 0) &+ 1
  }
}
