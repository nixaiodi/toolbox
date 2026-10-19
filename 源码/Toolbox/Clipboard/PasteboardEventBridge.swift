// Copyright 2026 Toolbox. All rights reserved.
//
// PasteboardEventBridge.swift
// 剪贴板 pboard invalidation 推送桥（F-12，Chromium 式 swizzle）
//
// 平台事实：macOS 公开 API 没有剪贴板变更通知（UIPasteboard.changedNotification
// 只存在于 iOS）。业界（Maccy/Clipy/ClipCache）全部靠轮询 changeCount。
// 生产级事件驱动只有两条路：Deck（私有 XPC 直连，闭源）与本文件的
// Chromium 式 swizzle（开源 BSD：base/mac/pasteboard_changed_observation.mm）。
//
// 原理（Chromium 2025）：
// 1. 每个进程有 pasteboard cache，pboard daemon 跟踪谁脏了；
// 2. 任意进程复制 → daemon 向相关客户端推 XPC invalidate-cache；
// 3. 最终落到 _CFPasteboardCache 的 -setChangeCount:（daemon invalidate 时常置 -1）；
// 4. 拦截该方法 → 回调 → 读一次 NSPasteboard.general.changeCount 把 cache 再标脏
//   （否则 cache"不脏"后 daemon 不再推，后续外部复制全部漏掉）；
// 5. 覆盖菜单/右键/按钮/⌘C/截图等一切粘贴板写入——与按键无关。
//
// R7 私有 API 四前提（2026-09-20 李工修订，全部满足）：
// ① 无公开等价物（NSPasteboard 无变更通知，公开层只能轮询）；
// ② 启动时运行时探测三件套（类存在/方法存在/类型编码匹配），任一失败不启用；
// ③ 失败自动回退公开 API 路径（ClipboardMonitor 降级自适应轮询 + ⌘C 快路径）；
// ④ 私有 API 触碰点收敛在本文件（全项目唯一），macOS 大版本升级需回归本桥。
//
// 能耗（R1）：主路径零 Timer——推送才醒，回调是 O(1) 的 changeCount 比较；
// 降级模式才启用自适应轮询（带 invalidate 与启停条件，见 ClipboardMonitor）。
//
// 线程约定：swizzle 回调可能来自 CFPasteboard 内部队列，统一 async 切主队列；
// re-dirty 与捕获判定全部在主队列完成。

import AppKit
import ObjectiveC

/// 剪贴板捕获桥：pboard invalidation 推送（进程级 swizzle，单例）
final class PasteboardEventBridge {

  static let shared = PasteboardEventBridge()

  // MARK: - 探测决策（纯函数，F-12 门禁直测）

  /// Chromium 预期的方法类型编码（2025，arm64 实测 "v20@0:8i16"）。
  /// 编码不匹配 = 系统内部布局已变 → 不允许 swizzle（防行为未定义）。
  static let expectedTypeEncoding = "v20@0:8i16"

  /// 捕获策略：推送主路径 / 降级轮询
  enum CaptureStrategy: Equatable {
    case pushEvent       // swizzle 主路径（零 Timer）
    case fallbackPolling // 降级自适应轮询（公开 API，R7/R1 合规）
  }

  /// 探测三件套 → 策略决策（纯函数；任一不满足即降级，绝不半启用）
  static func decideStrategy(
    cacheClassExists: Bool,
    selectorFound: Bool,
    encodingMatches: Bool
  ) -> CaptureStrategy {
    guard cacheClassExists, selectorFound, encodingMatches else { return .fallbackPolling }
    return .pushEvent
  }

  // MARK: - State

  private(set) var isInstalled = false
  /// 最近一次已捕获的 changeCount（主队列读写；安装时基线为当前值）
  private var lastSeenChangeCount: Int = 0
  /// swizzle 替换块（强引用防释放；uninstall 时置 nil）
  private var replacementBlock: AnyObject?
  /// 原始 IMP（uninstall 恢复）
  private var originalIMP: IMP?
  /// 我们安装的 IMP 指针（imp_implementationWithBlock 返回值）；
  /// A2 自检：method 上的 IMP 若不再等于它 = 被第三方 swizzle 顶掉 → 当场重装
  private var installedIMP: IMP?
  /// 安装时的 method 对象强引用（自检用；class_getInstanceMethod 每次可能返回不同指针）
  private var installedMethod: Method?
  /// swizzle 所在类（自检/重装用）
  private var installedClass: AnyClass?

  /// A2 回调路径自检：IMP 仍在位（死亡当次自愈的依据）。
  /// 主队列调用（onPasteboardChange 之后宿主切主队列，本方法随之主队列）。
  func isHealthy() -> Bool {
    guard isInstalled, let cls = installedClass, let method = installedMethod, let imp = installedIMP else {
      return false
    }
    return method_getImplementation(method) == imp
      && class_getInstanceMethod(cls, NSSelectorFromString("setChangeCount:")) != nil
  }

  // MARK: - 回调（主队列）

  /// 粘贴板变更（主队列；宿主用它触发 captureOnce 级检查）
  var onPasteboardChange: (() -> Void)?

  private init() {}

  // MARK: - 安装 / 卸载

  /// 安装 swizzle。探测三件套任一失败返回 false（宿主据此降级），绝不半启用。
  @discardableResult
  func install() -> Bool {
    guard !isInstalled else { return true }

    guard let cls = NSClassFromString("_CFPasteboardCache") else {
      Logger.warning("PasteboardEventBridge: _CFPasteboardCache 不存在 → 降级轮询", module: "Clipboard")
      return false
    }
    let sel = NSSelectorFromString("setChangeCount:")
    guard let method = class_getInstanceMethod(cls, sel) else {
      Logger.warning("PasteboardEventBridge: setChangeCount: 方法不存在 → 降级轮询", module: "Clipboard")
      return false
    }
    guard let typeEncodingPtr = method_getTypeEncoding(method) else {
      Logger.warning("PasteboardEventBridge: 类型编码不可读 → 降级轮询", module: "Clipboard")
      return false
    }
    let encoding = String(cString: typeEncodingPtr)
    guard encoding == Self.expectedTypeEncoding else {
      Logger.warning(
        "PasteboardEventBridge: 编码不匹配（实际=\(encoding) 期望=\(Self.expectedTypeEncoding)）→ 降级轮询",
        module: "Clipboard")
      return false
    }

    lastSeenChangeCount = NSPasteboard.general.changeCount
    let original = method_getImplementation(method)

    // ⚠ 2026-09-21 根因修复：真实方法编码 "v20@0:8i16" 的第三参数是 **Int32（4 字节）**。
    // 旧 block 用 8 字节 Int —— imp trampoline 的类型编码与方法不一致，
    // 每次调用后框架内部 re-pull 状态损坏 → 本进程 types 永远为空（捕获读不到内容）。
    // 修复：block 签名改为 Int32，与方法编码完全匹配。
    let block: @convention(block) (AnyObject, Selector, Int32) -> Void = { [weak self] target, cmd, rawCount in
      let originalIMP = unsafeBitCast(original, to: (@convention(c) (AnyObject, Selector, Int32) -> Void).self)
      originalIMP(target, cmd, rawCount)
      self?.handleSetChangeCount(Int(rawCount))
    }
    // @convention(block) 闭包即 ObjC block 对象，转 AnyObject 后强引用防释放
    let blockObject = block as AnyObject
    replacementBlock = blockObject
    let newIMP = imp_implementationWithBlock(blockObject)
    method_setImplementation(method, newIMP)
    originalIMP = original
    installedIMP = newIMP
    installedMethod = method
    installedClass = cls
    isInstalled = true
    Logger.info("PasteboardEventBridge: swizzle 已安装（编码 \(encoding)）→ 推送主路径", module: "Clipboard")
    return true
  }

  /// 卸载：恢复原始 IMP（设置页关闭剪切板等场景；能耗归零）
  func uninstall() {
    guard isInstalled else { return }
    if let cls = NSClassFromString("_CFPasteboardCache"),
       let method = class_getInstanceMethod(cls, NSSelectorFromString("setChangeCount:")),
       let original = originalIMP {
      method_setImplementation(method, original)
    }
    replacementBlock = nil
    originalIMP = nil
    installedIMP = nil
    installedMethod = nil
    installedClass = nil
    // F12-D（2026-10-12）：不清 onPasteboardChange——宿主仅在 start() 接线一次，
    // 自愈 reinstallAndVerify 会 uninstall+install，卸载时清掉回调会让重装后的桥
    // 「报信没人接」→ 心跳永远不恢复 → 自愈循环永久失败（真机 17 次重装全失败的根因）。
    // 回调生命周期归宿主：功能关闭时由 coordinator.stop() 路径显式断开。
    isInstalled = false
    Logger.info("PasteboardEventBridge: swizzle 已卸载", module: "Clipboard")
  }

  /// 唤醒后重基线（休眠期间的外部复制不补录，防误读；对齐 ClipboardMonitor.resume 语义）
  func rebaseline() {
    lastSeenChangeCount = NSPasteboard.general.changeCount
  }

  // MARK: - swizzle 回调（可能来自 CFPasteboard 内部队列）

  private func handleSetChangeCount(_ rawCount: Int) {
    // -13 = daemon invalidate 哨兵（本机实测特征）：**不触发捕获**——
    // 捕获路径的 pasteboard 读取会 re-dirty → 再来哨兵 → 补拍放大成循环
    //（2026-09-22 打字功耗归因）。真实 changeCount（>0）才触发。
    // 钩子只做触发，不读剪贴板（读取会标脏 types=[]）。
    guard rawCount > 0 else { return }
    DispatchQueue.main.async { [weak self] in
      guard let self, self.isInstalled else { return }
      self.onPasteboardChange?()
    }
  }
}
