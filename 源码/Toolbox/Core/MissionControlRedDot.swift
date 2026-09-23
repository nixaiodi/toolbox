import AppKit

/// 调度中心红点（关窗钮）— 显示层唯一入口
///
/// 产品目标（权威）：`文档/产品目标/MC红点与快捷键目标.md`
///
/// 2026-09-23 多代理结论（必须遵守）：
/// - 固定 22×22 小窗钉在目标左上/鼠标旁，**不要**与缩略图等大（等大易被 MC 压住）
/// - level 用 `.screenSaver`（本库截图面板验证可盖住 MC 时代 UI；35 不可靠）
/// - `hasShadow=false`；contentView 自适应；setFrame 禁隐式动画
/// - show 的 `guard sessionActive`：beginSession 必须可靠执行
final class MissionControlRedDot {

  // MARK: - State

  private(set) var locked = false
  private(set) var sessionActive = false

  private var window: NSWindow?
  private var view: DotView?
  private(set) var closeDotRect: CGRect = .zero

  private static let box: CGFloat = 22

  // MARK: - Session（目标 1/5）

  func beginSession() {
    sessionActive = true
    locked = false
    ensureWindow()
    Logger.info("RedDot session begin", module: "Badge")
  }

  func endSession() {
    sessionActive = false
    locked = true
    hide()
    Logger.info("RedDot session end", module: "Badge")
  }

  /// 目标5：点击窗退出等——立即无点，本会话不再显示
  func lockRestOfSession() {
    locked = true
    hide()
    Logger.info("RedDot locked for rest of session", module: "Badge")
  }

  // MARK: - Display（目标 3：认出就必须看见）

  func show(cgFrame: CGRect, appKitMouse: CGPoint) {
    guard sessionActive, !locked else {
      hide()
      return
    }
    ensureWindow()
    guard let window else { return }

    let origin = placementOrigin(cgFrame: cgFrame, appKitMouse: appKitMouse)
    var place = CGRect(x: origin.x, y: origin.y, width: Self.box, height: Self.box)
    place = clampToScreens(place)
    if window.frame != place {
      window.setFrame(place, display: true)
    }
    window.orderFrontRegardless()
    view?.needsDisplay = true
    if let v = view, v.bounds.width > 1 {
      closeDotRect = CGRect(x: 3, y: v.bounds.maxY - 13, width: 10, height: 10)
    }
  }

  func hide() {
    window?.orderOut(nil)
    closeDotRect = .zero
  }

  /// 小窗原点：优先目标框左上（CG→AppKit），否则鼠标左上 12pt（保证可见）
  private func placementOrigin(cgFrame: CGRect, appKitMouse: CGPoint) -> CGPoint {
    let cgMouse = CGWindowHelpers.flippedPointToCG(appKitMouse)
    if cgFrame.width > 8, cgFrame.height > 8,
       cgFrame.insetBy(dx: -12, dy: -12).contains(cgMouse) {
      let app = CGWindowHelpers.cgRectToFlipped(cgFrame)
      return CGPoint(x: app.minX, y: app.maxY - Self.box)
    }
    return CGPoint(x: appKitMouse.x + 12, y: appKitMouse.y + 12)
  }

  private func clampToScreens(_ r: CGRect) -> CGRect {
    guard let vis = NSScreen.screens.map({ $0.visibleFrame }).first(where: { $0.intersects(r) })
      ?? NSScreen.main?.visibleFrame else { return r }
    var out = r
    if out.minX < vis.minX { out.origin.x = vis.minX }
    if out.maxX > vis.maxX { out.origin.x = vis.maxX - out.width }
    if out.minY < vis.minY { out.origin.y = vis.minY }
    if out.maxY > vis.maxY { out.origin.y = vis.maxY - out.height }
    return out
  }

  func hitCloseDot(cgEventLocation: CGPoint) -> Bool {
    guard let window, window.isVisible, closeDotRect.width > 1 else { return false }
    let appKitPoint = CGWindowHelpers.cgToFlipped(cgEventLocation)
    let local = CGPoint(x: appKitPoint.x - window.frame.origin.x,
                        y: appKitPoint.y - window.frame.origin.y)
    return closeDotRect.insetBy(dx: -6, dy: -6).contains(local)
  }

  // MARK: - Window

  private func ensureWindow() {
    guard window == nil else { return }
    let w = BorderlessBoxWindow(
      contentRect: NSRect(x: 0, y: 0, width: Self.box, height: Self.box),
      styleMask: .borderless, backing: .buffered, defer: false
    )
    w.isOpaque = false
    w.backgroundColor = .clear
    w.hasShadow = false
    // 多代理：35 会被 MC 压住；截图面板用 screenSaver 已验证可盖住
    w.level = .screenSaver
    w.ignoresMouseEvents = true
    w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
    w.sharingType = .readOnly
    w.animationBehavior = .none
    w.isReleasedWhenClosed = false
    w.isMovableByWindowBackground = false

    let v = DotView(frame: NSRect(x: 0, y: 0, width: Self.box, height: Self.box))
    v.autoresizingMask = [.width, .height]
    v.wantsLayer = true
    v.layer?.actions = [
      "bounds": NSNull(), "position": NSNull(),
      "backgroundColor": NSNull(), "opacity": NSNull(),
    ]
    w.contentView = v
    self.window = w
    self.view = v
    Logger.info("RedDot window created level=screenSaver", module: "Badge")
  }
}

/// setFrame 禁隐式动画
private final class BorderlessBoxWindow: NSWindow {
  override func setFrame(_ frameRect: NSRect, display flag: Bool) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    super.setFrame(frameRect, display: flag)
    CATransaction.commit()
  }
}

private final class DotView: NSView {
  override func draw(_ dirtyRect: NSRect) {
    super.draw(dirtyRect)
    guard let ctx = NSGraphicsContext.current?.cgContext else { return }
    let d: CGFloat = 10
    let rect = CGRect(x: 3, y: bounds.maxY - 13, width: d, height: d)
    ctx.addEllipse(in: rect.insetBy(dx: -1.5, dy: -1.5))
    ctx.setFillColor(CGColor(red: 0.1, green: 0.1, blue: 0.12, alpha: 0.85))
    ctx.fillPath()
    ctx.addEllipse(in: rect)
    ctx.setFillColor(CGColor(red: 1.0, green: 0.36, blue: 0.33, alpha: 1.0))
    ctx.fillPath()
  }
}
