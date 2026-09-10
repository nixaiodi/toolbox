import AppKit

class WindowArrangementExecutor {

  struct SavedState {
    let position: CGPoint
    let size: CGSize
    let timestamp: Date
    /// 上次排列到的区段（0=左半屏 1=全屏 2=右半屏）。
    /// 撤销只在"再次 Snap 到同一区段"时生效（见 ArrangementUndoPolicy）。
    let zone: Int
  }

  private var savedStates: [Int: SavedState] = [:]
  private let savedStateTTL: TimeInterval = 120

  /// 惰性清理过期 saved states（无 timer，按需清理）
  private func pruneExpiredSavedStates() {
    let cutoff = Date().addingTimeInterval(-savedStateTTL)
    savedStates = savedStates.filter { $0.value.timestamp > cutoff }
  }

  /// 清除所有保存的状态（释放内存）
  func clearAllSavedStates() {
    savedStates.removeAll()
  }

  func arrangeWindow(axElement: AXUIElement, screen: NSScreen, zone: Int, windowID: CGWindowID?, pid: pid_t?) {
    let vf = screen.visibleFrame
    let targetFrame: NSRect

    switch zone {
    case 0:
      targetFrame = NSRect(x: vf.origin.x, y: vf.origin.y, width: vf.width / 2, height: vf.height)
    case 1:
      targetFrame = vf
    case 2:
      targetFrame = NSRect(x: vf.origin.x + vf.width / 2, y: vf.origin.y, width: vf.width / 2, height: vf.height)
    default:
      return
    }

    // P0-10：撤销键改用窗口生命周期内稳定的 CGWindowID。
    // 此前用 ObjectIdentifier(axElement).hashValue，但 AXUIElement 实例在每次拖拽手势中
    // 都经 AXUIElementCreateApplication 重建（Manager.identifyWindow），键值必然不同
    // → 恢复分支自交付起不可达，INTERACTIONS §4 承诺的「120s 内再次 Snap 即还原」从未生效。
    //
    // 2026-09-10 修正：撤销只在"同区段且未过期"时生效。原实现不记录区段，
    // 任何第二次 Snap 都被当成撤销——用户"拖到左线条再拖右线条"时第二次
    // 会被吞掉（实机日志 09:19 连续三次 zone=2 走 restored 分支）。
    let undoKey: Int? = windowID.map { Int($0) }

    if let key = undoKey, let saved = savedStates[key],
       ArrangementUndoPolicy.decide(
         savedZone: saved.zone, savedAt: saved.timestamp, now: Date(),
         requestedZone: zone, ttl: savedStateTTL
       ) == .undo {
      setAXPosition(axElement, position: saved.position)
      setAXSize(axElement, size: saved.size)
      savedStates.removeValue(forKey: key)
      Logger.info("Arrangement: undone (zone=\(zone) again) → restored pos=\(saved.position) size=\(saved.size)", module: "Arrangement")
      return
    }

    let currentPos = getAXPosition(axElement) ?? .zero
    let currentSize = getAXSize(axElement) ?? .zero
    if let key = undoKey {
      pruneExpiredSavedStates()
      if let existing = savedStates[key] {
        // 已有未过期的原始状态（说明这是"换区段"的第二次排列）：
        // 保留最初的位置与时间戳，只把区段更新为本次目标，
        // 这样"再拖回同一区段"仍可撤销到排列前状态。
        savedStates[key] = SavedState(position: existing.position, size: existing.size,
                                      timestamp: existing.timestamp, zone: zone)
        Logger.info("Arrangement: re-arrange zone=\(zone) (keeping undo state of original frame)", module: "Arrangement")
      } else {
        savedStates[key] = SavedState(position: currentPos, size: currentSize,
                                      timestamp: Date(), zone: zone)
      }
    } else {
      Logger.warning("Arrangement: no windowID, undo state not saved", module: "Arrangement")
    }

    let isPrimary = (screen == NSScreen.screens.first)
    let axPos: CGPoint
    if isPrimary {
      axPos = targetFrame.origin
    } else {
      let primaryScreenH = NSScreen.screens.first?.frame.height ?? 1080
      axPos = CGPoint(
        x: targetFrame.origin.x,
        y: primaryScreenH - targetFrame.origin.y - targetFrame.size.height
      )
    }

    Logger.info("Arrangement: target=\(targetFrame) axPos=\(axPos) isPrimary=\(isPrimary) screen='\(screen.localizedName)'", module: "Arrangement")

    setAXPosition(axElement, position: axPos)
    setAXSize(axElement, size: targetFrame.size)

    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
      guard let self = self else { return }
      let axPos = self.getAXPosition(axElement)
      let axSize = self.getAXSize(axElement)

      var cgAppKitRect: NSRect?
      var cgDebugInfo = "nil"
      if let targetPid = pid, let list = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] {
        var bestArea: CGFloat = 0
        var matchCount = 0
        for w in list {
          guard let wPid = CGWindowHelpers.parsePID(from: w),
                wPid == targetPid,
                let cgBounds = CGWindowHelpers.parseBounds(from: w) else { continue }
          let layer = CGWindowHelpers.parseLayer(from: w)
          guard layer == 0 else { continue }
          matchCount += 1
          let area = cgBounds.width * cgBounds.height
          if area > bestArea {
            bestArea = area
            cgAppKitRect = CGWindowHelpers.cgRectToFlipped(cgBounds)
          }
        }
        cgDebugInfo = "pid=\(targetPid) matches=\(matchCount) total=\(list.count)"
      } else {
        cgDebugInfo = "pid=\(pid.map { String($0) } ?? "nil") no_list=\(pid == nil)"
      }

      Logger.info("Arrangement: AX pos=\(axPos ?? .zero) size=(\(Int(axSize?.width ?? 0)),\(Int(axSize?.height ?? 0))) CG=\(cgAppKitRect.map { "(\(Int($0.origin.x)),\(Int($0.origin.y)),\(Int($0.width)),\(Int($0.height)))" } ?? "nil") debug=\(cgDebugInfo)", module: "Arrangement")
    }
  }

  private func getAXPosition(_ element: AXUIElement) -> CGPoint? {
    var ref: AnyObject?
    guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &ref) == .success else { return nil }
    return AXValueHelpers.point(from: ref)
  }

  private func getAXSize(_ element: AXUIElement) -> CGSize? {
    var ref: AnyObject?
    guard AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &ref) == .success else { return nil }
    return AXValueHelpers.size(from: ref)
  }

  private func setAXPosition(_ element: AXUIElement, position: CGPoint) {
    var pos = position
    if let value = AXValueCreate(.cgPoint, &pos) {
      AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, value)
    }
  }

  private func setAXSize(_ element: AXUIElement, size: CGSize) {
    var s = size
    if let value = AXValueCreate(.cgSize, &s) {
      AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, value)
    }
  }
}
