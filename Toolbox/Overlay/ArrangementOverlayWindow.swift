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
    hasShadow = true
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
