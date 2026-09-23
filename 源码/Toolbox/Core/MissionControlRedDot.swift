import AppKit

/// 调度中心红点（关窗钮）— 显示层唯一入口
///
/// 产品目标（权威）：`文档/产品目标/MC红点与快捷键目标.md`
/// 1. 不开 MC = 0 功耗（本类不自建 Timer；仅会话期由宿主驱动）
/// 2. 识别由 DockAXInspector 负责（全部窗）
/// 3. 悬停有窗 → 必须看见左上角红点；无窗 → 无点
/// 4. 快捷键与红点共用同一 hover（宿主保证）
/// 5. 点击退出 → 立即无点且本会话锁死（lockRestOfSession）
///
/// 设计约束：**认出就必须看见**。frame 只要不盖住鼠标就改钉鼠标旁，
/// 禁止把红点画到屏幕另一处（旧框过期会导致「快捷键好使却没红点」）。
final class MissionControlRedDot {

  // MARK: - State

  /// 目标5：false = 本会话禁止显示（点击退出后）
  private(set) var locked = false
  /// 会话是否进行中（目标1 启停由宿主）
  private(set) var sessionActive = false

  private var window: NSWindow?
  private var view: DotView?
  /// 关窗钮在窗口本地的热区
  private(set) var closeDotRect: CGRect = .zero

  /// 关窗钮直径
  private static let dotSize: CGFloat = 10

  // MARK: - Session（目标 1/5）

  /// 开始 MC 会话：解锁红点
  func beginSession() {
    sessionActive = true
    locked = false
  }

  /// 结束 MC 会话：立即隐藏并锁死（下次 beginSession 才再亮）
  func endSession() {
    sessionActive = false
    locked = true
    hide()
  }

  /// 目标5：点击退出等——立即无点，本会话不再显示
  func lockRestOfSession() {
    locked = true
    hide()
  }

  // MARK: - Display（目标 3）

  /// 唯一显示入口。
  /// - Parameter cgFrame: 命中窗/缩略图框（CG 左上原点）
  /// - Parameter appKitMouse: 鼠标（AppKit），用于「框不对则钉鼠标旁」
  func show(cgFrame: CGRect, appKitMouse: CGPoint) {
    guard sessionActive, !locked else {
      hide()
      return
    }
    ensureWindow()

    let place = placementFrame(cgFrame: cgFrame, appKitMouse: appKitMouse)
    guard let window, let view else { return }

    if window.frame != place {
      window.setFrame(place, display: true)
    }
    // 认出就必须看见：无条件拉前 + 重绘
    window.orderFrontRegardless()
    view.needsDisplay = true
  }

  /// 立即隐藏（目标 3/5）
  func hide() {
    window?.orderOut(nil)
    closeDotRect = .zero
  }

  /// 计算放置矩形（AppKit）：框盖住鼠标则用框（角点=窗左上）；否则鼠标旁 36×36。
  private func placementFrame(cgFrame: CGRect, appKitMouse: CGPoint) -> CGRect {
    let cgMouse = CGWindowHelpers.flippedPointToCG(appKitMouse)
    let snap = cgFrame

    // 框有效且盖住鼠标 → 钉窗左上角
    if snap.width > 8, snap.height > 8, snap.insetBy(dx: -10, dy: -10).contains(cgMouse) {
      return CGWindowHelpers.cgRectToFlipped(snap)
    }
    // 否则钉鼠标旁（保证可见）；角点仍在矩形左上
    return CGRect(x: appKitMouse.x - 18, y: appKitMouse.y - 18, width: 36, height: 36)
  }

  /// 关窗钮是否命中（CG 事件坐标）
  func hitCloseDot(cgEventLocation: CGPoint) -> Bool {
    guard let window, window.isVisible else { return false }
    let appKitPoint = CGWindowHelpers.cgToFlipped(cgEventLocation)
    let local = CGPoint(x: appKitPoint.x - window.frame.origin.x,
                        y: appKitPoint.y - window.frame.origin.y)
    return closeDotRect.insetBy(dx: -6, dy: -6).contains(local)
  }

  // MARK: - Window

  private func ensureWindow() {
    guard window == nil else { return }
    let w = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
    w.isOpaque = false
    w.backgroundColor = .clear
    w.hasShadow = false
    w.level = NSWindow.Level(rawValue: 35)
    w.ignoresMouseEvents = true
    w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
    w.animationBehavior = .none
    w.isReleasedWhenClosed = false
    let v = DotView(frame: .zero)
    v.dotDiameter = Self.dotSize
    w.contentView = v
    self.window = w
    self.view = v
    v.onLayout = { [weak self] rect in
      self?.closeDotRect = rect
    }
  }
}

// MARK: - DotView

/// 只画左上角关窗红点（目标3：不要鼠标旁第二颗点）
private final class DotView: NSView {
  var dotDiameter: CGFloat = 10
  var onLayout: ((CGRect) -> Void)?

  override func draw(_ dirtyRect: NSRect) {
    super.draw(dirtyRect)
    guard let ctx = NSGraphicsContext.current?.cgContext else { return }
    let d = min(dotDiameter, max(4, min(bounds.width, bounds.height) * 0.35))
    let inset: CGFloat = 4
    let rect = CGRect(x: bounds.minX + inset, y: bounds.maxY - inset - d, width: d, height: d)
    closeDot = rect
    onLayout?(rect)

    ctx.addEllipse(in: rect.insetBy(dx: -1.5, dy: -1.5))
    ctx.setFillColor(CGColor(red: 0.1, green: 0.1, blue: 0.12, alpha: 0.8))
    ctx.fillPath()
    ctx.addEllipse(in: rect)
    ctx.setFillColor(CGColor(red: 1.0, green: 0.36, blue: 0.33, alpha: 1.0))
    ctx.fillPath()
  }

  private var closeDot: CGRect = .zero
}
