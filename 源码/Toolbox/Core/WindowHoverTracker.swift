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
  /// 最近一次鼠标移动时间（驱动「鼠标移动期间每秒重遍历快照」，2026-09-18 用户方案）
  private var lastMouseMoveAt: Date = .distantPast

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

  func queryHoverWindowAtMouse() -> HoverWindow? {
    guard isMCActive else { return nil }
    let mouseLocation = NSEvent.mouseLocation

    guard let thumbnail = dockInspector.getThumbnailAtForHover(mouseLocation: mouseLocation) else {
      return nil
    }

    let ownerName = thumbnail.displayTitle

    if let match = dockInspector.matchThumbnailToCGWindow(thumbnail: thumbnail) {
      let isDocked = dockedWindowChecker?(match.windowID, match.pid) ?? false
      let hoverWindow = HoverWindow(
        pid: match.pid,
        windowID: match.windowID,
        ownerName: match.ownerName,
        windowName: match.windowName,
        bounds: dockInspector.displayBounds(for: thumbnail),
        bundleIdentifier: NSRunningApplication(processIdentifier: match.pid)?.bundleIdentifier,
        axElement: thumbnail.axElement,
        isDocked: isDocked
      )

      lock.lock()
      currentHoverWindow = hoverWindow
      lock.unlock()

      Logger.debug("Hover: \(match.ownerName) wid=\(match.windowID)", module: "HoverTrack")
      return hoverWindow
    } else if let docked = dockedWindowResolver?(ownerName, thumbnail.axFrame) {
      lock.lock()
      currentHoverWindow = docked
      lock.unlock()
      Logger.debug("Hover (docked): \(docked.ownerName) wid=\(docked.windowID)", module: "HoverTrack")
      return docked
    } else {
      let hoverWindow = HoverWindow(
        pid: 0,
        windowID: 0,
        ownerName: ownerName,
        windowName: nil,
        bounds: dockInspector.displayBounds(for: thumbnail),
        bundleIdentifier: nil,
        axElement: thumbnail.axElement,
        isDocked: false
      )

      lock.lock()
      currentHoverWindow = hoverWindow
      lock.unlock()

      Logger.debug("Hover (title only): \(ownerName)", module: "HoverTrack")
      return hoverWindow
    }
  }

  func clearHoverWindow() {
    lock.lock()
    currentHoverWindow = nil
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

  /// 采样一次鼠标悬停并写入 currentHoverWindow（mouseMoved / 0.25s 兜底 / 补扫回调入口）。
  /// - Note: DOT-1-补6。bounds 必须走 displayBounds——与 hitTest 的 axFrame 对齐
  ///   （live 覆盖鼠标才用 live，否则用命中框），禁止显示层另取一套几何。
  private func pollUpdate() {
    guard isMCActive else {
      setCurrentHoverWindowIfChanged(nil)
      return
    }

    let mouseLocation = NSEvent.mouseLocation

    guard let thumbnail = dockInspector.getThumbnailAtForHover(mouseLocation: mouseLocation) else {
      // 未命中自愈：快照可能缺窗/框过期，强制重扫后回 hover
      scheduleMissHeal()
      setCurrentHoverWindowIfChanged(nil)
      return
    }
    Logger.debug("POLL: mouse=\(mouseLocation) -> \(thumbnail.displayTitle) frame=\(thumbnail.axFrame)", module: "HoverTrack")

    if let match = dockInspector.matchThumbnailToCGWindow(thumbnail: thumbnail) {
      let isDocked = dockedWindowChecker?(match.windowID, match.pid) ?? false
      let hoverWindow = HoverWindow(
        pid: match.pid,
        windowID: match.windowID,
        ownerName: match.ownerName,
        windowName: match.windowName,
        bounds: dockInspector.displayBounds(for: thumbnail),
        bundleIdentifier: NSRunningApplication(processIdentifier: match.pid)?.bundleIdentifier,
        axElement: thumbnail.axElement,
        isDocked: isDocked
      )
      setCurrentHoverWindowIfChanged(hoverWindow)
    } else if let docked = dockedWindowResolver?(thumbnail.displayTitle, thumbnail.axFrame) {
      setCurrentHoverWindowIfChanged(docked)
    } else {
      let hoverWindow = HoverWindow(
        pid: 0,
        windowID: 0,
        ownerName: thumbnail.displayTitle,
        windowName: nil,
        bounds: dockInspector.displayBounds(for: thumbnail),
        bundleIdentifier: nil,
        axElement: thumbnail.axElement,
        isDocked: false
      )
      setCurrentHoverWindowIfChanged(hoverWindow)
    }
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

    if changed {
      lock.lock()
      currentHoverWindow = newWindow
      lock.unlock()
    } else if newWindow != nil {
      lock.lock()
      currentHoverWindow = newWindow
      lock.unlock()
    }
  }
}
