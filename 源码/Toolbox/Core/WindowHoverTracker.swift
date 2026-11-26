import AppKit
import Combine
import CoreGraphics

class WindowHoverTracker: NSObject, ObservableObject {

  @Published var currentHoverWindow: HoverWindow?
  var isMCActive: Bool = false
  var dockedWindowChecker: ((CGWindowID, pid_t) -> Bool)?
  var dockedWindowResolver: ((String, CGRect) -> HoverWindow?)?

  private let dockInspector: DockAXInspector
  private let lock = NSLock()
  private var pollingTimer: Timer?
  private var refreshTimer: Timer?
  private var isTracking: Bool = false
  private var isSleeping = false
  /// v7.1 R7：最近一次 resolveHoverTarget 命中的缩略图（与 currentHoverWindow
  /// 同源同步）。动作路径据此向 DockAXInspector 查「是否命中冻结指纹」——
  /// 旧空间旧节点带真实 wid（14:09 实证：'微信' wid=80632、'Google Chrome'
  /// wid=80584），不拦则 ⌘W/⌘Q 真的关掉上个桌面的窗。
  private var currentHoverThumbnail: DockAXInspector.MCThumbnail?
  /// 最近一次鼠标移动时间（驱动「鼠标移动期间每秒重遍历快照」，2026-09-18 用户方案）
  private var lastMouseMoveAt: Date = .distantPast
  /// F12-C 衍生修复（2026-10-10）：hover 切换粘滞——快速移动时 hover 在窗口边界震荡，
  /// 导致高亮框快速跳动、系统 cursorRect 重算 → 鼠标指针在箭头/I-beam 间闪烁。
  /// 方案：hover 变化后 stickyDuration 内不接受切换到另一个窗口（只接受切换到 nil），
  /// 避免 UI 高频刷新。正常 hover 切换（停留 > stickyDuration）仍立即响应。
  private static let stickyDuration: TimeInterval = 0.2
  private var lastHoverChangeAt: CFAbsoluteTime = 0

  init(dockInspector: DockAXInspector) {
    self.dockInspector = dockInspector
    super.init()
    // 监听睡眠/唤醒
    let center = NSWorkspace.shared.notificationCenter
    center.addObserver(self, selector: #selector(systemWillSleep), name: NSWorkspace.willSleepNotification, object: nil)
    center.addObserver(self, selector: #selector(systemDidWake), name: NSWorkspace.didWakeNotification, object: nil)
  }

  deinit {
    NSWorkspace.shared.notificationCenter.removeObserver(self)
    pollingTimer?.invalidate()
    pollingTimer = nil
    refreshTimer?.invalidate()
    refreshTimer = nil
  }
  
  @objc private func systemWillSleep() {
    isSleeping = true
  }
  
  @objc private func systemDidWake() {
    isSleeping = false
  }

  func getThreadSafeHoverWindow() -> HoverWindow? {
    lock.lock()
    defer { lock.unlock() }
    return currentHoverWindow
  }

  /// v7.1 R7：当前悬停条目是否命中冻结指纹（= 上个空间的旧节点）→ 动作路径
  /// （⌘W/⌘Q/关窗点击）据此吞键。未布防会话 / 无悬停条目恒 false——
  /// 对普通会话与 v2.1.2 行为零影响（不碰红点显示路径）。
  func isHoverActionSuppressed() -> Bool {
    lock.lock()
    let thumbnail = currentHoverThumbnail
    lock.unlock()
    guard let thumbnail else { return false }
    return dockInspector.isActionSuppressed(thumbnail)
  }

  /// ⌘Q/⌘W 入口：与 pollUpdate **同一条** resolveHoverTarget + makeHoverWindow——
  /// 身份与画点矩形必须同源（DOT-1-补7）。
  func queryHoverWindowAtMouse() -> HoverWindow? {
    guard isMCActive else { return nil }
    let mouseLocation = NSEvent.mouseLocation
    guard let hit = dockInspector.resolveHoverTarget(mouseLocation: mouseLocation) else {
      clearHoverThumbnail()
      return nil
    }
    // MDI-2 C2：与 pollUpdate 同一道归属闸（显示与快捷键同一次识别，不得分叉）
    guard dockInspector.isThumbnailOnCurrentDesktop(hit.thumbnail) else {
      clearHoverThumbnail()
      return nil
    }
    let hoverWindow = makeHoverWindow(thumbnail: hit.thumbnail, displayFrame: hit.displayFrame)
    lock.lock()
    currentHoverWindow = hoverWindow
    currentHoverThumbnail = hit.thumbnail
    lock.unlock()
    Logger.debug("Hover(query): \(hoverWindow.ownerName) wid=\(hoverWindow.windowID)", module: "HoverTrack")
    return hoverWindow
  }

  /// 由统一解析结果构造 HoverWindow（显示 bounds + 快捷键身份都取自此）。
  /// - Parameter thumbnail: resolveHoverTarget 命中的缩略图
  /// - Parameter displayFrame: 与命中一致的显示矩形（已由 displayBounds 对齐）
  /// - Note: DOT-1-补7。禁止在构造时再 live 读一套框——那会再次分叉。
  private func makeHoverWindow(thumbnail: DockAXInspector.MCThumbnail, displayFrame: CGRect) -> HoverWindow {
    let ownerName = thumbnail.displayTitle
    if let match = dockInspector.matchThumbnailToCGWindow(thumbnail: thumbnail) {
      let isDocked = dockedWindowChecker?(match.windowID, match.pid) ?? false
      return HoverWindow(
        pid: match.pid,
        windowID: match.windowID,
        ownerName: match.ownerName,
        windowName: match.windowName,
        bounds: displayFrame,
        bundleIdentifier: NSRunningApplication(processIdentifier: match.pid)?.bundleIdentifier,
        axElement: thumbnail.axElement,
        isDocked: isDocked
      )
    }
    if let docked = dockedWindowResolver?(ownerName, displayFrame) {
      return docked
    }
    return HoverWindow(
      pid: 0,
      windowID: 0,
      ownerName: ownerName,
      windowName: nil,
      bounds: displayFrame,
      bundleIdentifier: nil,
      axElement: thumbnail.axElement,
      isDocked: false
    )
  }

  func clearHoverWindow() {
    lock.lock()
    currentHoverWindow = nil
    currentHoverThumbnail = nil
    lock.unlock()
  }

  func startTracking() {
    guard !isTracking else { return }
    isTracking = true
    // P-7：兜底轮询放宽到 0.25s——主路径是 mouseMoved 事件直驱
    // （HighlightOverlayManager 节流 30ms 转发 updateHoverNow），Timer 只兜
    // "事件漏网/初始状态"。MC 期间空闲唤醒 10/s → 4/s，鼠标静止近零开销。
    pollingTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
      guard !(self?.isSleeping ?? true) else { return }
      self?.pollUpdate()
    }
    // 用户方案（2026-09-18）：鼠标移动期间每秒重遍历一次快照（MC 期间后台队列执行，
    // 空闲/静止零遍历）——彻底消除缩略图快照与实际布局的时差
    refreshTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
      guard let self, !(self.isSleeping), self.isMCActive else { return }
      guard Date().timeIntervalSince(self.lastMouseMoveAt) < 1.5 else { return }   // 鼠标静止则跳过
      self.dockInspector.refreshSnapshotNow()
    }
    refreshTimer?.tolerance = 0.3
    Logger.info("Window hover tracking started (event-driven + 250ms fallback + 1s moving refresh)", module: "HoverTrack")
  }

  /// P-7：事件驱动即时悬停更新（mouseMoved 转发入口）。
  /// AX 缩略图有 200ms 缓存（DockAXInspector），30ms 节流下绝大多数是缓存命中，开销极低。
  func updateHoverNow() {
    guard isTracking, !isSleeping else { return }
    lastMouseMoveAt = Date()
    pollUpdate()
  }

  /// ⌘Q/⌘W 关闭窗口后的校验（2026-09-18 用户需求）：缓存失效 + 立即重查悬停——
  /// 窗口关闭后剩余缩略图重排，红点必须立刻跟上，不能等 200ms 缓存过期
  func refreshAfterWindowAction() {
    // 快照制：延迟 0.6s 重遍历（覆盖重排动画），立即先用旧缓存重查（红点不闪断）
    dockInspector.scheduleSnapshotRefresh(delay: 0.6)
    guard isTracking, !isSleeping else { return }
    pollUpdate()
  }

  /// 鼠标是否仍在 MC 内容区域内（缝隙闪烁守卫，见 DockAXInspector.mouseInContentArea）
  func isMouseInsideContentArea() -> Bool {
    dockInspector.mouseInContentArea(appKitMouse: NSEvent.mouseLocation)
  }

  /// 悬停未命中时的自愈重遍历（2026-09-18：MC 打开动画会持续数秒，慢速弹出的
  /// 缩略图只有重遍历才能进快照；DOT-1 补闭环：重遍历落地后立刻再 hover 一次）。
  /// DOT-1-补：鼠标仍在内容区却未命中 = 快照很可能缺窗/框过期——强制重扫
  /// （跳过 1s 全局门闩），个人节流 0.35s 防止 miss→heal→miss 空转。
  private var lastMissHealAt: CFAbsoluteTime = 0
  func scheduleMissHeal() {
    let now = CFAbsoluteTimeGetCurrent()   // 坑#9
    guard now - lastMissHealAt >= 0.35 else { return }
    lastMissHealAt = now
    dockInspector.scheduleSnapshotRefresh(delay: 0.12, force: true) { [weak self] in
      self?.updateHoverNow()
    }
  }

  func stopTracking() {
    guard isTracking else { return }
    isTracking = false
    pollingTimer?.invalidate()
    pollingTimer = nil
    refreshTimer?.invalidate()
    refreshTimer = nil
    clearHoverWindow()
    Logger.info("Window hover tracking stopped", module: "HoverTrack")
  }

  /// 采样一次鼠标悬停（mouseMoved / 0.25s 兜底 / 补扫回调）。
  /// - Note: DOT-1-补7。与 queryHoverWindowAtMouse **同一条** resolveHoverTarget
  ///   + makeHoverWindow——画点与快捷键不得分叉。
  private func pollUpdate() {
    guard isMCActive else {
      setCurrentHoverWindowIfChanged(nil)
      clearHoverThumbnail()
      return
    }

    let mouseLocation = NSEvent.mouseLocation

    guard let hit = dockInspector.resolveHoverTarget(mouseLocation: mouseLocation) else {
      // 未命中自愈：快照可能缺窗/框过期，强制重扫后回 hover
      scheduleMissHeal()
      setCurrentHoverWindowIfChanged(nil)
      clearHoverThumbnail()
      return
    }
    // MDI-2 C2：命中条目必须属于当前桌面——跨桌面幽灵节点悬停不出点
    //（用户 2026-09-30 报修：桌面 2 还能看到桌面 1 的小红点）。判不出放行。
    guard dockInspector.isThumbnailOnCurrentDesktop(hit.thumbnail) else {
      throttledSpaceRejectLog(title: hit.thumbnail.displayTitle)
      setCurrentHoverWindowIfChanged(nil)
      clearHoverThumbnail()
      return
    }
    Logger.debug("POLL: mouse=\(mouseLocation) -> \(hit.thumbnail.displayTitle) frame=\(hit.displayFrame)", module: "HoverTrack")
    stashHoverThumbnail(hit.thumbnail)
    setCurrentHoverWindowIfChanged(makeHoverWindow(thumbnail: hit.thumbnail, displayFrame: hit.displayFrame))
  }

  /// MDI-2：悬停被空间闸拒绝的日志节流（hover 30ms 一拍，逐拍打 INFO 会刷屏）
  private var lastSpaceRejectLogAt: CFAbsoluteTime = 0
  private var lastSpaceRejectTitle: String = ""
  private func throttledSpaceRejectLog(title: String) {
    let now = CFAbsoluteTimeGetCurrent()
    guard now - lastSpaceRejectLogAt >= 1.0 || title != lastSpaceRejectTitle else { return }
    lastSpaceRejectLogAt = now
    lastSpaceRejectTitle = title
    Logger.info("Hover rejected by space gate (not on current desktop): '\(title)'", module: "HoverTrack")
  }

  private func stashHoverThumbnail(_ thumbnail: DockAXInspector.MCThumbnail) {
    lock.lock()
    currentHoverThumbnail = thumbnail
    lock.unlock()
  }

  private func clearHoverThumbnail() {
    lock.lock()
    currentHoverThumbnail = nil
    lock.unlock()
  }

  /// 写入悬停窗；有值时总是重发（@Published），保证显示层有机会补画。
  /// - Parameter newWindow: 新悬停；nil 表示未命中（红点是否隐藏由 sink 基石策略决定）
  /// - Note: changed 比较含 bounds（27 重排同窗 frame 会变）；相同窗也重发，
  ///   避免「值同但点未画」时静默卡死。
  private func setCurrentHoverWindowIfChanged(_ newWindow: HoverWindow?) {
    lock.lock()
    let oldWindow = currentHoverWindow
    lock.unlock()

    let changed: Bool
    if let old = oldWindow, let new = newWindow {
      changed = old.ownerName != new.ownerName ||
                old.windowID != new.windowID ||
                old.isDocked != new.isDocked ||
                old.bounds != new.bounds
    } else {
      changed = (oldWindow != nil) != (newWindow != nil)
    }

    // F12-C 衍生修复（2026-10-10）：hover 切换粘滞。
    // 快速移动鼠标时 hover 在窗口边界震荡 → 高亮框快速跳动 → 指针闪烁。
    // 粘滞规则：切换到另一个窗口（非 nil）时，若距上次切换 < stickyDuration，拒绝更新；
    // 切换到 nil（miss）总是接受（立即隐藏高亮框，不会有闪烁）。
    if changed, let new = newWindow, oldWindow != nil {
      let now = CFAbsoluteTimeGetCurrent()
      if now - lastHoverChangeAt < Self.stickyDuration {
        // 粘滞期内拒绝切换到另一个窗口，但更新 bounds（同窗重排仍需补画）
        lock.lock()
        currentHoverWindow = new
        lock.unlock()
        return
      }
    }

    if changed {
      lock.lock()
      currentHoverWindow = newWindow
      lock.unlock()
      lastHoverChangeAt = CFAbsoluteTimeGetCurrent()
      if let n = newWindow {
        Logger.info("Hover changed → '\(n.ownerName)' wid=\(n.windowID) bounds=\(n.bounds)", module: "HoverTrack")
      } else {
        Logger.info("Hover cleared (miss)", module: "HoverTrack")
      }
    } else if newWindow != nil {
      lock.lock()
      currentHoverWindow = newWindow
      lock.unlock()
    }
  }
}
