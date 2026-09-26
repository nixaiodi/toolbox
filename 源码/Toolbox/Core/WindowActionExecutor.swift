import AppKit
import ApplicationServices

class WindowActionExecutor {

  /// 窗口布局可能已变化（关闭/最小化/退出后 macOS 27 会重排剩余缩略图）。
  /// AppDelegate 据此失效 DockAXInspector 缓存，迫使下一次 hover 重新遍历。
  var onWindowLayoutChanged: (() -> Void)?

  private func notifyLayoutChanged() {
    // 延迟 0.35s：等 MC 重排动画开始后再失效，避免抓到中间帧
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
      self?.onWindowLayoutChanged?()
    }
  }

  func quitApplication(pid: pid_t) {
    guard let app = NSRunningApplication(processIdentifier: pid) else {
      Logger.warning("Cannot find running application with PID: \(pid)", module: "ActionExec")
      return
    }
    let appName = app.localizedName ?? "PID:\(pid)"
    // 级别1：礼貌请求退出
    app.terminate()
    Logger.info("Sent quit signal to application: \(appName)", module: "ActionExec")

    // 级别2：1.2s 后仍活着 → Apple Event 走应用自身退出流程
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
      guard let a = NSRunningApplication(processIdentifier: pid), !a.isTerminated else { return }
      Logger.info("Quit level2 → Apple Event: \(appName)", module: "ActionExec")
      self?.sendQuitAppleEvent(app: a)
      // 级别3：再 1.2s 仍活着 → 强制结束（未保存内容会丢）
      DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
        guard let b = NSRunningApplication(processIdentifier: pid), !b.isTerminated else { return }
        Logger.info("Quit level3 → force terminate: \(appName)", module: "ActionExec")
        b.forceTerminate()
      }
    }
    notifyLayoutChanged()
  }

  /// 级别2：Apple Event 退出（等价「应用菜单 → 退出」）
  private func sendQuitAppleEvent(app: NSRunningApplication) {
    guard let bundleID = app.bundleIdentifier else {
      app.terminate()
      return
    }
    let script = NSAppleScript(source: "tell application id \"\(bundleID)\" to quit")
    var error: NSDictionary?
    script?.executeAndReturnError(&error)
    if let e = error {
      Logger.warning("Apple Event quit failed: \(e)", module: "ActionExec")
    }
  }

  func closeWindow(pid: pid_t, windowID: CGWindowID, windowName: String?, bounds: CGRect, axElement: AXUIElement?) {
    // macOS 27：关闭后剩余缩略图重排，必须通知失效缓存
    // 只在成功发出关闭动作时通知（见 pressCloseButton），失败路径不触发
    Logger.info("closeWindow: PID=\(pid), WID=\(windowID), bounds=\(bounds), name=\(windowName ?? "nil")", module: "ActionExec")

    guard pid > 0 else {
      Logger.warning("No valid PID, cannot close window", module: "ActionExec")
      return
    }

    let axApp = AXUIElementCreateApplication(pid)
    var windowsRef: AnyObject?
    let result = AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsRef)
    guard result == .success, let windowList = windowsRef as? [AXUIElement], !windowList.isEmpty else {
      Logger.warning("No AX windows found for PID: \(pid)", module: "ActionExec")
      return
    }

    if windowList.count == 1 {
      pressCloseButton(for: windowList[0])
      Logger.info("✅ Closed single window for PID: \(pid)", module: "ActionExec")
      return
    }

    struct AXWindowInfo {
      let element: AXUIElement
      let title: String
      let position: CGPoint
      let size: CGSize
    }

    var windowInfos: [AXWindowInfo] = []
    for w in windowList {
      var titleRef: AnyObject?
      AXUIElementCopyAttributeValue(w, kAXTitleAttribute as CFString, &titleRef)
      let title = titleRef as? String ?? ""

      var posRef: AnyObject?
      AXUIElementCopyAttributeValue(w, kAXPositionAttribute as CFString, &posRef)
      // 读不到坐标时用 .zero：该窗口不会命中坐标/比例匹配，但仍可参与标题匹配
      let pos = AXValueHelpers.point(from: posRef) ?? .zero

      var sizeRef: AnyObject?
      AXUIElementCopyAttributeValue(w, kAXSizeAttribute as CFString, &sizeRef)
      let size = AXValueHelpers.size(from: sizeRef) ?? .zero

      windowInfos.append(AXWindowInfo(element: w, title: title, position: pos, size: size))
      Logger.debug("  AX Win: title='\(title)' pos=(\(Int(pos.x)),\(Int(pos.y))) size=(\(Int(size.width)),\(Int(size.height))) aspect=\(String(format: "%.2f", size.width / max(size.height, 1)))", module: "ActionExec")
    }

    let thumbAspect = bounds.width / max(bounds.height, 1)

    // MARK: Helper - 宽高比相似判断（容差 0.3）

    func hasSimilarAspectRatio(_ info: AXWindowInfo) -> Bool {
      let winAspect = info.size.width / max(info.size.height, 1)
      return abs(winAspect - thumbAspect) < 0.3
    }

    // === 策略 0（最优）：CGWindowID 精确定位 ===
    // 通过 windowID 从 CGWindowList 获取目标窗口的真实坐标和尺寸，
    // 然后精确匹配 AXWindow。不依赖 title 或宽高比，精度最高。
    // 注意：CGWindow 坐标是左上角原点(Y向下)，AX 坐标是左下角原点(Y向上)，需要转换

    if windowID > 0,
       let windowInfoList = CGWindowHelpers.getCachedWindowList() {

      var targetBounds: CGRect?
      for w in windowInfoList {
        if let wid = CGWindowHelpers.parseWindowID(from: w), wid == windowID,
           let b = CGWindowHelpers.parseBounds(from: w) {
          targetBounds = b
          break
        }
      }

      if let tb = targetBounds {
        // 将 CGWindow 坐标转换为 AppKit 坐标以便与 AX 窗口位置比较
        let flippedOrigin = CGWindowHelpers.cgToFlipped(tb.origin)
        Logger.debug("  CGWin target: CG pos=(\(Int(tb.origin.x)),\(Int(tb.origin.y))) size=(\(Int(tb.width)),\(Int(tb.height))) -> AppKit pos=(\(Int(flippedOrigin.x)),\(Int(flippedOrigin.y)))", module: "ActionExec")

        let tolerance: CGFloat = 10
        if let match = windowInfos.first(where: { axw in
          abs(axw.position.x - flippedOrigin.x) < tolerance &&
          abs(axw.position.y - flippedOrigin.y) < tolerance &&
          abs(axw.size.width - tb.width) < tolerance &&
          abs(axw.size.height - tb.height) < tolerance
        }) {
          pressCloseButton(for: match.element)
          Logger.info("✅ Closed by CGWindowID position match: WID=\(windowID), title='\(match.title)'", module: "ActionExec")
          return
        }

        // 坐标转换后仍未匹配，可能因为多显示器坐标偏移，仅用 size 匹配
        let sizeMatches = windowInfos.filter { axw in
          abs(axw.size.width - tb.width) < tolerance &&
          abs(axw.size.height - tb.height) < tolerance
        }
        if sizeMatches.count == 1 {
          pressCloseButton(for: sizeMatches[0].element)
          Logger.info("✅ Closed by CGWindowID size-only match: WID=\(windowID), title='\(sizeMatches[0].title)'", module: "ActionExec")
          return
        }

        Logger.debug("  CGWindowID position match failed for WID=\(windowID) (size matches: \(sizeMatches.count))", module: "ActionExec")
      }
    }

    // === 策略 1：windowName 精确匹配 AXWindow title ===

    if let windowName = windowName, !windowName.isEmpty {
      let named = windowInfos.filter { $0.title == windowName }
      if named.count == 1 {
        pressCloseButton(for: named[0].element)
        Logger.info("✅ Closed by AX title match: '\(windowName)'", module: "ActionExec")
        return
      }
      if named.count > 1, let best = named.min(by: {
        let aspectA = $0.size.width / max($0.size.height, 1)
        let aspectB = $1.size.width / max($1.size.height, 1)
        return abs(aspectA - thumbAspect) < abs(aspectB - thumbAspect)
      }) {
        pressCloseButton(for: best.element)
        Logger.info("✅ Closed by AX title+aspect match: '\(windowName)'", module: "ActionExec")
        return
      }

      // === 策略 1.5：windowName 子串包含匹配 ===
      // 处理 Chrome 等应用在 AXTitle 中追加应用名的情况
      // 例如 windowName="道一云" vs AXTitle="道一云 - Google Chrome（无痕）"
      let substringMatches = windowInfos.filter { axw in
        guard !axw.title.isEmpty else { return false }
        return axw.title.contains(windowName) || windowName.contains(axw.title)
      }
      if substringMatches.count == 1 {
        pressCloseButton(for: substringMatches[0].element)
        Logger.info("✅ Closed by AX title substring match: '\(windowName)' -> '\(substringMatches[0].title)'", module: "ActionExec")
        return
      }
      if substringMatches.count > 1, let best = substringMatches.min(by: {
        let aspectA = $0.size.width / max($0.size.height, 1)
        let aspectB = $1.size.width / max($1.size.height, 1)
        return abs(aspectA - thumbAspect) < abs(aspectB - thumbAspect)
      }) {
        pressCloseButton(for: best.element)
        Logger.info("✅ Closed by AX title substring+aspect match: '\(windowName)' -> '\(best.title)'", module: "ActionExec")
        return
      }
    }

    // === 策略 2：过滤超大背景窗口后，用宽高比匹配 ===
    // 过滤掉 Finder 桌面背景层等超大窗口（>3000px），避免误关

    let reasonableWindows = windowInfos.filter {
      $0.size.width < 3000 && $0.size.height < 2000
    }

    // 在合理尺寸窗口中，按宽高比匹配最接近的窗口
    let aspectMatches = reasonableWindows.filter(hasSimilarAspectRatio)

    if aspectMatches.count == 1 {
      pressCloseButton(for: aspectMatches[0].element)
      Logger.info("✅ Closed by aspect ratio: '\(aspectMatches[0].title)' size=(\(Int(aspectMatches[0].size.width)),\(Int(aspectMatches[0].size.height)))", module: "ActionExec")
      return
    }

    if aspectMatches.count > 1 {
      // 多个宽高比相似的窗口 → 优先选空标题窗口（通常是子窗口/预览窗口）
      let emptyTitleMatches = aspectMatches.filter { $0.title.isEmpty }
      if emptyTitleMatches.count == 1 {
        pressCloseButton(for: emptyTitleMatches[0].element)
        Logger.info("✅ Closed empty-title window by aspect: size=(\(Int(emptyTitleMatches[0].size.width)),\(Int(emptyTitleMatches[0].size.height)))", module: "ActionExec")
        return
      }

      // 多个空标题窗口都有相似宽高比 → 选宽高比最接近的
      if let best = emptyTitleMatches.min(by: {
        let aspectA = $0.size.width / max($0.size.height, 1)
        let aspectB = $1.size.width / max($1.size.height, 1)
        return abs(aspectA - thumbAspect) < abs(aspectB - thumbAspect)
      }), !emptyTitleMatches.isEmpty {
        pressCloseButton(for: best.element)
        Logger.info("✅ Closed best-aspect empty-title window: size=(\(Int(best.size.width)),\(Int(best.size.height)))", module: "ActionExec")
        return
      }

      // 没有空标题窗口 → 选宽高比最接近的
      if let best = aspectMatches.min(by: {
        let aspectA = $0.size.width / max($0.size.height, 1)
        let aspectB = $1.size.width / max($1.size.height, 1)
        return abs(aspectA - thumbAspect) < abs(aspectB - thumbAspect)
      }) {
        pressCloseButton(for: best.element)
        Logger.info("✅ Closed best-aspect window: '\(best.title)' size=(\(Int(best.size.width)),\(Int(best.size.height)))", module: "ActionExec")
        return
      }
    }

    // === 策略 3：最终回退 — 从所有合理窗口中选宽高比最接近的 ===

    if let best = reasonableWindows.min(by: {
      let aspectA = $0.size.width / max($0.size.height, 1)
      let aspectB = $1.size.width / max($1.size.height, 1)
      return abs(aspectA - thumbAspect) < abs(aspectB - thumbAspect)
    }) {
      pressCloseButton(for: best.element)
      Logger.info("✅ Closed by fallback aspect match: '\(best.title)' size=(\(Int(best.size.width)),\(Int(best.size.height)))", module: "ActionExec")
      return
    }

    Logger.warning("❌ All strategies failed for PID: \(pid)", module: "ActionExec")
  }

  @discardableResult
  private func pressCloseButton(for window: AXUIElement) -> Bool {
    var closeButton: AnyObject?
    let closeResult = AXUIElementCopyAttributeValue(window, kAXCloseButtonAttribute as CFString, &closeButton)
    if closeResult == .success, let btnElement = AXValueHelpers.element(from: closeButton) {
      AXUIElementPerformAction(btnElement, kAXPressAction as CFString)
      Logger.info("AXUIElement: Pressed close button", module: "ActionExec")
      notifyLayoutChanged()
      return true
    }
    return false
  }

  // MARK: - Minimize

  func minimizeWindow(pid: pid_t, windowID: CGWindowID, windowName: String?, bounds: CGRect, axElement: AXUIElement?) {
    Logger.info("minimizeWindow: PID=\(pid), WID=\(windowID), name=\(windowName ?? "nil")", module: "ActionExec")
    guard pid > 0 else { return }
    if let winElement = findAXWindow(pid: pid, windowID: windowID, windowName: windowName, bounds: bounds) {
      if pressButton(for: winElement, attribute: kAXMinimizeButtonAttribute, actionName: "minimize") {
        notifyLayoutChanged()
      }
    }
  }

  // MARK: - Maximize (Zoom / Fill)

  func maximizeWindow(pid: pid_t, windowID: CGWindowID, windowName: String?, bounds: CGRect, axElement: AXUIElement?) {
    Logger.info("maximizeWindow: PID=\(pid), WID=\(windowID), name=\(windowName ?? "nil")", module: "ActionExec")
    guard pid > 0 else { return }
    if let winElement = findAXWindow(pid: pid, windowID: windowID, windowName: windowName, bounds: bounds) {
      if pressButton(for: winElement, attribute: kAXZoomButtonAttribute, actionName: "zoom/maximize") {
        notifyLayoutChanged()
      }
    }
  }

  // MARK: - Shared Helpers

  /// 按窗口上的 AX 按钮（close / minimize / zoom）
  @discardableResult
  private func pressButton(for window: AXUIElement, attribute: String, actionName: String) -> Bool {
    var buttonRef: AnyObject?
    let result = AXUIElementCopyAttributeValue(window, attribute as CFString, &buttonRef)
    if result == .success, let btnElement = AXValueHelpers.element(from: buttonRef) {
      AXUIElementPerformAction(btnElement, kAXPressAction as CFString)
      Logger.info("AXUIElement: Pressed \(actionName) button", module: "ActionExec")
      return true
    }
    Logger.warning("AXUIElement: No \(actionName) button found", module: "ActionExec")
    return false
  }

  /// 在应用的 AX 窗口列表中找到匹配缩略图的目标窗口
  /// 复用 closeWindow 的匹配策略（精简版：CGWindowID 坐标匹配 → title 匹配 → aspect 匹配）
  private func findAXWindow(pid: pid_t, windowID: CGWindowID, windowName: String?, bounds: CGRect) -> AXUIElement? {
    let axApp = AXUIElementCreateApplication(pid)
    var windowsRef: AnyObject?
    let result = AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsRef)
    guard result == .success, let windowList = windowsRef as? [AXUIElement], !windowList.isEmpty else {
      Logger.warning("No AX windows found for PID: \(pid)", module: "ActionExec")
      return nil
    }

    if windowList.count == 1 { return windowList[0] }

    // 收集窗口信息
    struct AXWinInfo { let element: AXUIElement; let title: String; let position: CGPoint; let size: CGSize }
    var infos: [AXWinInfo] = []
    for w in windowList {
      var titleRef: AnyObject?
      AXUIElementCopyAttributeValue(w, kAXTitleAttribute as CFString, &titleRef)
      var posRef: AnyObject?
      AXUIElementCopyAttributeValue(w, kAXPositionAttribute as CFString, &posRef)
      var sizeRef: AnyObject?
      AXUIElementCopyAttributeValue(w, kAXSizeAttribute as CFString, &sizeRef)
      // 读不到坐标/尺寸时用 .zero：该窗口不会命中坐标/比例匹配，但仍可参与标题匹配
      let pos = AXValueHelpers.point(from: posRef) ?? .zero
      let size = AXValueHelpers.size(from: sizeRef) ?? .zero
      infos.append(AXWinInfo(element: w, title: titleRef as? String ?? "", position: pos, size: size))
    }

    let thumbAspect = bounds.width / max(bounds.height, 1)
    let tolerance: CGFloat = 10

    // 策略 0：CGWindowID 坐标匹配
    if windowID > 0,
       let cgList = CGWindowHelpers.getCachedWindowList() {
      for w in cgList {
        if let wid = CGWindowHelpers.parseWindowID(from: w), wid == windowID,
           let b = CGWindowHelpers.parseBounds(from: w) {
          let flipped = CGWindowHelpers.cgToFlipped(b.origin)
          if let match = infos.first(where: {
            abs($0.position.x - flipped.x) < tolerance && abs($0.position.y - flipped.y) < tolerance &&
            abs($0.size.width - b.width) < tolerance && abs($0.size.height - b.height) < tolerance
          }) { return match.element }
          if let match = infos.first(where: {
            abs($0.size.width - b.width) < tolerance && abs($0.size.height - b.height) < tolerance
          }) { return match.element }
        }
      }
    }

    // 策略 1：title 精确匹配
    if let name = windowName, !name.isEmpty {
      let named = infos.filter { $0.title == name }
      if named.count == 1 { return named[0].element }
      if named.count > 1, let best = named.min(by: {
        abs($0.size.width / max($0.size.height, 1) - thumbAspect) <
        abs($1.size.width / max($1.size.height, 1) - thumbAspect)
      }) { return best.element }
    }

    // 策略 2：aspect 匹配
    let reasonable = infos.filter { $0.size.width < 3000 && $0.size.height < 2000 }
    if let best = reasonable.min(by: {
      abs($0.size.width / max($0.size.height, 1) - thumbAspect) <
      abs($1.size.width / max($1.size.height, 1) - thumbAspect)
    }) { return best.element }

    return nil
  }
}
