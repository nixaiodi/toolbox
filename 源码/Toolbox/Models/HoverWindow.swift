import CoreGraphics
import ApplicationServices

struct HoverWindow: Equatable {
  let pid: pid_t
  let windowID: CGWindowID
  let ownerName: String
  let windowName: String?
  let bounds: CGRect
  let bundleIdentifier: String?
  let axElement: AXUIElement?
  var isDocked: Bool = false

  static func == (lhs: HoverWindow, rhs: HoverWindow) -> Bool {
    return lhs.pid == rhs.pid &&
           lhs.windowID == rhs.windowID &&
           lhs.ownerName == rhs.ownerName &&
           lhs.windowName == rhs.windowName &&
           lhs.bounds == rhs.bounds &&
           lhs.isDocked == rhs.isDocked
  }
}