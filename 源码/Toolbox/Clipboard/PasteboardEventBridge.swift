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

    // 替换块：签名 (self, _cmd, newCount)。先转发原始实现，再做主队列判定。
    let block: @convention(block) (AnyObject, Selector, Int) -> Void = { [weak self] target, cmd, rawCount in
      let originalIMP = unsafeBitCast(original, to: (@convention(c) (AnyObject, Selector, Int) -> Void).self)
      originalIMP(target, cmd, rawCount)
      self?.handleSetChangeCount(rawCount)
    }
    // @convention(block) 闭包即 ObjC block 对象，转 AnyObject 后强引用防释放
    let blockObject = block as AnyObject
    replacementBlock = blockObject
    method_setImplementation(method, imp_implementationWithBlock(blockObject))
    originalIMP = original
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
    onPasteboardChange = nil
    isInstalled = false
    Logger.info("PasteboardEventBridge: swizzle 已卸载", module: "Clipboard")
  }

  /// 唤醒后重基线（休眠期间的外部复制不补录，防误读；对齐 ClipboardMonitor.resume 语义）
  func rebaseline() {
    lastSeenChangeCount = NSPasteboard.general.changeCount
  }

  // MARK: - swizzle 回调（可能来自 CFPasteboard 内部队列）

  private func handleSetChangeCount(_ rawCount: Int) {
    // daemon invalidate 哨兵值：只标记"有变化将至"，不捕获——
    // 真实值由同一次变更的另一条推送送达（本机探针实测特征）。
    guard rawCount != -1 else { return }
    DispatchQueue.main.async { [weak self] in
      guard let self, self.isInstalled else { return }
      // 读即 re-dirty：**每次回调都必须读**（否则 cache 不脏后 daemon 不再推，
      // 后续外部复制全部漏掉——Chromium 原注释 "playing this invalidation game
      // is a bit silly" 的由来）。读取不会增加 changeCount（只读属性）。
      let current = NSPasteboard.general.changeCount
      guard current != self.lastSeenChangeCount else { return }
      self.lastSeenChangeCount = current
      self.onPasteboardChange?()
    }
  }
}
