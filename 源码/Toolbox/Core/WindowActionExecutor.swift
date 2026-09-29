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

    // === 策略 -1：悬停携带的 AX 元素（直接尝试）===
    // ⚠ 2026-09-29 更正（MDI-1b）：此处原先宣称「等同源元素直接关」，实测证伪。
    // 悬停链路（WindowHoverTracker.makeHoverWindow → HoverWindow.axElement）里的
    // axElement 是 **Dock 的 MC 缩略图节点**（DockAXInspector 只收
    // AXButton/AXImage/AXGroup，见 DockAXInspector:1394），它**结构上没有也不会有**
    // kAXCloseButtonAttribute → 30/30 次都走「unusable」分支，此策略从未成功过一次。
    // 保留它（成本一次 AX 读，且吸附窗路径 dockedWindowResolver 可能给真窗元素），
    // 但**不再把它当作主路径**；真正可靠的身份是 windowID（见策略 -0.5）。
    if let axElement {
      if pressCloseButton(for: axElement) {
        Logger.info("✅ Closed by hover axElement (same recognition as red dot): PID=\(pid), WID=\(windowID), name='\(windowName ?? "nil")'", module: "ActionExec")
        return
      }
      // 评审指出：删掉旧日志后本策略失败变完全静默，可观测性倒退（无法发现它再次变成
      // 死路）。故保留一条 INFO——但措辞如实：对 Dock 缩略图节点而言这是**预期**行为。
      Logger.info("Hover axElement has no pressable close button (expected for Dock MC thumbnail node) — PID=\(pid), WID=\(windowID)", module: "ActionExec")
    }

    let axApp = AXUIElementCreateApplication(pid)
    var windowsRef: AnyObject?
    let result = AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsRef)
    guard result == .success, let windowList = windowsRef as? [AXUIElement], !windowList.isEmpty else {
      Logger.warning("No AX windows found for PID: \(pid)", module: "ActionExec")
      return
    }

    // ⚠ 评审后调整（P0-3）：原「单窗短路」在此处**先于**身份最硬的策略 -0.5 执行，
    // 等于「最硬的判据排在无条件猜测之后」——若悬停把 pid 归属错了（与 F13 错配同源），
    // 这里会一击关掉那个 pid 的唯一窗口且不做任何校验。现改为**延后**到策略 -0.5 之后
    //（见下方），让 windowID 精确对号先有机会；仍保留该兜底（单窗场景它几乎总是对的）。
    let singleWindowShortcut = windowList.count == 1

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

    // === 策略 -0.5（MDI-1b/B）：用 windowID 反查 AX 窗口元素，精确对号 ===
    // 身份最硬的判据：windowID（CGWindowID）由悬停链路给出，把它反查回 AX 窗口即可。
    // ✅ 2026-09-29 真机实证（推翻 F14 的过度概括）：F14 记载 `_AXUIElementGetWindow`
    // 在 macOS 27「整个 MC 期间对所有节点一律失败」，但那说的是 **Dock 的 MC 缩略图
    // 节点**；对 `AXUIElementCreateApplication(pid)` 返回的**应用真窗元素**，该桥在
    // MC 期是可用的。11:49:42 / 11:49:44 两次真机 ⌘W（MC 活跃，11 条 expose=true）
    // 均由此策略命中并**关对**（WID 91694 与 91145 在关闭后于全日志再未出现）。
    // 故本策略是**当前实际生效的主路径**，不是「多半不命中的加固」。
    // 安全阀：wid 命中后仍要求该窗宽高比与缩略图相容（相对差 < 0.25），因为悬停链路
    // 的启发式兜底**可能给出本 app 内错误的 wid**（→ DockAXInspector 便笺 wid=81233
    // 曾出现在 ≥6 个槽位），而 wid 相等本身不含 owner/几何校验。
    if windowID > 0 {
      for w in windowList {
        var wid: CGWindowID = 0
        if _AXUIElementGetWindow(w, &wid) == .success, wid == windowID {
          var sizeRef: AnyObject?
          AXUIElementCopyAttributeValue(w, kAXSizeAttribute as CFString, &sizeRef)
          let winSize = AXValueHelpers.size(from: sizeRef) ?? .zero
          let winAspect = winSize.width / max(winSize.height, 1)
          let relDiff = abs(winAspect - thumbAspect) / max(thumbAspect, 0.01)
          if topLevelSizeIsPlausible(winSize), relDiff < 0.25 {
            if pressCloseButton(for: w) {
              Logger.info("✅ Closed by AX-windowID exact match (_AXUIElementGetWindow): WID=\(windowID), PID=\(pid), name='\(windowName ?? "nil")', aspect=\(String(format: "%.3f", winAspect)) vs thumb=\(String(format: "%.3f", thumbAspect))", module: "ActionExec")
            } else {
              Logger.warning("❌ AX-windowID matched WID=\(windowID) but close button press FAILED — window not closed", module: "ActionExec")
            }
            return
          }
          Logger.warning("❌ AX-windowID matched WID=\(windowID) but aspect incompatible (win=\(String(format: "%.3f", winAspect)) vs thumb=\(String(format: "%.3f", thumbAspect)), relDiff=\(String(format: "%.3f", relDiff))) or implausible size — refusing (possible wrong wid from hover heuristic)", module: "ActionExec")
          return
        }
      }
      Logger.info("AX-windowID exact match missed for WID=\(windowID) (\(windowList.count) AX windows) — falling back to coordinate/title/aspect", module: "ActionExec")
    }

    // === 单窗短路（延后至此，见上方 P0-3 说明）===
    // 分两种情况，区别是「身份是否矛盾」：
    //  1) windowID == 0（悬停未能解析出 wid）→ 无身份可比，单窗场景关它是对的选择。
    //  2) windowID > 0 但策略 -0.5 未在本 pid 的窗口列表里找到它 → **身份矛盾**
    //     （wid 不属于该 pid，很可能 pid 被悬停链路归属错了，与 F13 错配同源）。
    //     此时若还按「只有一窗就关」执行，就是拿最硬判据的失败去换一次无条件关闭。
    //     故拒绝并留证，不再关窗——「关不掉」远优于「关错窗（丢数据）」。
    if singleWindowShortcut {
      if windowID == 0 {
        if pressCloseButton(for: windowList[0]) {
          Logger.info("✅ Closed single window for PID: \(pid) (no wid resolved)", module: "ActionExec")
        } else {
          Logger.warning("❌ Single window for PID \(pid) has no pressable close button — window not closed", module: "ActionExec")
        }
      } else {
        Logger.warning("❌ Single-window fallback REFUSED — identity contradiction: WID=\(windowID) not found among PID \(pid)'s AX windows (possible wrong pid/wid from hover heuristic). Not closing.", module: "ActionExec")
      }
      return
    }

    // === 策略 0（最优）：CGWindowID 精确定位 ===
    // 通过 windowID 从 CGWindowList 获取目标窗口的真实坐标和尺寸，
    // 然后精确匹配 AXWindow。不依赖 title 或宽高比，精度最高。
    // ⚠ 已作废的旧说法（留此注以防回退）：曾写「CGWindow 坐标左上角原点、AX 坐标
    // 左下角原点，需要转换」。**实测为假**：AX position 与 CGWindow bounds.origin 同系
    //（见下方 2026-09-29 实证），据此做翻转正是本 bug 的根因。切勿再加回翻转。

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
        // ⚠ 2026-09-29 实证更正（MDI-1b，本机 probe 6/6 窗口验证）：
        // **AX position 与 CGWindow bounds.origin 是同一坐标系（左上角原点 Y 向下），
        // 无需任何翻转。** probe 输出逐窗完全相等，例如
        //   AX pos=(58,38)  CG pos=(58,38)   size 也完全相等
        // 而旧实现做了翻转（y' = zeroY - y），得到 1074 而非 38 → **永远对不上**，
        // 这正是策略 0 从未成功过一次的真正原因（旧代码该分支还只记 debug，
        // Release 下无痕，故长期未被发现）。此处改为直接比较，不做翻转。
        // 保留「矩形翻转/点翻转」作为**最后**的兼容试探，但仅在直接比较无命中时，
        // 且要求该约定下**唯一**命中才采用，避免两种约定各命中不同窗口造成歧义。
        let tolerance: CGFloat = 10
        let directMatch = windowInfos.first { axw in
          abs(axw.size.width - tb.width) < tolerance &&
          abs(axw.size.height - tb.height) < tolerance &&
          abs(axw.position.x - tb.origin.x) < tolerance &&
          abs(axw.position.y - tb.origin.y) < tolerance
        }
        let match = directMatch

        // ❌ 2026-09-29 评审后删除「rect-flip / point-flip 兼容试探」：
        // probe 已证 AX 与 CG 同系（无需翻转），进入翻转分支通常意味着「这根本不是一个
        // 窗」；此时若某个**别的**窗恰好落入翻转坐标 ±10pt 且唯一命中，就会被误关
        //（唯一性只排除歧义，不排除「唯一但错」）。故不再做翻转猜测。

        if let match {
          if pressCloseButton(for: match.element) {
            Logger.info("✅ Closed by CGWindowID position match (direct): WID=\(windowID), title='\(match.title)'", module: "ActionExec")
          } else {
            Logger.warning("❌ CGWindowID position matched WID=\(windowID) ('\(match.title)') but close button press FAILED — window not closed", module: "ActionExec")
          }
          return
        }

        // 坐标未匹配时的 size-only 兜底（收窄：评审指出旧版仅凭尺寸唯一就关，
        // 放弃了坐标这一最硬信息）。现要求「size 唯一」**且**「至少一个坐标轴落在
        // tb.origin 容差内」，避免同尺寸异位置窗被误关。
        let sizeMatches = windowInfos.filter { axw in
          abs(axw.size.width - tb.width) < tolerance &&
          abs(axw.size.height - tb.height) < tolerance &&
          (abs(axw.position.x - tb.origin.x) < tolerance ||
           abs(axw.position.y - tb.origin.y) < tolerance)
        }
        if sizeMatches.count == 1 {
          if pressCloseButton(for: sizeMatches[0].element) {
            Logger.info("✅ Closed by CGWindowID size+one-axis match: WID=\(windowID), title='\(sizeMatches[0].title)'", module: "ActionExec")
          } else {
            Logger.warning("❌ CGWindowID size+one-axis matched WID=\(windowID) ('\(sizeMatches[0].title)') but close button press FAILED — window not closed", module: "ActionExec")
          }
          return
        }

        Logger.info("CGWindowID strategy missed for WID=\(windowID): pos/size not matched (size matches: \(sizeMatches.count), AX windows: \(windowInfos.count), CG pos=(\(Int(tb.origin.x)),\(Int(tb.origin.y))) size=(\(Int(tb.width)),\(Int(tb.height)))) — falling back to title/aspect", module: "ActionExec")
      } else {
        // 关键：CGWindowHelpers 的缓存是 .optionOnScreenOnly。MC 期间真窗可能被判为
        // 「不在屏」→ 这里 targetBounds 为 nil → 策略0 整段跳过且**旧代码无任何日志**。
        // 故补一次含屏外窗口的查询（仅在本模块内，不动共享工具）。
        Logger.info("CGWindowID strategy: WID=\(windowID) not in on-screen list — retrying with all windows", module: "ActionExec")
        if let all = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
          for w in all {
            if let wid = CGWindowHelpers.parseWindowID(from: w), wid == windowID,
               let b = CGWindowHelpers.parseBounds(from: w) {
              // 同策略 0：AX position 与 CG bounds.origin 同系，直接比较（实证见上）。
              let tolerance: CGFloat = 10
              let match = windowInfos.first { axw in
                abs(axw.size.width - b.width) < tolerance &&
                abs(axw.size.height - b.height) < tolerance &&
                abs(axw.position.x - b.origin.x) < tolerance &&
                abs(axw.position.y - b.origin.y) < tolerance
              }
              if let match {
                if pressCloseButton(for: match.element) {
                  Logger.info("✅ Closed by CGWindowID off-screen-list position match: WID=\(windowID), title='\(match.title)'", module: "ActionExec")
                } else {
                  Logger.warning("❌ CGWindowID off-screen-list matched WID=\(windowID) ('\(match.title)') but close button press FAILED — window not closed", module: "ActionExec")
                }
                return
              }
              Logger.info("CGWindowID off-screen-list retry also missed for WID=\(windowID) (CG pos=(\(Int(b.origin.x)),\(Int(b.origin.y))) size=(\(Int(b.width)),\(Int(b.height))))", module: "ActionExec")
            }
          }
        }
      }
    }

    // === 策略 1：windowName 精确匹配 AXWindow title ===

    if let windowName = windowName, !windowName.isEmpty {
      let named = windowInfos.filter { $0.title == windowName }
      if named.count == 1 {
        if pressCloseButton(for: named[0].element) {
          Logger.info("✅ Closed by AX title match: '\(windowName)'", module: "ActionExec")
          return
        }
        Logger.warning("❌ AX title matched '\(windowName)' but close button press FAILED — continuing to other strategies", module: "ActionExec")
      }
      if named.count > 1, let best = named.min(by: {
        let aspectA = $0.size.width / max($0.size.height, 1)
        let aspectB = $1.size.width / max($1.size.height, 1)
        return abs(aspectA - thumbAspect) < abs(aspectB - thumbAspect)
      }) {
        if pressCloseButton(for: best.element) {
          Logger.info("✅ Closed by AX title+aspect match: '\(windowName)'", module: "ActionExec")
          return
        }
        Logger.warning("❌ AX title+aspect matched '\(windowName)' but close button press FAILED — continuing", module: "ActionExec")
      }

      // === 策略 1.5：windowName 子串包含匹配 ===
      // 处理 Chrome 等应用在 AXTitle 中追加应用名的情况
      // 例如 windowName="道一云" vs AXTitle="道一云 - Google Chrome（无痕）"
      let substringMatches = windowInfos.filter { axw in
        guard !axw.title.isEmpty else { return false }
        return axw.title.contains(windowName) || windowName.contains(axw.title)
      }
      if substringMatches.count == 1 {
        if pressCloseButton(for: substringMatches[0].element) {
          Logger.info("✅ Closed by AX title substring match: '\(windowName)' -> '\(substringMatches[0].title)'", module: "ActionExec")
          return
        }
        Logger.warning("❌ AX title substring matched '\(windowName)' -> '\(substringMatches[0].title)' but close button press FAILED — continuing", module: "ActionExec")
      }
      if substringMatches.count > 1, let best = substringMatches.min(by: {
        let aspectA = $0.size.width / max($0.size.height, 1)
        let aspectB = $1.size.width / max($1.size.height, 1)
        return abs(aspectA - thumbAspect) < abs(aspectB - thumbAspect)
      }) {
        if pressCloseButton(for: best.element) {
          Logger.info("✅ Closed by AX title substring+aspect match: '\(windowName)' -> '\(best.title)'", module: "ActionExec")
          return
        }
        Logger.warning("❌ AX title substring+aspect matched '\(windowName)' -> '\(best.title)' but close button press FAILED — continuing", module: "ActionExec")
      }
    }

    // === 策略 2（MDI-1b/A：恢复兜底，但改用分层判据）===
    // 2026-09-29 实测更正：上一版收窄为「唯一候选才关」，遇到企业微信常年 2 窗
    // 就 27/27 次全部放弃 → ⌘W 被吞、用户看到「快捷键失效」。这是比「偶尔关错窗」
    // 更差的体验，必须恢复兜底。
    // 恢复的依据（比上一版更硬）：MC 缩略图是**等比缩放**的，所以缩略图宽高比与真窗
    // 宽高比应当**近似相等**——27/27 次日志里 thumb 值都精确等于某个候选的宽高比
    // （如 aspects=[1.460,2.200] vs thumb=2.200）。因此宽高比不是掷骰子，而是带噪声的
    // 窗口身份。据此分层：
    //   L1 紧容差(±0.05)唯一命中 → 高置信，直接关（覆盖绝大多数 MC 场景）
    //   L2 紧容差多命中      → 取宽高比差最小者；若并列且其一标题/名称匹配则用标题
    //   L3 紧容差无命中      → 退化为「宽高比差最小者」（旧 v2.1.2 行为，保证可用）
    // 每层都记 INFO 日志（含决策层号与候选证据），将来真出关错窗可即时判读。
    let reasonableWindows = windowInfos.filter {
      $0.size.width < 3000 && $0.size.height < 2000
    }

    // ⚠ 评审 P0-2（真窗被尺寸过滤）已由 WindowCloseMatchPolicy.decide 内部处理并返回
    // .refuse；此处不再重复判定，避免两处阈值漂移。
    func aspectOf(_ w: AXWindowInfo) -> CGFloat {
      w.size.width / max(w.size.height, 1)
    }
    let pool = reasonableWindows.isEmpty ? windowInfos : reasonableWindows
    let poolSorted = pool
      .map { (info: $0, aspect: aspectOf($0), diff: abs(aspectOf($0) - thumbAspect)) }
      .sorted { $0.diff < $1.diff }

    // 判定逻辑抽到 WindowCloseMatchPolicy（纯函数），使 build.sh 门禁能在无辅助功能
    // 权限的情况下离线回归——含 30 条真机失败样本与「真歧义/真窗被过滤/形状不像」
    // 等对抗用例。此处只负责把判定结果映射回 AX 元素并执行。
    guard WindowCloseMatchPolicy.isThumbAspectTrustworthy(bounds: bounds) else {
      Logger.warning("❌ close REFUSED — thumbnail bounds look like the 32×32 mouse fallback box (aspect untrustworthy): \(bounds) for WID=\(windowID), PID=\(pid)", module: "ActionExec")
      return
    }

    let policyCandidates = windowInfos.enumerated().map { idx, w in
      WindowCloseMatchPolicy.Candidate(id: idx, title: w.title, width: w.size.width, height: w.size.height)
    }
    let sorted = poolSorted
    let candidateAspects = sorted
      .map { String(format: "%.3f(Δ%.3f)", $0.aspect, $0.diff) }
      .joined(separator: ",")

    switch WindowCloseMatchPolicy.decide(candidates: policyCandidates, thumbAspect: thumbAspect, windowName: windowName) {
    case .refuse(let reason):
      Logger.warning("❌ close REFUSED — \(reason) | PID=\(pid), WID=\(windowID), \(pool.count) candidates, aspects=[\(candidateAspects)] vs thumb=\(String(format: "%.3f", thumbAspect)) — not closing (avoid wrong-window close)", module: "ActionExec")
      return

    case .close(let idx, let tier, let deviation):
      guard idx >= 0, idx < windowInfos.count else {
        Logger.warning("❌ [\(tier)] internal error: policy returned out-of-range candidate index \(idx)", module: "ActionExec")
        return
      }
      let hit = windowInfos[idx]
      if pressCloseButton(for: hit.element) {
        Logger.info("✅ [\(tier)] Closed (Δ=\(String(format: "%.4f", deviation)), \(pool.count) candidates, aspects=[\(candidateAspects)] vs thumb=\(String(format: "%.3f", thumbAspect))): '\(hit.title)' size=(\(Int(hit.size.width)),\(Int(hit.size.height)))", module: "ActionExec")
      } else {
        Logger.warning("❌ [\(tier)] selected candidate (Δ=\(String(format: "%.4f", deviation))): '\(hit.title)' but close button press FAILED — window not closed", module: "ActionExec")
      }
    }
  }

  /// 顶层窗口尺寸合理性：排除 .zero（AX 读失败）与异常小的伪窗。
  /// 策略 -0.5 用它防「宽高比恰好相容的退化节点」被误关。
  private func topLevelSizeIsPlausible(_ size: CGSize) -> Bool {
    return size.width >= 40 && size.height >= 40
  }

  @discardableResult
  private func pressCloseButton(for window: AXUIElement) -> Bool {
    var closeButton: AnyObject?
    let closeResult = AXUIElementCopyAttributeValue(window, kAXCloseButtonAttribute as CFString, &closeButton)
    if closeResult == .success, let btnElement = AXValueHelpers.element(from: closeButton) {
      // 评审指出：旧实现丢弃 AXUIElementPerformAction 的返回值，导致「press 被拒/
      // 未生效」仍记 ✅（日志撒谎，正是本次排查被误导的一环）。现检查返回码。
      let err = AXUIElementPerformAction(btnElement, kAXPressAction as CFString)
      if err == .success {
        Logger.info("AXUIElement: Pressed close button", module: "ActionExec")
        notifyLayoutChanged()
        return true
      }
      Logger.warning("❌ AXUIElement: close button press returned error \(err.rawValue) — action not delivered", module: "ActionExec")
      return false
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

    // 单窗短路延后（同 closeWindow P0-3）：先让 windowID 精确对号有机会。
    let singleWindowShortcut = windowList.count == 1
    if singleWindowShortcut, windowID == 0 { return windowList[0] }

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

    // 策略 -0.5（MDI-1b/B）：windowID 经 _AXUIElementGetWindow 精确对号（同 closeWindow）
    if windowID > 0 {
      for w in windowList {
        var wid: CGWindowID = 0
        if _AXUIElementGetWindow(w, &wid) == .success, wid == windowID {
          Logger.info("findAXWindow: matched WID=\(windowID) via _AXUIElementGetWindow", module: "ActionExec")
          return w
        }
      }
      Logger.info("findAXWindow: WID=\(windowID) not found among \(windowList.count) AX windows — falling back", module: "ActionExec")
    }
    if singleWindowShortcut, windowID > 0 {
      Logger.warning("findAXWindow: single-window fallback REFUSED — WID=\(windowID) not found in PID \(pid)'s only window (identity contradiction)", module: "ActionExec")
      return nil
    }

    // 策略 0：CGWindowID 坐标匹配（同 closeWindow：AX 与 CG 同系，直接比较，不翻转）
    if windowID > 0,
       let cgList = CGWindowHelpers.getCachedWindowList() {
      for w in cgList {
        if let wid = CGWindowHelpers.parseWindowID(from: w), wid == windowID,
           let b = CGWindowHelpers.parseBounds(from: w) {
          if let match = infos.first(where: {
            abs($0.position.x - b.origin.x) < tolerance && abs($0.position.y - b.origin.y) < tolerance &&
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

    // 策略 2：aspect 匹配（评审加固：原先 `min(by:)` 无条件返回最接近者，形状完全
    // 不像也会对错窗动手。minimize/maximize 走本函数，虽可逆但会打断用户。
    // 现加与 closeWindow L3 同款硬上限 + 与次优的可见差距要求。）
    let reasonable = infos.filter { $0.size.width < 3000 && $0.size.height < 2000 }
    let pool = reasonable.isEmpty ? infos : reasonable
    let scored = pool
      .map { (info: $0, aspect: $0.size.width / max($0.size.height, 1)) }
      .map { (info: $0.info, diff: abs($0.aspect - thumbAspect)) }
      .sorted { $0.diff < $1.diff }
    if let best = scored.first, best.diff <= 0.35,
       scored.count == 1 || scored[1].diff - best.diff >= 0.02 {
      return best.info.element
    }
    Logger.warning("findAXWindow: no confident match for WID=\(windowID) (best Δ=\(scored.first.map { String(format: "%.4f", $0.diff) } ?? "n/a"), \(scored.count) candidates) — refusing aspect guess", module: "ActionExec")
    return nil
  }
}
