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
  private var isTracking: Bool = false
  private var isSleeping = false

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

    guard let thumbnail = dockInspector.getThumbnailAt(mouseLocation: mouseLocation) else {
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
        bounds: thumbnail.axFrame,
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
        bounds: thumbnail.axFrame,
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
    pollingTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
      guard !(self?.isSleeping ?? true) else { return }
      self?.pollUpdate()
    }
    Logger.info("Window hover tracking started (polling 100ms)", module: "HoverTrack")
  }

  func stopTracking() {
    guard isTracking else { return }
    isTracking = false
    pollingTimer?.invalidate()
    pollingTimer = nil
    clearHoverWindow()
    Logger.info("Window hover tracking stopped", module: "HoverTrack")
  }

  private func pollUpdate() {
    guard isMCActive else {
      setCurrentHoverWindowIfChanged(nil)
      return
    }

    let mouseLocation = NSEvent.mouseLocation

    guard let thumbnail = dockInspector.getThumbnailAt(mouseLocation: mouseLocation) else {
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
        bounds: thumbnail.axFrame,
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
        bounds: thumbnail.axFrame,
        bundleIdentifier: nil,
        axElement: thumbnail.axElement,
        isDocked: false
      )
      setCurrentHoverWindowIfChanged(hoverWindow)
    }
  }

  private func setCurrentHoverWindowIfChanged(_ newWindow: HoverWindow?) {
    lock.lock()
    let oldWindow = currentHoverWindow
    lock.unlock()

    let changed: Bool
    if let old = oldWindow, let new = newWindow {
      changed = old.ownerName != new.ownerName ||
                old.windowID != new.windowID ||
                old.isDocked != new.isDocked
    } else {
      changed = (oldWindow != nil) != (newWindow != nil)
    }

    if changed {
      lock.lock()
      currentHoverWindow = newWindow
      lock.unlock()
    }
  }
}
