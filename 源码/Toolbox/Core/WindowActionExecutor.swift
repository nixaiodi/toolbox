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

    // === 策略 -1（最高优先，MDI-1/S2）：悬停识别直接给出的 AX 元素 ===
    // 悬停那条链路（WindowHoverTracker.makeHoverWindow → HoverWindow.axElement →
    // KeyboardInterceptor）携带的元素**就是红点当次识别用的那个元素**，与红点
    // 同源。目标 4「同一次识别不得分叉」：先按它关，不做任何重新枚举/反查。
    // 注意它排在策略 0 之前——同源元素优先于一切重新解析。
    // 失败（元素无 close 按钮 / 已是陈旧节点）时不在此处 return，继续走下面
    // 有唯一性判据的策略；但**绝不**落到歧义的宽高比猜测（见策略 2/3 收窄）。
    if let axElement {
      if pressCloseButton(for: axElement) {
        Logger.info("✅ Closed by hover axElement (same recognition as red dot): PID=\(pid), WID=\(windowID), name=\(windowName ?? "nil")", module: "ActionExec")
        return
      }
      Logger.info("Hover axElement unusable (no close button) — falling back to unambiguous strategies only. PID=\(pid), WID=\(windowID)", module: "ActionExec")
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

    // === 策略 2（收窄，MDI-1/S2）：仅当「该 PID 只剩唯一一个合理尺寸窗口」才关 ===
    // 旧实现（v2.1.2 起）在这里做宽高比近似反查（容差 0.3）+ 多命中优先空标题，
    // 是 S2-b「拦截日志写 A、执行日志按宽高比反查出 B」的兜底来源。
    // test-mdi1 反证：4/4 兜底命中的宽高比与缩略图逐一相符，故不能断言历史已关错窗
    //（缩略图保持宽高比，相等是「同一窗」的强信号，只是弱证据）。但真歧义确实存在：
    // 测试快照 48% 含两个同宽高比窗口，此时按宽高比挑一个 = 掷骰子。
    // 故不再做「近似猜测」：只有唯一候选（无歧义）才动手；有歧义则放弃执行并记
    // 可判读日志。**不改成「永远不执行」**——那会让 ⌘W 无反应，比关错窗体验更差；
    // 且有了前面的策略 -1，MC 正常路径不会走到这里，走到这里即已属异常需留证。
    let reasonableWindows = windowInfos.filter {
      $0.size.width < 3000 && $0.size.height < 2000
    }

    if reasonableWindows.count == 1 {
      let only = reasonableWindows[0]
      pressCloseButton(for: only.element)
      Logger.info("✅ Closed by unique reasonable-size candidate (1 of \(windowInfos.count) AX windows, aspect=\(String(format: "%.3f", only.size.width / max(only.size.height, 1))) vs thumb=\(String(format: "%.3f", thumbAspect))): '\(only.title)' size=(\(Int(only.size.width)),\(Int(only.size.height)))", module: "ActionExec")
      return
    }

    if reasonableWindows.count > 1 {
      // 如实记录候选数与决策依据（Lead 要求）：将来真出关错窗，取证可直接判读
      let candidateAspects = reasonableWindows
        .map { String(format: "%.3f", $0.size.width / max($0.size.height, 1)) }
        .joined(separator: ",")
      Logger.warning("❌ close aborted — ambiguous aspect candidates (\(reasonableWindows.count) of \(windowInfos.count) AX windows, aspects=[\(candidateAspects)] vs thumb=\(String(format: "%.3f", thumbAspect))) for PID \(pid), hover axElement unusable. Refusing aspect-ratio guessing (S2-b).", module: "ActionExec")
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
