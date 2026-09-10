import AppKit

class ArrangementOverlayWindow: NSWindow {

  var snapLayoutsView: SnapLayoutsOverlayView? {
    return contentView as? SnapLayoutsOverlayView
  }

  convenience init() {
    self.init(
      contentRect: .zero,
      styleMask: .borderless,
      backing: .buffered,
      defer: false
    )
  }

  override init(
    contentRect: NSRect,
    styleMask style: NSWindow.StyleMask,
    backing backingStoreType: NSWindow.BackingStoreType,
    defer flag: Bool
  ) {
    super.init(contentRect: contentRect, styleMask: style, backing: backingStoreType, defer: flag)
    isOpaque = false
    backgroundColor = .clear
    // 关掉窗口自身阴影（2026-09-10 问题1）：透明窗口上，WindowServer 会按窗口
    // alpha 形状投出一圈**中性灰**的硬边阴影，套在胶囊外面就是用户看到的"毛边"
    // （实测像素：灰环 RGB≈175,177,179，而我们的辉光是蓝色系）。
    // 项目里其余 9 个透明覆盖窗全部 hasShadow = false，这里是唯一的例外。
    // 立体感由 SnapLayoutsOverlayView 自己绘制的蓝色辉光提供。
    hasShadow = false
    level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.floatingWindow)) + 1)
    ignoresMouseEvents = true
    collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    isMovableByWindowBackground = false
    styleMask = .borderless

    let view = SnapLayoutsOverlayView(frame: .zero)
    view.autoresizingMask = [.width, .height]
    contentView = view
  }
}
