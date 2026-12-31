import AppKit
import ApplicationServices

class DockAXInspector {

  /// macOS 26+（Tahoe）起，Mission Control 由 WindowManager 进程渲染，
  /// Dock 的 AXExpose 通知与缩略图 AX 树全部失效。26+ 改读 WindowManager。
  static let usesWindowManager: Bool = {
    if #available(macOS 26.0, *) { return true }
    return false
  }()

  /// MC 缩略图所在的宿主进程 bundle ID
  private static var hostBundleID: String {
    usesWindowManager ? "com.apple.WindowManager" : "com.apple.dock"
  }

  struct MCThumbnail {
    let axElement: AXUIElement
    let axFrame: CGRect
    let title: String
    var resolvedTitle: String?
    let pid: pid_t?
    let windowID: CGWindowID?

    /// 标题来源：original=AX树原始标题, resolvedFromOwner=从ownerName解析的
    /// resolvedFromOwner 的标题不可靠，不应参与 windowName 精确匹配
    var titleSource: TitleSource = .original

    enum TitleSource {
      case original          // AX 树中直接获取的标题
      case resolvedFromOwner // resolveEmptyTitles 从 ownerName 解析的
    }

    /// MDI-2 身份仲裁（2026-09-30）：标题是否被 resolveEmptyTitles 宽高比回填过。
    /// 回填标题是幽灵节点伪造身份的主要来源（同槽 'ixn - 搜索'→'Google Chrome' 实证）。
    var titleBackfilled: Bool = false

    /// MDI-2：入库时 C2 查到的空间成员（nil = 未查/判不出）。指纹按空间裁剪用。
    var spaceIDs: Set<Int64>? = nil

    /// MDI-2：本次 wid 解析的置信度（0=未解析 1=低 2=高）。见 matchConfidence。
    var matchConfidence: Int = 0

    var displayTitle: String {
      resolvedTitle ?? title
    }
  }

  /// ⚠ 并发契约（2026-09-20 BUG-1）：快照遍历跑在后台队列（`refreshSnapshotNow`），
  /// 悬停查询跑在主线程，二者并发读写同一份快照状态。`cachedThumbnails` 是
  /// Swift Array（值语义，并发读写属 UB，可触发运行时独占访问 trap），
  /// 故以下三个字段的**所有**读写一律持 `lock`。
  private var cachedThumbnails: [MCThumbnail] = []
  /// MC 退出后挂起空缓存兜底 fetch（clearMCSnapshot 置位，setMCSnapshot 复位）
  /// 与 cachedThumbnails 同锁保护：主线程读，后台路径写。
  private var fetchSuspended = false
  private var lastCacheTime: Date = .distantPast
  /// MC 打开期间缩略图会重排/微动（macOS 27 实测），不可永久冻结快照。
  /// 统一走短缓存：mouseMoved 30ms 节流下多数命中缓存，缓存过期才重新遍历 AX 树。
  private var cacheDuration: TimeInterval = 0.2
  private let lock = NSLock()

  private var dockPID: pid_t? {
    NSRunningApplication.runningApplications(withBundleIdentifier: Self.hostBundleID).first?.processIdentifier
  }

  func isMissionControlActive() -> Bool {
    return checkMissionControlActive().isActive
  }

  /// 单次遍历同时返回 MC 是否激活 + 缩略图列表，避免双重 AX 树遍历。
  /// assumeExpose=true（方案 E-①）：WindowManager 覆盖层已在 = 系统已确认 MC——
  /// 跳过 largeSizes≥2 与 Launchpad 尺寸离散鉴别（少窗/两窗大小接近曾被整场误杀，
  /// 导致无红点且 ⌘W/⌘Q 失效）。真 Launchpad 无覆盖层，仍走原鉴别。
  func checkMissionControlActive(assumeExpose: Bool = false) -> (isActive: Bool, thumbnails: [MCThumbnail]) {
    guard let pid = dockPID else { return (false, []) }

    let dockApp = AXUIElementCreateApplication(pid)
    let context = multiScreenContext

    if !assumeExpose {
      var largeSizes: [CGSize] = []
      collectLargeThumbnailSizes(element: dockApp, screens: context.frames, fallbackArea: context.totalArea, sizes: &largeSizes, depth: 0)

      guard largeSizes.count >= 2 else { return (false, []) }

      // Launchpad icons are uniform in size; Mission Control thumbnails vary.
      // If all thumbnails are nearly identical in size, it's Launchpad, not MC.
      let avgW = largeSizes.map { $0.width }.reduce(0, +) / CGFloat(largeSizes.count)
      let avgH = largeSizes.map { $0.height }.reduce(0, +) / CGFloat(largeSizes.count)
      let maxDeviation = largeSizes.map { max(abs($0.width - avgW), abs($0.height - avgH)) }.max() ?? 0
      let avgDim = (avgW + avgH) / 2
      if avgDim > 0 && maxDeviation / avgDim < 0.1 {
        return (false, [])
      }
    }

    // MC 已确认激活，收集完整缩略图（同一次遍历，不再额外调用 collectThumbnailFrames）
    var results: [MCThumbnail] = []
    let walkStamp = Date().timeIntervalSince1970
    collectThumbnails(element: dockApp, screens: context.frames, fallbackArea: context.totalArea, results: &results, cacheSnapshot: snapshotForTraversal(), depth: 0)
    resolveEmptyTitles(&results)

    // 回写快照（2026-09-18）：本遍历是最新最全的枚举——慢速弹出的缩略图
    // （副屏/谷歌窗口实测）只有这里能发现，不回写则悬停快照永久缺失
    seedIfNewer(results, stamp: walkStamp)

    // assumeExpose 时动画中扫到 0 条也视为 MC 在，由 settle/后续遍历补齐
    return (true, results)
  }

  /// 当场向 AX 读该缩略图元素的 position/size（CG 坐标，左上原点）。
  /// - Parameter element: Dock/WM 树里的缩略图 AXButton
  /// - Returns: 有效框；读失败或 ≤3pt 返回 nil（调用方回退）
  /// - Note: DOT-1-补6。仅读 pos/size 两次 IPC，远轻于全树 DFS。
  func liveFrame(for element: AXUIElement) -> CGRect? {
    guard let p = getPointAttribute(element, kAXPositionAttribute),
          let s = getSizeAttribute(element, kAXSizeAttribute),
          s.width > 3, s.height > 3 else {
      return nil
    }
    return CGRect(origin: p, size: s)
  }

  /// 把 live frame 写回快照同一 axElement 的 axFrame（帧保鲜）。
  /// - Parameter frame: 刚读到的有效几何
  /// - Parameter element: 缩略图 AXButton
  /// - Note: DOT-1-补6/补8。多窗重排时快照会过期；写回后 hitTest 与显示对齐。
  ///   **补8 加校验**：与旧框面积比须在 1/8～8 且中心距 ≤400pt，否则视为脏 live
  ///   （动画中间态/读错元素），**禁止写回**——原先无校验写回会毒化快照，
  ///   造成「多操作几下越来越多窗无红点」的进行性恶化。
  ///   变化 <0.5pt 不写。失败/不在快照则静默返回。
  func applyLiveFrame(_ frame: CGRect, for element: AXUIElement) {
    lock.lock()
    defer { lock.unlock() }
    guard let i = cachedThumbnails.firstIndex(where: { CFEqual($0.axElement, element) }) else { return }
    let old = cachedThumbnails[i]
    let moved = abs(old.axFrame.minX - frame.minX) > 0.5
      || abs(old.axFrame.minY - frame.minY) > 0.5
      || abs(old.axFrame.width - frame.width) > 0.5
      || abs(old.axFrame.height - frame.height) > 0.5
    guard moved else { return }
    // 脏 live 拒写（DOT-1-补8）：面积比与中心距双门闩
    let oldArea = max(old.axFrame.width * old.axFrame.height, 1)
    let newArea = max(frame.width * frame.height, 1)
    let areaRatio = max(oldArea, newArea) / min(oldArea, newArea)
    let oldC = CGPoint(x: old.axFrame.midX, y: old.axFrame.midY)
    let newC = CGPoint(x: frame.midX, y: frame.midY)
    let centerJump = hypot(oldC.x - newC.x, oldC.y - newC.y)
    guard areaRatio <= 8, centerJump <= 400 else {
      Logger.debug("applyLiveFrame reject dirty: areaRatio=\(String(format: "%.1f", areaRatio)) jump=\(Int(centerJump))", module: "DockAX")
      return
    }
    cachedThumbnails[i] = MCThumbnail(
      axElement: old.axElement,
      axFrame: frame,
      title: old.title,
      resolvedTitle: old.resolvedTitle,
      pid: old.pid,
      windowID: old.windowID,
      titleSource: old.titleSource,
      titleBackfilled: old.titleBackfilled,
      spaceIDs: old.spaceIDs,
      matchConfidence: old.matchConfidence
    )
  }

  /// 显示用矩形：**必须落在鼠标附近**（目标3：认出却看不见=未达标）。
  /// - Note: 权威目标见 文档/产品目标/MC红点与快捷键目标.md。
  ///   顺序：含鼠标的 live → 含鼠标的命中框 → 鼠标旁小框。
  ///   **禁止**返回「不含鼠标且远离鼠标」的旧框（Safari/企微来回移时角点画飞）。
  func displayBounds(for thumbnail: MCThumbnail) -> CGRect {
    return displayBounds(for: thumbnail, mouse: NSEvent.mouseLocation)
  }

  /// 同上；mouse 与 hitTest 同采样。
  func displayBounds(for thumbnail: MCThumbnail, mouse: CGPoint) -> CGRect {
    let cgMouse = CGWindowHelpers.flippedPointToCG(mouse)
    let snap = thumbnail.axFrame
    let live = liveFrame(for: thumbnail.axElement)

    if let live, live.insetBy(dx: -8, dy: -8).contains(cgMouse) {
      applyLiveFrame(live, for: thumbnail.axElement)
      return live
    }
    if snap.width > 3, snap.height > 3, snap.insetBy(dx: -8, dy: -8).contains(cgMouse) {
      return snap
    }
    // 旧框有效但不含鼠标 = 过期，不得用（会画到别处，体感「无红点」）
    if let live, live.insetBy(dx: -30, dy: -30).contains(cgMouse) {
      return live
    }
    return CGRect(x: cgMouse.x - 16, y: cgMouse.y - 16, width: 32, height: 32)
  }

  // MARK: - 统一悬停解析（DOT-1-补7）

  /// 上次 live 刷帧救援时间（未命中重试节流，避免 N×2 次 AX 空转）
  private var lastLiveReliefAt: CFAbsoluteTime = 0

  /// 统一悬停解析：一次给出「身份 + 与命中一致的显示矩形」。
  /// - Parameter mouseLocation: AppKit 鼠标（左下原点）
  /// - Returns: (缩略图, 显示矩形)；未命中为 nil
  /// - Note: **显示与快捷键必须都走这里**（DOT-1-补7）。画点要几何、⌘W 要身份，
  ///   但两者的「是谁、在哪」只能由同一次 hitTest 确定；禁止显示另取 live、
  ///   命中另取快照。未命中时 live 刷帧后重试一次（治「第一次不亮、来回才亮」）。
  func resolveHoverTarget(mouseLocation: CGPoint) -> (thumbnail: MCThumbnail, displayFrame: CGRect)? {
    lock.lock()
    var cached = cachedThumbnails
    let suspended = fetchSuspended
    lock.unlock()

    if cached.isEmpty {
      guard !suspended else { return nil }
      let fetched = fetchThumbnails()
      // 兜底取数也过唯一播种咽喉（v5）：直写会绕过切桌面闸
      _ = admitSeed(fetched, stamp: Date().timeIntervalSince1970, replace: false)
      lock.lock()
      cached = cachedThumbnails
      lock.unlock()
      if cached.isEmpty { return nil }
    }

    if let thumb = hitTest(thumbnails: cached, mouseLocation: mouseLocation) {
      let frame = displayBounds(for: thumb, mouse: mouseLocation)
      return (thumb, frame)
    }

    // 首次进入救援：快照 frame 过期导致 contains 失败——live 刷帧后立刻重试。
    // 节流 80ms；治「个别窗第一次不亮、多来回几次才亮」。
    let now = CFAbsoluteTimeGetCurrent()
    if now - lastLiveReliefAt >= 0.08 {
      lastLiveReliefAt = now
      refreshAllFramesFromLive()
      lock.lock()
      cached = cachedThumbnails
      lock.unlock()
      if let thumb = hitTest(thumbnails: cached, mouseLocation: mouseLocation) {
        let frame = displayBounds(for: thumb, mouse: mouseLocation)
        Logger.debug("AX-HIT after live relief: \(thumb.displayTitle)", module: "DockAX")
        return (thumb, frame)
      }
    }
    return nil
  }

  /// 用 liveFrame 刷新快照内全部条目的 axFrame（帧保鲜）。
  /// - Note: 仅 pos/size 两次 IPC/条；未命中救援与布局重建后调用。失败条目保留旧框。
  private func refreshAllFramesFromLive() {
    lock.lock()
    let thumbs = cachedThumbnails
    lock.unlock()
    for t in thumbs {
      if let live = liveFrame(for: t.axElement) {
        applyLiveFrame(live, for: t.axElement)
      }
    }
  }

  /// 设置缓存持续时间（供 MissionControlDetector 根据状态调整）
  func setCacheDuration(_ duration: TimeInterval) {
    cacheDuration = duration
  }

  /// MC 激活确认时播种短缓存（不再永久冻结）。
  /// 27 上缩略图会持续微动/重排，冻结快照会导致 hit-test 框过期、快速移动红点丢失。
  func setMCSnapshot(_ thumbnails: [MCThumbnail]) {
    // 唯一播种咽喉（v5）：直播种子也过闸（闸期内旧桌面内容被拒收）
    _ = admitSeed(thumbnails, stamp: Date().timeIntervalSince1970, replace: true)
  }

  /// 清空缩略图缓存（MC 退出时调用）。
  /// 同时挂起空缓存兜底 fetch 并取消在途延迟重遍历（2026-09-20 修复红点残留：
  /// 退出动画期的脏缓存曾被重新播种，撑住内容区域守卫导致红点永不隐藏）
  /// v7.3 退出语义：盲窗随会话结束；**过滤闸跨会话保留**（v7.3：MC 假退出/假
  /// 重开不得清闸）。lastAdmittedEntries / lastAdmittedTitles / preEntryFingerprint
  /// 保留（下次入口布防的指纹源）。
  func clearMCSnapshot() {
    settleToken &+= 1   // 打断补扫到稳定
    cancelScheduledRefresh()
    lock.lock()
    fetchSuspended = true
    cachedThumbnails = []
    lastCacheTime = .distantPast
    spaceGateActive = false
    // v7.3：盲窗随会话结束；**过滤闸跨会话保留**（不清 spaceFilterActive /
    // preSwitchEntries）。17:34:56.427 真机实证：空间切换动画期间 MC 假退出
    // （RedDot session end）+0.34s 假重开，clearMCSnapshot 顺带清了闸 → 假重开
    // 时 SLS 读到 prev=322 cur=322（Expose 空间 ID 而非桌面 ID）判定「同空间」
    // 不补防 → 17:35:00 起混合批无闸入库 → 红点回流桌面 1。旧空间 AX 节点滞留
    // 6.4~42.7s（跨会话），闸必须比会话活得久。解散只靠三条内容判据：R1 到期
    // 释放 / 无闸期「幸存条目全命中指纹」释放 / armFilterUntil backstop。
    // preSwitchEntries / spaceFilterActive 有意不清空（v7.3）。
    // v7.1：入口布防指纹 = 本会话最后见过的内容（用户退出 MC 时所在桌面）。
    // lastAdmittedEntries / lastAdmittedTitles 不清（R3：它们继续做活水）。
    // 下次会话以 SLS 空间 ID 判定切过桌面时，用它剔除"上个空间的旧节点"。
    preEntryFingerprint = lastAdmittedEntries
    lock.unlock()
    Logger.debug("MC layout cache cleared", module: "DockAX")
  }

  // MARK: - 切桌面闸（需求 8，v5→v7：逐条剔除 + 字段拆分，2026-09-27）

  /// 李工模型：检测到切桌面 → 废弃当前快照 → 重新获取当前桌面窗口 → 恢复常规监控。
  /// 根因（真机日志实证）：
  /// ① 切桌面后 WM 的 AX 树滞后 1~3s，期间所有遍历返回旧桌面数据；
  /// ② 三指滑动的事件流在切换事件到达前掏空缓存（surfacesChanged 每次 invalidateCache）
  ///   ——v4 用切换瞬间缓存做指纹恒失效；
  /// ③ **MC 的 AX 树持续返回「所有空间的窗口」**（真机 14:00:24 实证：桌面 2 上
  ///   遍历返回 8 条 = uu远程 + 桌面 1 的 7 条旧节点）——整批比对被混合内容骗过。
  /// v6 三处缺陷（v6 真机日志逐条核实，别只记第一条）：
  /// (a) 剔除指纹与滚动活水共用 `lastNonEmptyEntries`：无闸会话收下混合批即污染
  ///     指纹（14:09:19 `fingerprint 8 entries` = 混合 8 条），闸内"满足"路径反而
  ///     从未触发（v6 时段无一条 satisfied，覆盖只在无闸播种时发生）；
  /// (b) **重开 MC 的新会话无闸**：14:08:56 退出又重开 → 闸随 clearMCSnapshot 清掉
  ///     → 14:09:08 混合 8 条直接入库 → hover 旧节点出点（14:09:03 'ixn - 搜索' wid=0）；
  /// (c) **到期不解除挂起**：空余量到期"信任空集"，`fetchSuspended` 只在非空时解除
  ///     → hover 兜底被挡 → 14:09:26-34 约 8 秒整场零红点且 ⌘W 失灵。
  /// v7 起三处分别对治：字段拆分(a)、入口布防(b)、到期无条件解挂起+整闸释放(c)。
  /// v7 字段拆分（职责单一）：
  /// - `lastAdmittedEntries`（滚动活水）：每次非空播种（过闸后）更新，与活动缓存
  ///   解耦（MC 退出清空不丢）——**只作指纹源，不作剔除判据**；
  /// - `preSwitchEntries`（冻结指纹）：只在布防路径从指纹源快照，驻留期绝不更新，
  ///   MC 退出清空——剔除判据的唯一来源；
  /// - `preEntryFingerprint`（入口指纹）：刚离开的桌面内容，供「进入 MC 时布防」
  ///   （MC 内切桌面 → 退出 → 重开时，激活探测常逢 AX 滞后空批无从验批）。
  /// 剔除判据（isPreSwitchEntryLocked，v7.2 订正·最终双支柱）：
  /// `CFEqual(axElement) || (帧匹配 && 标题相同)`；帧匹配 = 宽高比相对差 < 0.05
  /// 且中心距 < 8pt（修订三，Int 截断太脆）。**已撤回**「任一侧标题为空时按帧
  /// 签名兜底」（修订一：MC 槽位跨空间共享，该条件误杀≈100%，而空标题窗是产品
  /// 目标点名要收的群体）；**已删除 pid 支柱**（pid 恒 nil，`nil == nil` 恒真会
  /// 塌成纯帧判旧=红线）。空标题退化节点与跨空间旧节点主要由 W1（wid=0）兜。
  /// W1 常开开关（v7.2 收尾）：true = 任何播种都先过 W1（布防期内外都生效）；
  /// false = 降级为「仅布防期启用」（spaceFilterActive 在场时才剔 wid=0）。
  /// **降级的一行改动入口**——wid=0 有一个未闭合误报面：当前空间里**最小化/隐藏
  /// 的窗口**不在在屏列表，同样 wid=0（本机日志零样本，因为测试时没有最小化窗）。
  /// 若真机发现「最小化窗口的缩略图没红点」，把这个置 false 即可，别让这个决定
  /// 散落在代码里。常开的必要性：旧节点 wid=0 **不自愈**（实测持续 6.4s /
  /// 23.4s / 最长 42.7s，远长于 3.5s 闸窗），「重开 MC 无闸会话」那段只有 W1
  /// 能兜——入口布防万一 SLS 不可用（可弃炮弹），它就是最后一道防线。
  private let widFilterAlwaysOn = true
  // MARK: - MDI-2 C2：逐窗空间归属闸（2026-09-30）
  /// C2 一键降级开关：true = 启用逐窗空间归属判定（与 widFilterAlwaysOn 同款
  /// 降级先例）。真机若出现「当前桌面窗口被误剔/无红点」，置 false 即整体回退
  /// 到 DOT-3 现状（W1 + 指纹闸），别让这个决定散落在代码里。
  private let c2SpaceGateEnabled = true
  /// MDI-2 身份仲裁一键降级开关：true = 启用「高置信认领优先 + 低置信严格宽高比」。
  /// 真机若出现当前桌面窗口被误剔（低置信被冤杀），置 false 回退到仅 W1+C2 现状。
  private let identityArbitrationEnabled = true
  /// 各屏当前桌面空间集（MissionControlDetector 在事件点推送；MDI-2 C3）。
  private var currentDesktopSpaces: Set<Int64> = []
  /// 空间信号后清单未刷新成功 → 闸判陈旧：只放行不剔除。
  ///（防「切桌面后拿旧当前集去剔新桌面窗」的误杀——C2 宁可漏不可错杀。）
  private var spaceGateStale = false
  private var spaceGateActive = false
  private var spaceGateUntil: TimeInterval = 0
  private let spaceGateWindow: TimeInterval = 3.5
  /// 空间过滤闸：切桌面置位，本桌面驻留期全程生效，**并跨 MC 会话保留**（v7.3：
  /// MC 假退出/假重开不得清闸，见 clearMCSnapshot）。AX 树持续返回混合内容，
  /// 逐条剔除必须全程在线——旧空间节点滞留 6.4~42.7s，远长于一次 MC 会话。
  private var spaceFilterActive = false
  /// 布防 backstop：跨会话闸的最晚解散时刻（正常由「幸存条目全命中指纹释放」或
  /// R1 到期提前解散）。90s 是给「用户回到原空间且批里混了新窗口」这种释放条件
  /// 判不出来的场景兜底，超时即放弃指纹闸、只留常开 W1。
  private let spaceFilterBackstop: TimeInterval = 90
  private var armFilterUntil: TimeInterval = 0
  /// v7.4 dedup 容差：槽位宽高比与该 wid 对应窗口真实 bounds 宽高比的相对差低于
  /// 此值算「一致」（缩略图保持宽高比；网格槽位差异 ≫5%）。全组不一致时全留，
  /// 所以这个值只影响「剔不剔白洗节点」，不影响误杀面——PTM 只要小于 resolveEmptyTitles
  /// 的 0.25 绝对值回填容差就有意义（0.25≈25~35% 相对差）。
  private let dedupAspectTolerance: CGFloat = 0.05
  /// 滚动活水（v7）：最近一次非空播种（过滤后）的完整条目（axElement + 标题 + 帧）。
  /// 仅作下次布防的指纹源，不作为剔除判据（v6 根因：二合一被覆盖）。
  private var lastAdmittedEntries: [MCThumbnail] = []
  private var lastAdmittedTitles: Set<String> = []
  /// 冻结剔除指纹（v7）：只在布防路径从指纹源快照；驻留期绝不更新；MC 退出清空。
  private var preSwitchEntries: [MCThumbnail] = []
  /// 入口布防指纹（v7→v7.1）：刚离开/最后见过的桌面内容。会话内切桌面
  /// （beginSpaceRebuild 固化切换前内容）或 MC 退出（clearMCSnapshot 固化本会话
  /// 最后活水）时更新；armEntrySpaceFilter 的指纹源。**不清空**——下次进入 MC
  /// 若以 SLS 空间 ID 判定切过桌面，用它剔除「上个空间的旧节点」。
  private var preEntryFingerprint: [MCThumbnail] = []

  /// MC 激活期切桌面：冻结剔除指纹（与活动缓存解耦）→ 清缓存挂起（hover 立即 nil）
  /// → 起盲窗 → 起有界探测（0.5s 间隔，闸满足或到期即停）。
  func beginSpaceRebuild() {
    // MDI-2（2026-09-30 复测：外接屏红点全灭根因）：指纹按空间裁剪——只冻结
    // 「不属于切换后当前桌面集」的条目。活水混有各桌面内容（外接屏窗口出现在
    // 每个视图的批次里且每次入库），不过滤就把它们冻进指纹 → 切桌面后被当
    // 「上个桌面旧节点」持续剔除（filter 跨会话保留 + 90s backstop）→ 外接屏
    // 红点长期全灭。裁剪后指纹可为空 = 无旧内容可剔，闸靠 W1+C2。
    let fp = scopedFingerprintForCurrentDesktop(frozenEntryFingerprint())
    recordPreEntryFingerprint(fp)   // 下次进入 MC 的入口指纹 = 正要离开的这个桌面
    armWithFingerprint(fp, reason: "Space gate armed (fingerprint \(fp.count) entries, window \(spaceGateWindow)s)")
  }

  /// 进入 MC 时布防（v7.1 R3）：detector 以 SLS 空间 ID 跨会话比对判定"用户在
  /// 会话外切过桌面"后调用。与 beginSpaceRebuild 同构——冻结指纹（源：
  /// preEntryFingerprint = 上次会话最后见到的内容，为空回退滚动活水、再为空回退
  /// 当前缓存）→ 清缓存挂起 → 3.5s 盲窗 + 0.5s 有界探测。
  /// - Returns: 是否实际布防；指纹全空机遇智不布（只打日志），保持基线行为。
  @discardableResult
  func armEntrySpaceFilter(spaceFrom: Int64, spaceTo: Int64) -> Bool {
    // MDI-2：入口布防指纹同样按当前桌面集裁剪（理由同 beginSpaceRebuild）
    let fp = scopedFingerprintForCurrentDesktop(entryArmFingerprint())
    guard !fp.isEmpty else {
      Logger.info("Entry filter skipped — empty fingerprint (space \(spaceFrom)→\(spaceTo))", module: "DockAX")
      return false
    }
    armWithFingerprint(fp, reason: "Entry filter armed (space \(spaceFrom)→\(spaceTo), fingerprint \(fp.count) entries)")
    return true
  }

  /// 布防公共机械（v7→v7.1）：冻结剔除指纹 → 开盲窗 + 过滤闸 → 清缓存挂起 →
  /// 起有界探测。两条布防入口（会话内切桌面 / 进入 MC）共用，杜绝行为分叉。
  private func armWithFingerprint(_ fingerprint: [MCThumbnail], reason: String) {
    settleToken &+= 1
    cancelScheduledRefresh()
    lock.lock()
    preSwitchEntries = fingerprint
    spaceGateActive = true
    spaceGateUntil = Date().timeIntervalSince1970 + spaceGateWindow
    spaceFilterActive = true
    armFilterUntil = Date().timeIntervalSince1970 + spaceFilterBackstop
    fetchSuspended = true
    cachedThumbnails = []
    lastCacheTime = .distantPast
    // R6：活水回滚为冻结指纹。唯一无法预布防的写入路径是 checkMissionControlActive
    // 收尾的 seedIfNewer（激活判定依赖它的遍历结果，布防只能发生在它之后）——
    // 这期间若播过混合批，活水已被污染成混合内容（v6 二合一污染的同一形态）；
    // 该播种发生在闸存在之前、缓存条目也被下面的清空抹掉，不算数 → 同步回滚。
    // 不布防的会话该播种就是本空间真内容，照常留在活水里（不清空分支）。
    if !fingerprint.isEmpty {
      lastAdmittedEntries = fingerprint
      lastAdmittedTitles = Set(fingerprint.map { $0.displayTitle }.filter { !$0.isEmpty })
    }
    lock.unlock()
    scheduleSpaceProbe(remaining: spaceGateWindow)
    Logger.info(reason, module: "DockAX")
  }

  /// 切换前内容快照（锁内）：滚动活水优先；从未播种过（首会话）回落当前缓存
  /// （修 v4 死穴：缓存可能刚被 surfacesChanged 掏空，活水与缓存解耦不丢）。
  private func frozenEntryFingerprint() -> [MCThumbnail] {
    lock.lock()
    defer { lock.unlock() }
    return lastAdmittedEntries.isEmpty ? cachedThumbnails : lastAdmittedEntries
  }

  private func recordPreEntryFingerprint(_ fp: [MCThumbnail]) {
    lock.lock()
    preEntryFingerprint = fp
    lock.unlock()
  }

  /// 入口布防指纹（锁内）：刚离开的桌面内容（preEntryFingerprint）优先——
  /// 「MC 内切桌面 → 退出 → 重开」时滚动活水已是新桌面内容，只有它还是旧桌面；
  /// 为空时退化路径同 frozenEntryFingerprint。
  private func entryArmFingerprint() -> [MCThumbnail] {
    lock.lock()
    defer { lock.unlock() }
    if !preEntryFingerprint.isEmpty { return preEntryFingerprint }
    return lastAdmittedEntries.isEmpty ? cachedThumbnails : lastAdmittedEntries
  }

  /// MDI-2（2026-09-30）：指纹按当前桌面集裁剪。判不出（C2 关/闸陈旧/无当前集）
  /// 或条目无空间信息时保持旧行为（全量冻结，宁滥勿漏——漏剔由 W1/C2 兜）。
  private func scopedFingerprintForCurrentDesktop(_ entries: [MCThumbnail]) -> [MCThumbnail] {
    guard c2SpaceGateEnabled else { return entries }
    lock.lock()
    let cur = currentDesktopSpaces
    let stale = spaceGateStale
    lock.unlock()
    guard !stale, !cur.isEmpty else { return entries }
    let scoped = entries.filter { e in
      guard let sp = e.spaceIDs, !sp.isEmpty else { return true }
      return sp.isDisjoint(with: cur)
    }
    if scoped.count != entries.count {
      Logger.info("Space gate(identity): fingerprint scoped \(entries.count)→\(scoped.count)（剔除 \(entries.count - scoped.count) 条仍属当前桌面的条目——外接屏等常驻窗口不再被误当旧节点）", module: "DockAX")
    }
    return scoped
  }

  // MARK: - MDI-2 C2 接口（MissionControlDetector 在事件点推送）

  /// 切空间信号到达：当前集判陈旧（切了桌面，旧当前集不可信）。刷新成功经
  /// updateCurrentDesktopSpaces 恢复；失败则保持陈旧（只放不剔）。
  func noteSpaceTransition() {
    lock.lock()
    spaceGateStale = true
    lock.unlock()
  }

  /// 事件点刷新后的当前桌面空间集（多屏并集）。写入即解除陈旧。
  func updateCurrentDesktopSpaces(_ spaces: Set<Int64>) {
    lock.lock()
    currentDesktopSpaces = spaces
    spaceGateStale = false
    lock.unlock()
    Logger.info("Space gate: current desktop spaces → [\(spaces.sorted().map(String.init).joined(separator: ","))]", module: "DockAX")
  }

  /// MDI-2 身份仲裁：wid 解析的命中策略。
  enum MatchStrategy {
    case fast    // AX 快路径（_AXUIElementGetWindow 直取节点 wid）
    case name    // 原始标题的 windowName/ownerName 精确或包含命中
    case aspect  // 纯宽高比兜底（身份最不可靠——幽灵伪造的主要通道）
  }

  /// MDI-2 身份置信度：2=高（快路径且非回填标题 / 原始标题名称命中）；
  /// 1=低（宽高比兜底、回填标题参与的匹配、回填节点的快路径）。
  /// 低置信条目在同 wid 有高置信认领者时一律剔除；独占时须过严格宽高比。
  private func matchConfidence(thumbnail: MCThumbnail, strategy: MatchStrategy) -> Int {
    switch strategy {
    case .fast:
      return thumbnail.titleBackfilled ? 1 : 2
    case .name:
      return (thumbnail.titleSource == .original && !thumbnail.titleBackfilled) ? 2 : 1
    case .aspect:
      return 1
    }
  }

  /// 悬停/动作侧共用：缓存里是否存在同一 wid 的更高置信认领者（= 本条目是幽灵
  /// 伪造身份）。低置信命中才扫描（高置信零额外开销）。
  private func hasHigherConfidenceClaimant(thumbnail: MCThumbnail, wid: CGWindowID, myConfidence: Int) -> Bool {
    guard identityArbitrationEnabled, myConfidence < 2 else { return false }
    lock.lock()
    let cache = cachedThumbnails
    lock.unlock()
    for other in cache {
      guard !CFEqual(other.axElement, thumbnail.axElement) else { continue }
      if let om = matchThumbnailToCGWindow(thumbnail: other), om.windowID == wid,
         matchConfidence(thumbnail: other, strategy: om.strategy) > myConfidence {
        return true
      }
    }
    return false
  }

  /// C2 判定（MDI-2 主判据）：wid 所属空间 ∩ 当前桌面集。
  /// .unknown = 判不出（开关关/API 失败/无记录/闸陈旧/无当前集）→ 调用方放行
  ///（目标2 宁滥勿缺；C2 只做「确定不属于任何当前桌面」的正向剔除）。
  enum SpaceVerdict { case keep, drop, unknown }
  func spaceVerdict(forWid wid: CGWindowID) -> SpaceVerdict {
    guard c2SpaceGateEnabled, wid != 0 else { return .unknown }
    lock.lock()
    let cur = currentDesktopSpaces
    let stale = spaceGateStale
    lock.unlock()
    guard !stale, !cur.isEmpty else { return .unknown }
    guard let spaces = MCWindowSignal.shared.spacesForWindow(cid: CGS_CONNECTION, wid: wid) else { return .unknown }
    guard !spaces.isEmpty else { return .unknown }
    return spaces.isDisjoint(with: cur) ? .drop : .keep
  }

  /// 悬停/动作侧的归属校验：解析 wid 后过 C2 + 身份仲裁。判不出 = true（放行）。
  func isThumbnailOnCurrentDesktop(_ thumbnail: MCThumbnail) -> Bool {
    guard let match = matchThumbnailToCGWindow(thumbnail: thumbnail), match.windowID != 0 else { return true }
    if spaceVerdict(forWid: match.windowID) == .drop { return false }
    // MDI-2 身份仲裁（悬停/动作侧）：低置信认领且缓存里同一 wid 有更高置信认领者
    // → 本条目是幽灵伪造身份 → 不出点、不执行动作（否则 ⌘W 会关错窗）。
    let conf = matchConfidence(thumbnail: thumbnail, strategy: match.strategy)
    if hasHigherConfidenceClaimant(thumbnail: thumbnail, wid: match.windowID, myConfidence: conf) {
      return false
    }
    return true
  }

  /// 闸是否在位（探测循环自检）。
  var isSpaceGateActive: Bool {
    lock.lock()
    defer { lock.unlock() }
    return spaceGateActive
  }

  /// 有界探测循环：闸期内每 0.5s 重遍历一次（结果经 admitSeed 比对入库），
  /// 闸满足/到期即停。总计 ≤7 次，事件触发（切桌面），符合需求 7。
  private func scheduleSpaceProbe(remaining: TimeInterval) {
    guard remaining > 0 else { return }
    scheduleSnapshotRefresh(delay: 0.5, force: true) { [weak self] in
      guard let self, self.isSpaceGateActive else { return }
      self.scheduleSpaceProbe(remaining: remaining - 0.5)
    }
  }

  /// 条目是否为切换前已存在的旧节点（锁内调用）：同 preSwitchEntries 任一条目
  /// 同身份即判旧。判据（v7.2 订正·最终形态，双支柱）：
  /// `CFEqual(axElement) || (帧匹配 && 标题相同)`；帧匹配 = 宽高比相对差 < 0.05
  /// 且中心距 < 8pt（v7.2 修订三：Int 截断太脆，实测帧 131ms 内能跳槽）。
  /// ⛔ v7.2 订正：**pid 条款作废**。MCThumbnail.pid 恒为 nil——三个构造点全传
  /// nil（:1178 resolveEmptyTitles、:1266 collectThumbnails，:145 applyLiveFrame
  /// 也只是把旧的 nil 拷回来；matchThumbnailToCGWindow 返回的 pid/wid 是现算的、
  /// 不回写结构体）。照字面写 `$0.pid == t.pid` 就是 `nil == nil` 恒真 = 纯帧
  /// 判旧，正是红线（UU远程 占旧 chase 槽位 (297,128,921,680) 会被误杀）；写成
  /// 「双侧非 nil 才比」也永不触发 = 死代码 + 骗人的注释。旧节点识别此后只剩
  /// 「CFEqual + 标题帧」双支柱，其余全靠 W1（wid=0 剔除）与 R7 动作兜底。
  /// ⛔ 修订一仍有效：空标题不作匹配理由（MC 槽位跨空间共享，误杀≈100%，空
  /// 标题窗是产品目标点名要收的群体）；空标题退化节点由 W1 兜（它 wid=0）。
  /// resolveEmptyTitles 宽高比回填会洗白退化旧节点（同槽 'ixn - 搜索' →
  /// 'Google Chrome' 实证）——按用户订正**不改**（P1 降级：不为它动
  /// collectThumbnails 返回结构，W1 的 wid=0 判定不受标题影响）。
  /// ⚠ 红线：帧匹配单独成立**永不判旧**。
  private func isPreSwitchEntryLocked(_ t: MCThumbnail) -> Bool {
    entryMatchesFingerprintLocked(t, preSwitchEntries)
  }

  private func entryMatchesFingerprintLocked(_ t: MCThumbnail, _ fingerprint: [MCThumbnail]) -> Bool {
    // 支柱1：同一 AX 节点（跨遍历身份不变）
    for old in fingerprint {
      if CFEqual(old.axElement, t.axElement) { return true }
    }
    for old in fingerprint {
      // 支柱2：帧匹配 && 标题相同（双侧非空才是「同一个标题」，两边都空 =
      // 无标题，不构成匹配理由——见修订一）。标题是按 CGWindowList 猜的
      // （ownerName/windowName 兜底），同一底层窗口能解析出不同标题，会摆动；
      // 对 resolveEmptyTitles 洗白过的退化节点仍可能失效，但它是最后一根
      // 稻草：wid=0 的由 W1 剔、误杀动作由 R7 兜。（v7.2 订正删 pid 支柱：
      // MCThumbnail.pid 恒 nil，`nil == nil` 恒真会塌成纯帧判旧——理由见
      // isPreSwitchEntryLocked 注释。）
      // ⚠ 红线：帧匹配单独成立**永不判旧**——UU远程 正落在旧 chase 的槽位
      // (297,128,921,680)，纯帧匹配会误杀当前空间真窗（v7.2 评审红线）。
      guard framesMatch(old.axFrame, t.axFrame) else { continue }
      if !t.displayTitle.isEmpty, old.displayTitle == t.displayTitle { return true }
    }
    return false
  }

  /// 帧匹配（v7.2 R2 修订三替代 Int 截断）：宽高比相对差 < 0.05 且中心距 < 8pt。
  /// 为什么不用相等：实测帧会在 131ms 内从 (297,128,921,680) 跳到
  /// (1185,383,247,164)，同槽位 1pt 漂移也会被打穿——Int() 截断太脆。
  /// 两者一起仍能区分不同槽位（槽位网格差异 ≫ 8pt / 5%）。
  private func framesMatch(_ a: CGRect, _ b: CGRect) -> Bool {
    guard a.width > 0, a.height > 0, b.width > 0, b.height > 0 else { return false }
    let ar1 = a.width / a.height, ar2 = b.width / b.height
    let arDiff = abs(ar1 - ar2) / max(ar1, ar2)
    let dx = a.midX - b.midX, dy = a.midY - b.midY
    return arDiff < 0.05 && (dx * dx + dy * dy) < 8 * 8
  }

  /// 帧签名（Int 化 minX,minY,width,height）：仅剩日志展示用（剔除日志里给人
  /// 看的槽位号），判据已换 framesMatch（v7.2）。
  private func frameSignature(_ f: CGRect) -> String {
    "\(Int(f.minX)),\(Int(f.minY)),\(Int(f.width)),\(Int(f.height))"
  }

  /// R7（v7.1→v7.2）：跨空间误杀兜底判定。判据 = 命中冻结指纹（= 上个空间的
  /// 旧节点）**或** wid 解析为 0（W1 同款判据，与 resolvedWindowID 共用）。
  /// 调用方（⌘W/⌘Q/关窗点击）据此吞掉动作。实证依据：14:09 旧空间条目带真实
  /// wid（'微信' wid=80632、'Google Chrome' wid=80584），不拦则 ⌘W 真的关掉
  /// 桌面 1 的窗。未布防会话 / 无指纹 → 指纹分支 false。
  /// wid 分支与入库 W1 **共用同一个开关** widFilterAlwaysOn：置 false 降级
  /// 「仅布防期启用」时，未布防会话不再因 wid=0 吞键——否则降级后「最小化窗口
  /// 缩略图能显示（已修）但 ⌘W 点不动（新伤）」，一行降级就不成立了。无切换
  /// 会话 434 次悬停统计零 wid=0 误触发，反例跨三代为零。
  /// AX 往返在锁外做（resolvedWindowID 自身 lock-free，读缓存窗口列表）。
  func isActionSuppressed(_ thumbnail: MCThumbnail) -> Bool {
    let filterActive: Bool
    let hitsFingerprint: Bool
    lock.lock()
    filterActive = spaceFilterActive
    // 指纹分支在锁内（无 IPC）；剑了指纹为空时不判
    hitsFingerprint = spaceFilterActive && !preSwitchEntries.isEmpty
      && entryMatchesFingerprintLocked(thumbnail, preSwitchEntries)
    lock.unlock()
    if hitsFingerprint { return true }
    // v7.4：wid 分支回退启发式判据（v7.3 严格桥判据已被 F14 证伪：fast path 在
    // macOS 27 的 MC 期对所有节点一律失败，含当前空间真窗）。与入库 W1 同款
    // 调用、同款判据；白洗节点在入库侧已被 dedup 拦掉，这里是悬停瞬态兜底。
    if widFilterAlwaysOn || filterActive {
      if let wid = resolvedWindowID(thumbnail) {
        // MDI-2 C2：确定不属于当前桌面 → 吞键（⌘W/⌘Q/关窗点击同此判据）
        if spaceVerdict(forWid: wid) == .drop { return true }
        // MDI-2 身份仲裁：低置信冒领（幽灵伪造 wid）→ 吞键，否则 ⌘W 会关错窗
        if let m = matchThumbnailToCGWindow(thumbnail: thumbnail),
           hasHigherConfidenceClaimant(thumbnail: thumbnail, wid: m.windowID,
                                       myConfidence: matchConfidence(thumbnail: thumbnail, strategy: m.strategy)) {
          return true
        }
      } else {
        return true
      }
    }
    return false
  }

  /// 唯一播种咽喉（v6→v7.2→v7.4）：两道闸并联：
  /// **W1 第一层（启发式 wid 解析，widFilterAlwaysOn 常开）**：旧节点带着它自己
  /// 空间的真实标题（'ixn - 搜索'），在屏列表里没有这个窗口 → 启发式必失败 →
  /// wid=0 剔除。v7.3 曾改用「_AXUIElementGetWindow 严格桥判据」，被第 8 次
  /// 真机失败证伪（F14：该 fast path 在 macOS 27 整个 MC 期对所有节点一律失败，
  /// 8/8 全 dead，当前桌面真窗也一样）→ 全剔 → 全桌面无点。已回退。
  /// **W1 第二层（同 wid 去重，v7.4 新增）**：白洗节点（resolveEmptyTitles 用
  /// aspectDiff<0.25 绝对值把旧槽位空标题回填成某个当前窗口名）经启发式错配上
  /// 真 wid——但它占的是旧桌面槽位，槽位宽高比与当前窗对不上（F15：ixN 1.59 vs
  /// UU远程 1.35=17.6%；缩略图保持宽高比、槽位网格差异 ≫5%）。同 wid 组里只留
  /// 宽高比一致的；**全组都不一致时全留**（退化 v7.2 行为，防槽位/窗口宽高比
  /// 系统性不一致时误杀）；同槽位重叠（当前窗恰落在旧窗腾出的槽）不去重——视觉
  /// 与快捷键都指向同一个窗，无害。
  /// 空间过滤指纹闸：spaceFilterActive 期间逐条剔除「切换前已存在条目」，**跨
  /// MC 会话保留**（v7.3：假退出不得清闸；解散 = R1 释放 / 无闸期全命中释放 /
  /// 90s backstop）。补 W1 的反向盲区（F5 错配实证：便笺 wid=81233 同刻 ≥6 槽位）。
  /// 最小化/隐藏的当前空间窗是 W1 的未闭合误报面——widFilterAlwaysOn 开关就是
  /// 为它留的一行降级路。旧节点 wid=0 **不自愈**（6.4s/23.4s/最长 42.7s ≫ 3.5s
  /// 闸窗），故入库侧过滤必须长期在线。
  /// 盲窗四规则（v7.1 R1 + v7.2 W1）：① 剔除后为空 → 丢弃；② 有非旧条目
  /// → 收下并解除盲窗+挂起；③ 到期且余量非空 → 收余量、过滤闸保持布防、
  /// 无条件解挂起；④ 到期且余量空而**幸存原批**非空（100% 命中指纹 = 切回
  /// 原空间 / 指纹污染）→ 整闸释放：幸存原批全量收、活水改写、过滤闸关闭。
  /// W1 不随释放关闭（任何一次播种都先过 W1）。到期不再有「空余量不解除挂起」
  /// 的死局（v6 整场零红点 bug，14:09 实证 8s 全黑）。
  /// v7.3/v7.4 追加：无闸期「幸存条目全命中指纹 → 整闸释放」（回到原空间即恢复），
  /// 布防期缓存清洗（mergeSnapshots 只增不减的幽灵放大器），90s backstop。
  private func admitSeed(_ results: [MCThumbnail], stamp: TimeInterval, replace: Bool) -> Bool {
    // W1（v7.2 + v7.4 去重）：wid=0 一律不收 + 同 wid 多条目只留宽高比一致的。
    // widFilterAlwaysOn = 整个 MC 会话期常开，置 false 即降级为「仅布防期启用」
    // （= 下面的 spaceFilterActive）。在进锁之前做（matchThumbnailToCGWindow 内部
    // 走 AX 往返，别抱着 inspector 锁做 IPC；它自身 lock-free，读的是
    // CGWindowHelpers 的缓存窗口列表）。被剔条目**不写任何黑名单**——下次播种重判。
    var rawResolvable = results
    if widFilterAlwaysOn || spaceFilterActive, !results.isEmpty {
      struct ResolvedEntry { let thumb: MCThumbnail; let wid: CGWindowID; let winBounds: CGRect; let confidence: Int }
      var resolvedEntries: [ResolvedEntry] = []
      var droppedUnresolvable = 0
      var droppedBySpace = 0
      var spaceDropTitles: [String] = []
      // MDI-2：当前集快照取一次（每窗 spacesForWindow IPC 在锁外做，真机 ~50µs/窗）
      lock.lock()
      let curForBatch = currentDesktopSpaces
      let staleForBatch = spaceGateStale
      lock.unlock()
      for t in results {
        guard let m = matchThumbnailToCGWindow(thumbnail: t), m.windowID != 0 else {
          droppedUnresolvable += 1
          continue
        }
        let conf = matchConfidence(thumbnail: t, strategy: m.strategy)
        var stamped = t
        stamped.matchConfidence = conf
        // MDI-2 C2：逐窗空间归属（查询与判定合一，空间成员回写条目供指纹裁剪）。
        // 判不出（API 失败/无记录/闸陈旧/无当前集）→ 放行（目标2 宁滥勿缺）。
        var entrySpaces: Set<Int64>? = nil
        if c2SpaceGateEnabled, !staleForBatch, !curForBatch.isEmpty {
          if let sp = MCWindowSignal.shared.spacesForWindow(cid: CGS_CONNECTION, wid: m.windowID) {
            entrySpaces = sp
            if !sp.isEmpty, sp.isDisjoint(with: curForBatch) {
              droppedBySpace += 1
              if spaceDropTitles.count < 8 {
                spaceDropTitles.append(t.displayTitle.isEmpty ? "<空标题>" : t.displayTitle)
              }
              continue
            }
          }
        }
        stamped.spaceIDs = entrySpaces
        resolvedEntries.append(ResolvedEntry(thumb: stamped, wid: m.windowID, winBounds: m.bounds, confidence: conf))
      }
      // 第二层：同 wid 分组去重（F15）。槽位宽高比 vs 该 wid 对应窗口真实 bounds
      // 宽高比，相对差 <5% 算一致。组内全不一致 → 全留（宽高比地基存疑时退化为
      // v7.2，绝不误杀）；有一致者 → 剔不一致的（白洗节点）。
      var byWid: [CGWindowID: [Int]] = [:]
      for (i, e) in resolvedEntries.enumerated() {
        byWid[e.wid, default: []].append(i)
      }
      // MDI-2 身份仲裁（2026-09-30 用户复测根因）：幽灵节点被回填标题/宽高比兜底
      // 伪造出当前桌面窗口的 wid → C2/W1 全被绕过 → 幽灵入库出点（桌面 2 看到
      // 桌面 3 日历的红点）。
      // ① 同 wid 组有高置信认领者（快路径/原始标题名称命中）→ 低置信认领者全剔；
      // ② 低置信条目（含独占组）必须槽位宽高比与该窗口真实 bounds 相对差 <5%，
      //    否则剔除——不再「全不一致就全留」（那是幽灵的逃生门）。真无标题窗的
      //    槽位宽高比天然与其窗口一致（MC 缩略图保宽高比），不会被冤杀。
      var keep = Set<Int>()
      var droppedForged = 0
      var forgedTitles: [String] = []
      if identityArbitrationEnabled {
        for (_, idxs) in byWid {
          let maxConf = idxs.map { resolvedEntries[$0].confidence }.max() ?? 0
          if maxConf >= 2 {
            for i in idxs {
              if resolvedEntries[i].confidence < 2 {
                droppedForged += 1
                if forgedTitles.count < 8 { forgedTitles.append(resolvedEntries[i].thumb.displayTitle) }
              } else {
                keep.insert(i)
              }
            }
          } else {
            for i in idxs {
              let e = resolvedEntries[i]
              let slotAspect = e.thumb.axFrame.width / max(e.thumb.axFrame.height, 1)
              let winAspect = e.winBounds.width / max(e.winBounds.height, 1)
              let diff = abs(slotAspect - winAspect) / max(slotAspect, winAspect)
              if diff < dedupAspectTolerance {
                keep.insert(i)
              } else {
                droppedForged += 1
                if forgedTitles.count < 8 {
                  forgedTitles.append("\(e.thumb.displayTitle)(槽位宽高比差 \(String(format: "%.1f%%", diff * 100)))")
                }
              }
            }
          }
        }
        if droppedForged > 0 {
          Logger.info("Space gate(identity): dropped \(droppedForged)/\(results.count) forged-claim entries (低置信冒领/宽高比不符): \(forgedTitles.joined(separator: " | "))", module: "DockAX")
        }
      } else {
        keep = Set(resolvedEntries.indices)
      }
      var droppedDup = 0
      for (wid, idxs) in byWid where idxs.count > 1 {
        var consistent: [Int] = []
        var inconsistent: [(i: Int, diff: CGFloat)] = []
        var maxDiff: CGFloat = 0
        for i in idxs {
          let e = resolvedEntries[i]
          let slotAspect = e.thumb.axFrame.width / max(e.thumb.axFrame.height, 1)
          let winAspect = e.winBounds.width / max(e.winBounds.height, 1)
          let diff = abs(slotAspect - winAspect) / max(slotAspect, winAspect)
          maxDiff = max(maxDiff, diff)
          if diff < dedupAspectTolerance { consistent.append(i) } else { inconsistent.append((i, diff)) }
        }
        // 无论剔不剔都打一条：下一轮测试直接读出宽高比地基是否成立（全一致=没漏可判；
        // 全不一致=该调 tolerance 或换判据）
        Logger.info("Space filter: dedup wid=\(wid) group=\(idxs.count) kept=\(consistent.isEmpty ? idxs.count : consistent.count) maxDiff=\(String(format: "%.1f%%", maxDiff * 100))", module: "DockAX")
        if consistent.isEmpty { continue }
        for (i, diff) in inconsistent {
          keep.remove(i)
          droppedDup += 1
          Logger.info("Space filter: dedup dropped same-wid entry (slot aspect \(String(format: "%.1f%%", diff * 100)) off window bounds) title='\(resolvedEntries[i].thumb.displayTitle)' frame=\(frameSignature(resolvedEntries[i].thumb.axFrame))", module: "DockAX")
        }
      }
      rawResolvable = resolvedEntries.indices.filter { keep.contains($0) }.map { resolvedEntries[$0].thumb }
      if droppedUnresolvable > 0 {
        Logger.info("Space filter: dropped \(droppedUnresolvable) unresolvable (wid=0) entries of \(results.count) (always=\(widFilterAlwaysOn))", module: "DockAX")
      }
      if droppedBySpace > 0 {
        Logger.info("Space gate(C2): dropped \(droppedBySpace)/\(results.count) entries not on current desktop(s) cur=[\(curForBatch.sorted().map(String.init).joined(separator: ","))]: \(spaceDropTitles.joined(separator: " | "))", module: "DockAX")
      }
      if droppedDup > 0 {
        Logger.info("Space filter: dedup dropped \(droppedDup) same-wid entries of \(results.count) (always=\(widFilterAlwaysOn))", module: "DockAX")
      }
    }
    // MDI-2 C2 缓存清洗：确定不属于当前桌面的缓存条目直接出局（正向判据，安全；
    // 与布防期指纹清洗并联，未布防会话也生效——幽灵节点滞留缓存会让 hover 命中
    // 幽灵槽位画出上个桌面的红点，正是 2026-09-30 用户报修现象）。IPC 在锁外做。
    var spaceDropElements: [AXUIElement] = []
    lock.lock()
    let cacheForSpaceScan = cachedThumbnails
    let gateStaleNow = spaceGateStale
    let curSpacesNow = currentDesktopSpaces
    lock.unlock()
    if c2SpaceGateEnabled, !gateStaleNow, !curSpacesNow.isEmpty, !cacheForSpaceScan.isEmpty {
      for t in cacheForSpaceScan {
        if let m = matchThumbnailToCGWindow(thumbnail: t), m.windowID != 0,
           spaceVerdict(forWid: m.windowID) == .drop {
          spaceDropElements.append(t.axElement)
        }
      }
    }
    lock.lock()
    defer { lock.unlock() }
    if !spaceDropElements.isEmpty {
      let beforeSpacePrune = cachedThumbnails.count
      cachedThumbnails.removeAll { t in spaceDropElements.contains { CFEqual($0, t.axElement) } }
      let spacePruned = beforeSpacePrune - cachedThumbnails.count
      if spacePruned > 0 {
        Logger.info("Space gate(C2): pruned \(spacePruned) stale cache entries not on current desktop(s)", module: "DockAX")
      }
    }
    // v7.3 backstop：跨会话携带的闸到期即解散（只留常开 W1；正常由下面两条释放
    // 路径提前解散，走不到这里）
    if spaceFilterActive && Date().timeIntervalSince1970 >= armFilterUntil {
      spaceFilterActive = false
      preSwitchEntries = []
      Logger.info("Space filter: \(Int(spaceFilterBackstop))s backstop expired — disarming filter (W1 stays on)", module: "DockAX")
    }
    var incoming = rawResolvable
    var wasGate = false
    var didRelease = false
    if spaceFilterActive && !incoming.isEmpty {
      var kept: [MCThumbnail] = []
      var dropped: [String] = []
      for t in incoming {
        if isPreSwitchEntryLocked(t) {
          // 剔除日志带标题（v7.1 R5 提到 INFO）：Release 只见 INFO，真机测试
          // 要能直接核对「谁被当成旧节点剔掉了」
          dropped.append(t.displayTitle.isEmpty ? "<空标题>\(frameSignature(t.axFrame))" : t.displayTitle)
        } else {
          kept.append(t)
        }
      }
      if !dropped.isEmpty {
        Logger.info("Space filter: dropped \(dropped.count)/\(results.count) pre-switch entries: \(dropped.joined(separator: " | "))", module: "DockAX")
      }
      incoming = kept
    }
    if spaceGateActive {
      wasGate = true
      if Date().timeIntervalSince1970 >= spaceGateUntil {
        spaceGateActive = false
        if incoming.isEmpty && !rawResolvable.isEmpty {
          // R1 到期自愈：过滤后余量为空而**可解析**原批非空 = 内容 100% 命中
          // 冻结指纹（用户切回了原空间，或指纹被 pre-arm 播种污染）→ **整闸释放**。
          // v7.2：信任面 = 剔除 wid=0 后的原批（rawResolvable）——W1 常开、不随
          // 释放关闭，旧空间条目本来就解析不出 wid，若信任全量 results 等于把
          // 漏网之鱼放回来。这把 v6「空余量到期不解除挂起 → hover 兜底被挡 →
          // 整场零红点且 ⌘W 失灵」（14:09:26–34 实证 8 秒全黑）从永久压成 ≤3.5s，
          // 也是「切回原空间」场景的自愈路径。
          incoming = rawResolvable
          spaceFilterActive = false
          preSwitchEntries = []
          Logger.info("Space gate expired with empty remainder — releasing filter, trusting raw batch (\(rawResolvable.count))", module: "DockAX")
        } else {
          // R1：到期**无条件**解除挂起（v6 bug：空余量到期不解除 → hover 兜底
          // 被 fetchSuspended 挡死 → 整场零红点）。余量非空照常收、过滤闸保持
          // 布防（冻结指纹仍代表"刚离开的空间"，驻留期不动）；可解析原批也为空
          // （空桌面真数据，或本批全是 wid=0 旧节点——忠实数据继续靠 W1 挡）则
          // 什么都不收，闸保持，靠后续 hover 兜底/重扫自愈——不卡死。
          fetchSuspended = false
          Logger.info("Space gate expired — trusting remainder (\(incoming.count))", module: "DockAX")
        }
      } else if incoming.isEmpty {
        Logger.info("Space gate: no fresh entries (all pre-switch/empty) discarded", module: "DockAX")
        return false
      } else {
        spaceGateActive = false
        Logger.info("Space gate satisfied: fresh content (\(incoming.count)/\(results.count)) accepted", module: "DockAX")
      }
    }
    // v7.3/v7.4 无闸期释放（跨会话携带的闸，或上次切换遗留的闸）：本批**所有
    // 幸存条目（过 W1+dedup）都命中指纹** = 指纹描述的就是当前空间（用户回到原
    // 空间——当前窗口按标题+槽位全部撞上旧指纹）→ 整闸释放，立即恢复红点，否则
    // 这些**当前**窗口会被误剔到 backstop 到期。混入任何一条不命中的幸存条目 =
    // 真混合批，不释放（继续靠指纹剔旧节点）。空批不进这里（vacuous 全命中，
    // 正是 v6「空批吃掉标志位」坑）。
    if spaceFilterActive && !spaceGateActive && incoming.isEmpty && !rawResolvable.isEmpty {
      incoming = rawResolvable
      spaceFilterActive = false
      preSwitchEntries = []
      didRelease = true
      Logger.info("Space filter released — all \(rawResolvable.count) surviving entries matched fingerprint (returned to fingerprint space), trusting them", module: "DockAX")
    }
    guard stamp >= Self.lastSeedStamp else { return false }
    if !incoming.isEmpty {
      // 滚动活水（v7→v7.1 R6）：每次非空播种更新为**过滤后**的 incoming——
      // 与活动缓存解耦（MC 退出清空不丢）；仅作布防指纹源，不作剔除判据。
      // 唯一无法预布防的写入路径 = checkMissionControlActive 收尾的
      // seedIfNewer（激活判定依赖它的遍历结果，布防只能发生在它之后）；若本次
      // 要布防，armWithFingerprint 会把活水回滚成冻结指纹（该播种发生在闸存在
      // 之前，其缓存条目也一并被清空抹掉，不算数）。不布防时该播种就是本空间
      // 真内容，照常入活水。R1/无闸释放路径的活水改写 = 下面的 incoming（=原批）。
      lastAdmittedEntries = incoming
      lastAdmittedTitles = Set(incoming.map { $0.displayTitle }.filter { !$0.isEmpty })
    }
    // v7.3/v7.4：布防期同步清洗缓存旧节点。mergeSnapshots 只增不减（幽灵放大器：
    // 新批没覆盖的旧条目整场留着），布防期必须洗——只洗布防期：未布防会话的
    // 当前空间窗可能因 100ms 列表缓存瞬断，洗了会闪。
    if spaceFilterActive {
      let beforePrune = cachedThumbnails.count
      cachedThumbnails.removeAll { t in
        isPreSwitchEntryLocked(t) || resolvedWindowID(t) == nil
      }
      let pruned = beforePrune - cachedThumbnails.count
      if pruned > 0 {
        Logger.info("Space filter: pruned \(pruned) stale cache entries (armed residency)", module: "DockAX")
      }
    }
    cachedThumbnails = replace ? incoming : mergeSnapshots(existing: cachedThumbnails, incoming: incoming)
    lastCacheTime = Date()
    Self.lastSeedStamp = stamp
    // 闸期内收下真实内容（或到期信任/无闸释放）：解除挂起（空桌面真数据保持挂起，hover nil）
    if (wasGate || didRelease) && !incoming.isEmpty {
      fetchSuspended = false
    }
    return true
  }

  // MARK: - 打开后补扫到稳定（DOT-1-补2，2026-09-22 用户裁定）

  /// 用户实测：开场只扫 0/0.5/1.5s 三次时列表不完整；移到顶部桌面条触发布局变化
  /// 补扫一次后红点从此稳定。故打开后**补扫到列表不再变化**为止，稳定或超时即停。
  /// 仅 MC 刚打开约 3s 内付费；稳定后与空闲期零扫描（R1）。
  private var settleToken: UInt64 = 0

  /// 开始补扫。interval=两次补扫间隔；window=最长持续时间。
  func startSnapshotSettle(interval: TimeInterval = 0.4, window: TimeInterval = 3.2) {
    settleToken &+= 1
    let token = settleToken
    scheduleSettleStep(token: token, remaining: window, interval: interval, lastSig: nil, stableCount: 0)
  }

  private func scheduleSettleStep(token: UInt64, remaining: TimeInterval, interval: TimeInterval, lastSig: String?, stableCount: Int) {
    guard remaining > 0 else {
      Logger.info("MC snapshot settle window ended (lastSig=\(lastSig ?? "nil"))", module: "DockAX")
      return
    }
    // 走 force 多槽：不与 miss-heal/布局变化的重扫互相取消
    scheduleSnapshotRefresh(delay: interval, force: true) { [weak self] in
      guard let self, token == self.settleToken else { return }
      let sig = self.snapshotSignature()
      // === MDI-1 根因二补：空快照不算「已稳定」===
      // 实证：68 次 settle 里 42 次签名是 `0:`（空缓存），被判定为 settled 后
      // **补扫立即收工**，而真实缩略图在 0.3–7s 后才陆续到达 → 无缝重扫行为。
      // 只有非空且连续 2 次一致才算收敛；空则继续按 interval 重扫，直到窗口到期。
      let isEmpty = sig.hasPrefix("0:")
      var stable = stableCount
      if let lastSig, sig == lastSig, !isEmpty {
        stable += 1
      } else {
        stable = 0
      }
      if isEmpty {
        Logger.info("MC snapshot still empty at settle step (\(String(format: "%.1f", remaining))s left) — keep rescanning", module: "DockAX")
      }
      // 连续 2 次签名一致（且非空）= 列表不再变化
      if stable >= 2 {
        Logger.info("MC snapshot settled (\(sig))", module: "DockAX")
        return
      }
      self.scheduleSettleStep(
        token: token,
        remaining: remaining - interval,
        interval: interval,
        lastSig: sig,
        stableCount: stable
      )
    }
  }

  /// 快照签名：条目数 + 排序后的标题/几何。两次一致即视为稳定。
  private func snapshotSignature() -> String {
    lock.lock()
    let thumbs = cachedThumbnails
    lock.unlock()
    let parts = thumbs
      .map { t in
        "\(t.displayTitle)|\(Int(t.axFrame.minX)),\(Int(t.axFrame.minY)),\(Int(t.axFrame.width)),\(Int(t.axFrame.height))"
      }
      .sorted()
    return "\(thumbs.count):" + parts.joined(separator: ";")
  }

  /// 取消在途的延迟快照重遍历（MC 退出时调用）。含 force 多槽（DOT-1-补）。
  func cancelScheduledRefresh() {
    refreshWorkItem?.cancel()
    refreshWorkItem = nil
    for (_, work) in forceRefreshItems { work.cancel() }
    forceRefreshItems.removeAll()
  }

  /// 立即失效缩略图缓存。macOS 27 关闭/最小化窗口后剩余缩略图会重排，
  /// 下一次 hover 查询重新遍历 AX 树（调用方保留 overlay，避免空窗期灭点）。
  func invalidateCache() {
    lock.lock()
    cachedThumbnails = []
    lastCacheTime = .distantPast
    lock.unlock()
    Logger.debug("Thumbnail cache invalidated (reflow expected)", module: "DockAX")
  }

  private func collectLargeThumbnailSizes(element: AXUIElement, screens: [CGRect], fallbackArea: CGFloat, sizes: inout [CGSize], depth: Int) {
    guard depth < 15, sizes.count < 20 else { return }

    let title = getStringAttribute(element, kAXTitleAttribute) ?? ""
    // 跳过 Spaces Bar 子树（兼容 macOS 14/15 Dock 与 macOS 26+ WindowManager）
    if title == "Spaces Bar" { return }

    if !title.isEmpty,
       let pos = getPointAttribute(element, kAXPositionAttribute),
       let size = getSizeAttribute(element, kAXSizeAttribute),
       size.width > 50, size.height > 50 {
      let frame = CGRect(origin: pos, size: size)
      let area = size.width * size.height
      let areaRatio = area / screenAreaForThumbnail(frame, frames: screens, fallbackArea: fallbackArea)
      if areaRatio > 0.003, areaRatio < 0.6,
         frameIntersectsAnyScreen(frame, frames: screens) {
        sizes.append(size)
      }
    }

    var childrenRef: AnyObject?
    guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenRef) == .success,
          let children = childrenRef as? [AXUIElement] else { return }

    for child in children {
      collectLargeThumbnailSizes(element: child, screens: screens, fallbackArea: fallbackArea, sizes: &sizes, depth: depth + 1)
    }
  }

  func getThumbnailAt(mouseLocation: CGPoint) -> MCThumbnail? {
    let thumbnails = getCachedThumbnails()
    return hitTest(thumbnails: thumbnails, mouseLocation: mouseLocation)
  }

  /// 悬停路径专用（2026-09-18 快照制）：只查本地缓存，**绝不刷新**——
  /// 快照由「MC 激活双遍历 + 关闭/退出窗口后的延迟重遍历」维护（用户裁定），
  /// 悬停期间零 AX 遍历、零 TTL 过期逻辑，命中判定即本地 frame 测试（最快）。
  /// 缓存为空（无任何快照）才同步取一次兜底。
  func getThumbnailAtForHover(mouseLocation: CGPoint) -> MCThumbnail? {
    lock.lock()
    let cached = cachedThumbnails
    let suspended = fetchSuspended
    lock.unlock()
    if cached.isEmpty {
      // MC 退出后缓存被显式清空：不再兜底 fetch（退出动画期的脏缩略图曾
      // 重新播种并撑住内容区域守卫，导致红点残留——2026-09-20 实证）
      guard !suspended else { return nil }
      let thumbs = fetchThumbnails()
      // 兜底取数也过唯一播种咽喉（v5）：直写会绕过切桌面闸
      _ = admitSeed(thumbs, stamp: Date().timeIntervalSince1970, replace: false)
      lock.lock()
      let seeded = cachedThumbnails
      lock.unlock()
      if seeded.isEmpty { return nil }
      return hitTest(thumbnails: seeded, mouseLocation: mouseLocation)
    }
    return hitTest(thumbnails: cached, mouseLocation: mouseLocation)
  }

  /// 立即重遍历一次并播种快照（AX 遍历在后台队列执行）
  /// onSeeded：在主线程回调一次（DOT-1：miss-heal 闭环，调用方补 hover）
  func refreshSnapshotNow(onSeeded: (() -> Void)? = nil) {
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      guard let self else { return }
      let stamp = Date().timeIntervalSince1970   // 遍历开始时间（早于主线程新遍历时丢弃）
      let thumbs = self.fetchThumbnails()
      self.seedIfNewer(thumbs, stamp: stamp)
      if let onSeeded {
        DispatchQueue.main.async { onSeeded() }
      }
    }
  }

  /// 延迟重遍历（合并去抖 + 最小间隔 1s）。DOT-1：间隔不足时不再整单丢弃，
  /// 而是推迟到满足最小间隔——「本该有红点却没有」的自愈不会被 1s 门闩饿死。
  /// force=true 跳过节流，用于激活时的确定性双遍历。默认 0.6s 覆盖关闭后的重排动画。
  /// DOT-1-补：force 任务**不共用单槽**——原先 0.5s/1.5s 双遍历后者 cancel 前者，
  /// 激活后前 1.5s 只剩一次重扫（随机缺窗的直接放大器）。
  private var refreshWorkItem: DispatchWorkItem?
  private var forceRefreshItems: [UUID: DispatchWorkItem] = [:]
  nonisolated(unsafe) private static var lastRefreshAt: TimeInterval = 0
  func scheduleSnapshotRefresh(delay: TimeInterval = 0.6, force: Bool = false, onSeeded: (() -> Void)? = nil) {
    var effectiveDelay = delay
    if !force {
      let minGapRemaining = 1.0 - (Date().timeIntervalSince1970 - Self.lastRefreshAt)
      if minGapRemaining > 0 {
        effectiveDelay = max(delay, minGapRemaining)
      }
    }
    if force {
      let token = UUID()
      let work = DispatchWorkItem { [weak self] in
        self?.forceRefreshItems.removeValue(forKey: token)
        Self.lastRefreshAt = Date().timeIntervalSince1970
        self?.refreshSnapshotNow(onSeeded: onSeeded)
      }
      forceRefreshItems[token] = work
      DispatchQueue.main.asyncAfter(deadline: .now() + effectiveDelay, execute: work)
      return
    }
    refreshWorkItem?.cancel()
    let work = DispatchWorkItem { [weak self] in
      Self.lastRefreshAt = Date().timeIntervalSince1970
      self?.refreshSnapshotNow(onSeeded: onSeeded)
    }
    refreshWorkItem = work
    DispatchQueue.main.asyncAfter(deadline: .now() + effectiveDelay, execute: work)
  }


  /// 快照种子守卫（2026-09-18）：后台遍历与主线程遍历并发时，只接受开始时间
  /// 更新的结果——旧遍历后完成不得覆盖新快照（副屏缩略图被旧快照覆盖的根因）。
  /// DOT-1-补（2026-09-22）：**不完整遍历不得抹掉旧窗**。MC 动画/重排途中 AX 可能
  /// 漏扫若干节点；原先整表替换会让「本次会话随机某个窗」永久失联（用户实测
  /// 每次打开 MC 故障窗都不同）。以新结果为准更新 frame，对旧有而新无的条目
  /// 按 axElement/标题+邻近 frame 合并保留。窗口关闭路径会走 invalidateCache
  /// 清空，不会靠本合并变成幽灵窗。
  nonisolated(unsafe) private static var lastSeedStamp: TimeInterval = 0
  private func seedIfNewer(_ results: [MCThumbnail], stamp: TimeInterval) {
    // 唯一播种咽喉（v5）：闸三规则 + stamp 序 + 合并全在 admitSeed
    _ = admitSeed(results, stamp: stamp, replace: false)
  }

  /// 快照合并：健康遍历（条目不减）直接替换；出现缺洞时把旧条目补回，避免随机丢窗。
  /// 快照合并：incoming 帧优先；旧有而新无按 axElement/标题+邻近 frame 保留。
  /// - Note: 补8。原先「incoming 变多则整表替换」会在动画脏遍历时抹掉真窗，
  ///   进行性「越来越多窗无点」。关闭路径必须 invalidateCache，防幽灵窗。
  private func mergeSnapshots(existing: [MCThumbnail], incoming: [MCThumbnail]) -> [MCThumbnail] {
    guard !existing.isEmpty else { return incoming }
    if incoming.isEmpty { return existing }

    var merged = incoming
    for old in existing {
      let covered = merged.contains { m in
        if CFEqual(m.axElement, old.axElement) { return true }
        if m.displayTitle == old.displayTitle, !m.displayTitle.isEmpty,
           m.axFrame.intersects(old.axFrame.insetBy(dx: -4, dy: -4)) {
          return true
        }
        return false
      }
      if !covered {
        merged.append(old)
      }
    }
    return merged
  }

  /// 鼠标是否仍在 MC 内容区域内（2026-09-18 用户方案 A：快速移动跨越缩略图缝隙时
  /// 悬停瞬时未命中，只要鼠标还在全部缩略图的包围盒内就保持红点，不隐藏——
  /// 缝隙闪烁彻底消失；鼠标真正离开 MC 区域才隐藏）。
  /// ⚠ 坐标系：缓存 frame 是 CG/AX 空间（左上原点），鼠标从 AppKit 空间转换
  /// （cgY = 主屏高 - appkitY，同 multiScreenContext 的转换）。
  func mouseInContentArea(appKitMouse: CGPoint) -> Bool {
    lock.lock()
    let thumbs = cachedThumbnails
    lock.unlock()
    guard !thumbs.isEmpty else { return false }
    // DOT-2b：与 CGWindowHelpers 同一套 zeroY（origin==(0,0) 屏）
    let primaryHeight = CGWindowHelpers.globalMaxScreenY()
    let cgMouse = CGPoint(x: appKitMouse.x, y: primaryHeight - appKitMouse.y)
    var union = thumbs[0].axFrame
    for t in thumbs.dropFirst() { union = union.union(t.axFrame) }
    return union.insetBy(dx: -30, dy: -30).contains(cgMouse)
  }

  /// 缓存命中判定（纯本地，无 AX 调用）。
  /// - Parameter thumbnails: 当前快照
  /// - Parameter mouseLocation: AppKit 鼠标（左下原点），内部转 CG
  /// - Returns: 命中缩略图；其 axFrame **就是命中框**，显示层必须与之对齐
  /// - Note: DOT-1-补6。命中只认 axFrame（外扩 8pt，多命中取面积最小）；
  ///   缝隙 nearest≤12pt 仅软命中防灭点。显示勿另取一套几何，否则多窗重排丢点。
  private func hitTest(thumbnails: [MCThumbnail], mouseLocation: CGPoint) -> MCThumbnail? {
    guard !thumbnails.isEmpty else { return nil }

    let cgMouse = CGWindowHelpers.flippedPointToCG(mouseLocation)
    var bestMatch: MCThumbnail?
    var bestArea: CGFloat = .greatestFiniteMagnitude

    for thumb in thumbnails {
      let hitFrame = thumb.axFrame.insetBy(dx: -8, dy: -8)
      if hitFrame.contains(cgMouse) {
        let area = thumb.axFrame.width * thumb.axFrame.height
        if area < bestArea {
          bestArea = area
          bestMatch = thumb
        }
      }
    }

    if let match = bestMatch {
      Logger.debug("AX-HIT: cgMouse=\(cgMouse) thumb=\(match.axFrame) title=\(match.title)", module: "DockAX")
      return match
    }

    // 严格 contains 未命中（缩略图缝隙）：取矩形距离 ≤12pt 的最近缩略图，避免划过间隙灭点。
    // 不用更大半径粘住已移走的源窗（DOT-1-补）。
    if let nearest = nearestThumbnail(to: cgMouse, in: thumbnails, maxDistance: 12) {
      return nearest
    }
    return nil
  }

  /// 鼠标到缩略图边缘距离 ≤ maxDistance 时返回最近的一块（pt）。
  /// 用「到矩形的距离」而非中心距：大缩略图外侧很近也应命中。
  private func nearestThumbnail(to cgMouse: CGPoint, in thumbnails: [MCThumbnail], maxDistance: CGFloat) -> MCThumbnail? {
    var best: MCThumbnail?
    var bestDist = maxDistance
    for thumb in thumbnails {
      let r = thumb.axFrame
      let dx = max(r.minX - cgMouse.x, 0, cgMouse.x - r.maxX)
      let dy = max(r.minY - cgMouse.y, 0, cgMouse.y - r.maxY)
      let dist = (dx * dx + dy * dy).squareRoot()
      if dist <= bestDist {
        bestDist = dist
        best = thumb
      }
    }
    if let match = best {
      Logger.debug("AX-NEAR: cgMouse=\(cgMouse) thumb=\(match.axFrame) title=\(match.title)", module: "DockAX")
    }
    return best
  }

  func matchThumbnailToCGWindow(thumbnail: MCThumbnail) -> (pid: pid_t, windowID: CGWindowID, ownerName: String, windowName: String?, bounds: CGRect, strategy: MatchStrategy)? {
    guard let windowList = CGWindowHelpers.getCachedWindowList() else {
      return nil
    }

    // 快路径（2026-09-22 红点基石：全窗口支持快捷键）：AX 元素直接取 CGWindowID
    // ——小窗/辅助窗/无标题窗都命中（旧标题+宽高比启发式对小窗失效，兜底 pid=0
    // 导致 ⌘Q/⌘W 无响应）。优先快照已有 wid/pid，其次 _AXUIElementGetWindow。
    var axWID: CGWindowID = thumbnail.windowID ?? 0
    if axWID == 0 {
      var tmp: CGWindowID = 0
      if _AXUIElementGetWindow(thumbnail.axElement, &tmp) == .success { axWID = tmp }
    }
    if axWID != 0 {
      for w in windowList {
        guard let windowID = CGWindowHelpers.parseWindowID(from: w), windowID == axWID,
              let pid = CGWindowHelpers.parsePID(from: w),
              let ownerName = CGWindowHelpers.parseOwnerName(from: w) else { continue }
        let bounds = CGWindowHelpers.parseBounds(from: w) ?? thumbnail.axFrame
        let wName = CGWindowHelpers.parseWindowName(from: w)
        Logger.debug("MATCH: AX 快路径 wid=\(axWID) -> \(ownerName)", module: "DockAX")
        return (pid: pid, windowID: windowID, ownerName: ownerName, windowName: wName, bounds: bounds, strategy: .fast)
      }
      // 窗口列表暂缺该 wid（动画中）：用快照 pid 构造最小可用匹配（快捷键可用）
      if let pid = thumbnail.pid, pid != 0 {
        return (pid: pid, windowID: axWID, ownerName: thumbnail.displayTitle, windowName: thumbnail.title, bounds: thumbnail.axFrame, strategy: .fast)
      }
    }

    let title = thumbnail.displayTitle
    let thumbAspect = thumbnail.axFrame.width / max(thumbnail.axFrame.height, 1)
    Logger.debug("MATCH: axTitle='\(thumbnail.title)' displayTitle='\(title)' aspect=\(String(format: "%.2f", thumbAspect))", module: "DockAX")

    var candidates: [(window: [String: Any], bounds: CGRect, pid: pid_t, ownerName: String, windowID: CGWindowID, windowName: String?)] = []
    for w in windowList {
      guard let pid = CGWindowHelpers.parsePID(from: w) else { continue }
      guard CGWindowHelpers.parseIsOnScreen(from: w) else { continue }
      guard CGWindowHelpers.parseLayer(from: w) == 0 else { continue }
      guard let name = CGWindowHelpers.parseOwnerName(from: w) else { continue }
      if ["Dock", "程序坞", "WindowServer", "Window Server"].contains(name) { continue }
      guard let bounds = CGWindowHelpers.parseBounds(from: w), bounds.width >= 40, bounds.height >= 40 else { continue }
      guard let windowID = CGWindowHelpers.parseWindowID(from: w) else { continue }
      let wName = CGWindowHelpers.parseWindowName(from: w)
      candidates.append((window: w, bounds: bounds, pid: pid, ownerName: name, windowID: windowID, windowName: wName))
      Logger.debug("  CAND: owner='\(name)' wName='\(wName ?? "nil")' wid=\(windowID) aspect=\(String(format: "%.2f", bounds.width / max(bounds.height, 1)))", module: "DockAX")
    }

    // MARK: Helper - 宽高比相似判断

    func hasSimilarAspectRatio(_ c: (window: [String: Any], bounds: CGRect, pid: pid_t, ownerName: String, windowID: CGWindowID, windowName: String?)) -> Bool {
      let winAspect = c.bounds.width / max(c.bounds.height, 1)
      return abs(thumbAspect - winAspect) < 0.3
    }

    // MARK: Helper - 宽高比最优匹配

    func bestAspectMatch(from pool: [(window: [String: Any], bounds: CGRect, pid: pid_t, ownerName: String, windowID: CGWindowID, windowName: String?)]) -> (window: [String: Any], bounds: CGRect, pid: pid_t, ownerName: String, windowID: CGWindowID, windowName: String?)? {
      guard !pool.isEmpty else { return nil }
      return pool.min { a, b in
        let aspectA = a.bounds.width / max(a.bounds.height, 1)
        let aspectB = b.bounds.width / max(b.bounds.height, 1)
        return abs(aspectA - thumbAspect) < abs(aspectB - thumbAspect)
      }
    }

    // MDI-2c 显示亲和（多屏身份判别，2026-09-30 用户复测：外接屏 Safari 红点
    // 概率性消失）：MC 按屏分网格，缩略图槽位落在哪块屏，就只在那块屏的窗口里
    // 匹配。同应用跨屏双胞胎（本机实证：主屏桌面 2 与外接屏各有一个
    // 「Safari浏览器」，同一槽位身份在 wid=145/1032 间摆动）靠 ownerName+宽高比
    // 破平是掷骰子：错绑到另一屏同名窗后，身份仲裁/宽高比硬门槛会把真条目当
    // 冒领杀掉 → 该窗红点概率性消失。槽位与窗口同处一屏是结构性事实；判不出
    //（槽位不在任何屏内 / 该屏无候选）→ 回退全量候选（旧行为）。
    let matchScreens = multiScreenContext.frames
    let thumbCenter = CGPoint(x: thumbnail.axFrame.midX, y: thumbnail.axFrame.midY)
    let thumbOnScreens = matchScreens.filter { $0.contains(thumbCenter) }
    if !thumbOnScreens.isEmpty {
      let sameDisplay = candidates.filter { c in
        let cc = CGPoint(x: c.bounds.midX, y: c.bounds.midY)
        return thumbOnScreens.contains { $0.contains(cc) }
      }
      if !sameDisplay.isEmpty {
        Logger.debug("MATCH: display affinity → \(sameDisplay.count)/\(candidates.count) candidates on same screen", module: "DockAX")
        candidates = sameDisplay
      }
    }

    // === 匹配策略（按优先级递减）===

    // 当 titleSource == .resolvedFromOwner 时，标题来自 ownerName，不可靠
    // 不应参与 windowName 精确匹配（否则会匹配到同应用的错误窗口）
    let titleIsReliable = thumbnail.titleSource == .original

    if !title.isEmpty {

      if titleIsReliable {
        // 1. windowName 精确匹配（仅原始标题才尝试）
        let wNameExact = candidates.filter { c in
          guard let wName = c.windowName, !wName.isEmpty else { return false }
          return title == wName
        }
        if wNameExact.count == 1 {
          let m = wNameExact[0]
          Logger.debug("MATCH: windowName exact -> \(m.ownerName)/\(m.windowName ?? "") wid=\(m.windowID)", module: "DockAX")
          return (pid: m.pid, windowID: m.windowID, ownerName: m.ownerName, windowName: m.windowName, bounds: m.bounds, strategy: .name)
        }
        if wNameExact.count > 1, let m = bestAspectMatch(from: wNameExact) {
          Logger.debug("MATCH: windowName exact+aspect -> \(m.ownerName)/\(m.windowName ?? "") wid=\(m.windowID)", module: "DockAX")
          return (pid: m.pid, windowID: m.windowID, ownerName: m.ownerName, windowName: m.windowName, bounds: m.bounds, strategy: .name)
        }
      } else {
        Logger.debug("MATCH: skipping windowName strategies (titleSource=resolvedFromOwner)", module: "DockAX")
      }

      // 2. ownerName 精确匹配（始终尝试，因为 ownerName 匹配依赖宽高比来区分窗口）
      let ownerExact = candidates.filter { $0.ownerName == title }
      if ownerExact.count == 1 {
        let m = ownerExact[0]
        Logger.debug("MATCH: ownerName exact -> \(m.ownerName) wid=\(m.windowID)", module: "DockAX")
        return (pid: m.pid, windowID: m.windowID, ownerName: m.ownerName, windowName: m.windowName, bounds: m.bounds, strategy: .name)
      }
      if ownerExact.count > 1 {
        // 多个同应用窗口：先按宽高比过滤，再用最优匹配
        let filtered = ownerExact.filter(hasSimilarAspectRatio)
        if filtered.count == 1 {
          let m = filtered[0]
          Logger.debug("MATCH: ownerName exact+aspect -> \(m.ownerName)/\(m.windowName ?? "nil") wid=\(m.windowID)", module: "DockAX")
          return (pid: m.pid, windowID: m.windowID, ownerName: m.ownerName, windowName: m.windowName, bounds: m.bounds, strategy: .name)
        }
        if filtered.count > 1, let m = bestAspectMatch(from: filtered) {
          Logger.debug("MATCH: ownerName exact+bestAspect -> \(m.ownerName)/\(m.windowName ?? "nil") wid=\(m.windowID)", module: "DockAX")
          return (pid: m.pid, windowID: m.windowID, ownerName: m.ownerName, windowName: m.windowName, bounds: m.bounds, strategy: .name)
        }
        // 无宽高比相似候选 → 从全部 ownerExact 中选最优宽高比
        if let m = bestAspectMatch(from: ownerExact) {
          Logger.debug("MATCH: ownerName exact (no aspect filter) -> \(m.ownerName)/\(m.windowName ?? "nil") wid=\(m.windowID)", module: "DockAX")
          return (pid: m.pid, windowID: m.windowID, ownerName: m.ownerName, windowName: m.windowName, bounds: m.bounds, strategy: .name)
        }
        Logger.debug("MATCH: ownerName exact but no match found, skipping", module: "DockAX")
      }

      if titleIsReliable {
        // 3. windowName 包含匹配（仅原始标题才尝试）
        let wNameContains = candidates.filter { c in
          guard let wName = c.windowName, !wName.isEmpty, wName.count >= 2 else { return false }
          return wName.contains(title) || title.contains(wName)
        }
        if wNameContains.count == 1 {
          let m = wNameContains[0]
          Logger.debug("MATCH: windowName contains -> \(m.ownerName)/\(m.windowName ?? "") wid=\(m.windowID)", module: "DockAX")
          return (pid: m.pid, windowID: m.windowID, ownerName: m.ownerName, windowName: m.windowName, bounds: m.bounds, strategy: .name)
        }
        if wNameContains.count > 1, let m = bestAspectMatch(from: wNameContains) {
          Logger.debug("MATCH: windowName contains+aspect -> \(m.ownerName)/\(m.windowName ?? "") wid=\(m.windowID)", module: "DockAX")
          return (pid: m.pid, windowID: m.windowID, ownerName: m.ownerName, windowName: m.windowName, bounds: m.bounds, strategy: .name)
        }
      }

      // 4. ownerName 包含匹配（始终尝试）
      let ownerContains = candidates.filter {
        let name = $0.ownerName
        guard name.count >= 2 else { return false }
        return title.contains(name) || name.contains(title)
      }
      if ownerContains.count == 1 {
        let m = ownerContains[0]
        Logger.debug("MATCH: ownerContains -> \(m.ownerName) wid=\(m.windowID)", module: "DockAX")
        return (pid: m.pid, windowID: m.windowID, ownerName: m.ownerName, windowName: m.windowName, bounds: m.bounds, strategy: .name)
      }
      if ownerContains.count > 1 {
        let filtered = ownerContains.filter(hasSimilarAspectRatio)
        if filtered.count == 1 {
          let m = filtered[0]
          Logger.debug("MATCH: ownerContains+aspect -> \(m.ownerName) wid=\(m.windowID)", module: "DockAX")
          return (pid: m.pid, windowID: m.windowID, ownerName: m.ownerName, windowName: m.windowName, bounds: m.bounds, strategy: .name)
        }
        if filtered.count > 1, let m = bestAspectMatch(from: filtered) {
          Logger.debug("MATCH: ownerContains+bestAspect -> \(m.ownerName) wid=\(m.windowID)", module: "DockAX")
          return (pid: m.pid, windowID: m.windowID, ownerName: m.ownerName, windowName: m.windowName, bounds: m.bounds, strategy: .name)
        }
      }
    }

    // === 标题为空 或 所有名称匹配都失败 → 回退到 ownerName + 宽高比 ===

    let allWithAspect = candidates.filter(hasSimilarAspectRatio)
    if allWithAspect.count == 1 {
      let m = allWithAspect[0]
      Logger.debug("MATCH: aspect fallback -> \(m.ownerName)/\(m.windowName ?? "nil") wid=\(m.windowID)", module: "DockAX")
      return (pid: m.pid, windowID: m.windowID, ownerName: m.ownerName, windowName: m.windowName, bounds: m.bounds, strategy: .aspect)
    }

    Logger.debug("MATCH: no match for '\(title)'", module: "DockAX")
    return nil
  }

  /// W1 / R7 共用的取 wid 辅助函数（v7.2）：与 hover 同款 matchThumbnailToCGWindow
  /// 调用。返回 nil = 解析不到 = wid=0 = 「节点不属于当前空间」的**高精度负向
  /// 判据**——切桌面后旧空间窗退出在屏列表，三条匹配路（AX 快路径 / windowName /
  /// ownerName+宽高比）全断。统计依据：434 次悬 hover 里 154 个 wid=0 样本
  /// 154/154 全发生在切桌面之后，无切换会话零反例（跨 iso2/v5/v6 三代）。
  /// ⚠ 反向**不**成立：wid≠0 不证明属于当前空间（同刻便笺 wid=81233 出现在
  /// ≥6 个槽位、微信 wid=80632 挂在桌面 1 槽位）——所以指纹闸（R2）保留并联。
  /// 别把窗口 id 改成赋真值：MCThumbnail.windowID 构造时恒为 nil 是现状事实，
  /// 改它会改变 hover 解析路径，超出本任务范围。
  private func resolvedWindowID(_ thumbnail: MCThumbnail) -> CGWindowID? {
    guard let match = matchThumbnailToCGWindow(thumbnail: thumbnail), match.windowID != 0 else {
      return nil
    }
    return match.windowID
  }

  /// 收集当前所有 MC 缩略图的标题和位置（用于动画稳定性检测）。
  /// 顺带回写快照（2026-09-18 用户报告副屏缩略图缺失的根因）：本遍历是激活后
  /// 最新的全量枚举——副屏慢速弹出的缩略图只有这里能发现，不回写则快照永久缺失。
  func collectThumbnailFrames() -> [(title: String, frame: CGRect)] {
    guard let pid = dockPID else { return [] }
    let dockApp = AXUIElementCreateApplication(pid)
    let context = multiScreenContext

    var results: [MCThumbnail] = []
    let walkStamp = Date().timeIntervalSince1970
    collectThumbnails(element: dockApp, screens: context.frames, fallbackArea: context.totalArea, results: &results, cacheSnapshot: snapshotForTraversal(), depth: 0)
    seedIfNewer(results, stamp: walkStamp)
    return results.map { (title: $0.displayTitle, frame: $0.axFrame) }
  }

  private func getCachedThumbnails() -> [MCThumbnail] {
    lock.lock()
    if Date().timeIntervalSince(lastCacheTime) < cacheDuration {
      let cached = cachedThumbnails
      lock.unlock()
      return cached
    }
    lock.unlock()

    let thumbs = fetchThumbnails()

    // TTL 过期取数也过唯一播种咽喉（v5）：直写会绕过切桌面闸
    _ = admitSeed(thumbs, stamp: Date().timeIntervalSince1970, replace: false)
    lock.lock()
    let seeded = cachedThumbnails
    lock.unlock()
    return seeded
  }

  private func fetchThumbnails() -> [MCThumbnail] {
    guard let pid = dockPID else { return [] }

    let dockApp = AXUIElementCreateApplication(pid)
    let context = multiScreenContext

    var results: [MCThumbnail] = []
    collectThumbnails(element: dockApp, screens: context.frames, fallbackArea: context.totalArea, results: &results, cacheSnapshot: snapshotForTraversal(), depth: 0)
    resolveEmptyTitles(&results)
    return results
  }

  private func resolveEmptyTitles(_ thumbnails: inout [MCThumbnail]) {
    guard let windowList = CGWindowHelpers.getCachedWindowList() else { return }

    var cgWindows: [(name: String, windowName: String?, bounds: CGRect)] = []
    for w in windowList {
      guard let name = CGWindowHelpers.parseOwnerName(from: w), !name.isEmpty else { continue }
      guard CGWindowHelpers.parseLayer(from: w) == 0 else { continue }
      if ["Dock", "程序坞", "WindowServer", "Window Server"].contains(name) { continue }
      guard let bounds = CGWindowHelpers.parseBounds(from: w), bounds.width >= 40, bounds.height >= 40 else { continue }
      let wName = CGWindowHelpers.parseWindowName(from: w)
      cgWindows.append((name: name, windowName: wName, bounds: bounds))
    }

    // MDI-2c 显示亲和：空标题回填只在同屏窗口里挑——跨屏同名/同宽高比窗口
    //（双 Safari）会把幽灵洗白成另一屏窗口的名字，是伪造身份的上游通道。
    let bgScreens = multiScreenContext.frames
    for i in thumbnails.indices {
      if thumbnails[i].title.isEmpty {
        let axFrame = thumbnails[i].axFrame
        let thumbAspect = axFrame.width / max(axFrame.height, 1)

        // 使用宽高比匹配而非位置重叠匹配
        // MC 中缩略图按网格排列，位置与实际窗口完全不同
        var pool = cgWindows
        let tCenter = CGPoint(x: axFrame.midX, y: axFrame.midY)
        let tScreens = bgScreens.filter { $0.contains(tCenter) }
        if !tScreens.isEmpty {
          let sameDisplay = cgWindows.filter { w in
            let cc = CGPoint(x: w.bounds.midX, y: w.bounds.midY)
            return tScreens.contains { $0.contains(cc) }
          }
          if !sameDisplay.isEmpty { pool = sameDisplay }
        }
        var bestMatch: (name: String, windowName: String?, diff: CGFloat)?
        for cgWin in pool {
          let winAspect = cgWin.bounds.width / max(cgWin.bounds.height, 1)
          let aspectDiff = abs(thumbAspect - winAspect)
          if aspectDiff < 0.25 {
            if bestMatch == nil || aspectDiff < bestMatch!.diff {
              bestMatch = (name: cgWin.name, windowName: cgWin.windowName, diff: aspectDiff)
            }
          }
        }

        if let match = bestMatch {
          // 优先使用 windowName（更具体），仅当 windowName 为空或不存在时才用 ownerName
          // 这避免把同应用的多个窗口都解析为相同的 ownerName（如"企业微信"）
          let resolvedName: String
          let source: MCThumbnail.TitleSource
          if let wName = match.windowName, !wName.isEmpty, wName != match.name {
            resolvedName = wName
            source = .original  // windowName 是可靠的
          } else {
            resolvedName = match.name
            source = .resolvedFromOwner  // 从 ownerName 来的，不可靠
          }
          thumbnails[i] = MCThumbnail(axElement: thumbnails[i].axElement, axFrame: axFrame, title: resolvedName, resolvedTitle: resolvedName, pid: nil, windowID: nil, titleSource: source, titleBackfilled: true)
          Logger.debug("RESOLVED: title='\(resolvedName)' (owner='\(match.name)', wName='\(match.windowName ?? "nil")', source=\(source)) aspectDiff=\(String(format: "%.2f", match.diff))", module: "DockAX")
        }
      }
    }
  }


  /// 多屏上下文：全部屏幕 frame（**已转换到 CG/AX 坐标系**）+ 总面积。
  /// ⚠ 坐标系纪律（2026-09-20 实证）：缩略图 frame 来自 AX 属性 = 左上原点 y 向下
  /// （与 CG 全局一致，原点 = 主屏左上角）；NSScreen.frame = 左下原点 y 向上。
  /// 两个坐标系直接比较时，主屏（全局原点）恰好重合而外接屏永远不相交——
  /// 这正是「外屏缩略图随机缺失、主屏正常」的总根源。转换：cgY = 主屏高 - appkitMaxY。
  /// DOT-2b：zeroY 必须取 origin==(0,0) 的屏（screens.first 不一定是它），单/双/三屏通用。
  private var multiScreenContext: (frames: [CGRect], totalArea: CGFloat) {
    let primaryHeight = CGWindowHelpers.globalMaxScreenY()
    let frames = NSScreen.screens.map { s -> CGRect in
      let f = s.frame
      return CGRect(x: f.minX, y: primaryHeight - f.maxY, width: f.width, height: f.height)
    }
    let totalArea = frames.reduce(0) { $0 + $1.width * $1.height }
    return (frames, max(totalArea, 1))
  }

  /// 缩略图所在屏的面积（按中心点判定）；不在任何屏内则用最大屏面积
  private func screenAreaForThumbnail(_ frame: CGRect, frames: [CGRect], fallbackArea: CGFloat) -> CGFloat {
    let center = CGPoint(x: frame.midX, y: frame.midY)
    let containing = frames.filter { $0.contains(center) }
    if let s = containing.first {
      return max(s.width * s.height, 1)
    }
    return fallbackArea
  }

  /// 缩略图是否落在任意屏幕范围内（替代旧的「minY < 主屏高度-100」单屏判定：
  /// 外接屏在主屏上方/下方时该判定会误排除合法缩略图）
  private func frameIntersectsAnyScreen(_ frame: CGRect, frames: [CGRect]) -> Bool {
    frames.contains { $0.intersects(frame) }
  }

  /// 线程安全地取一份快照副本（BUG-1：后台遍历与主线程并发，必须持锁读）
  private func snapshotForTraversal() -> [MCThumbnail] {
    lock.lock()
    defer { lock.unlock() }
    return cachedThumbnails
  }

  /// 会话内容探针：缓存里是否已有缩略图（失活确认用，不触发 AX 遍历）
  func cachedThumbnailsSnapshot() -> [MCThumbnail] {
    lock.lock()
    defer { lock.unlock() }
    return cachedThumbnails
  }

  /// ⚠ BUG-1（2026-09-20）：本函数在后台队列与主线程都会跑，因此**不得**再直接
  /// 读 `cachedThumbnails`（那是无锁跨线程读 Swift Array = UB）。上一份快照由
  /// 调用方在持锁下取出后经 `cacheSnapshot` 传入，函数体不再触碰共享状态。
  private func collectThumbnails(element: AXUIElement, screens: [CGRect], fallbackArea: CGFloat, results: inout [MCThumbnail], cacheSnapshot: [MCThumbnail], depth: Int) {
    guard depth < 15 else { return }

    let role = getStringAttribute(element, kAXRoleAttribute) ?? "nil"
    let title = getStringAttribute(element, kAXTitleAttribute) ?? ""

    // 跳过 Spaces Bar 子树（桌面切换条，不是窗口缩略图；兼容 macOS 14/15/26+）
    if title == "Spaces Bar" { return }

    let pos = getPointAttribute(element, kAXPositionAttribute)
    let size = getSizeAttribute(element, kAXSizeAttribute)

    if let p = pos, let s = size, s.width > 20, s.height > 20, depth > 2 {
      Logger.debug("AX[\(depth)]: role=\(role) title='\(title)' size=(\(Int(s.width)),\(Int(s.height))) pos=(\(Int(p.x)),\(Int(p.y)))", module: "DockAX")
    }

    if role == kAXButtonRole || role == kAXImageRole || role == kAXGroupRole {
      // 目标2：Safari / 企微图片预览等——**空标题也收**；角色放宽到 Image/Group
      //（2026-09-23 用户：无红点时快捷键也不灵 = 整窗未入表）。只拒：桌面/Spaces/贴顶 chrome。
      if let p = pos, let s = size, s.width > 20, s.height > 20 {
        let frame = CGRect(origin: p, size: s)
        let onScreen = frameIntersectsAnyScreen(frame, frames: screens)
        let notDesktop = !title.hasPrefix("桌面") && !title.hasPrefix("Desktop")
        let chromeLike = frame.height < 48 && frame.width > (screens.map { $0.width }.max() ?? 2000) * 0.7
          && frame.minY < 80
        // 过滤「非窗」大块：必须像缩略图（不能整屏壁纸）
        let area = s.width * s.height
        let screenA = screenAreaForThumbnail(frame, frames: screens, fallbackArea: fallbackArea)
        let areaRatio = area / max(screenA, 1)
        if onScreen, notDesktop, !chromeLike, areaRatio > 0.0005, areaRatio < 0.98 {
          Logger.debug("THUMB: role=\(role) title='\(title)' frame=(\(Int(p.x)),\(Int(p.y)),\(Int(s.width)),\(Int(s.height)))", module: "DockAX")
          results.append(MCThumbnail(axElement: element, axFrame: frame, title: title, resolvedTitle: nil, pid: nil, windowID: nil))
        } else {
          if let prev = cacheSnapshot.first(where: { CFEqual($0.axElement, element) }),
             !results.contains(where: { CFEqual($0.axElement, prev.axElement) }) {
            results.append(prev)
          }
        }
      } else {
        // 瞬时几何失败：按 axElement 回补（标题可空）
        let prev = cacheSnapshot.first(where: { CFEqual($0.axElement, element) })
          ?? (title.isEmpty ? nil : cacheSnapshot.first(where: { $0.displayTitle == title }))
        if let prev,
           !results.contains(where: { CFEqual($0.axElement, prev.axElement) }) {
          results.append(prev)
        }
      }
    }

    var childrenRef: AnyObject?
    guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenRef) == .success,
          let children = childrenRef as? [AXUIElement] else { return }

    for child in children {
      collectThumbnails(element: child, screens: screens, fallbackArea: fallbackArea, results: &results, cacheSnapshot: cacheSnapshot, depth: depth + 1)
    }
  }

  private func getStringAttribute(_ element: AXUIElement, _ attribute: String) -> String? {
    var ref: AnyObject?
    guard AXUIElementCopyAttributeValue(element, attribute as CFString, &ref) == .success else { return nil }
    return ref as? String
  }

  private func getPointAttribute(_ element: AXUIElement, _ attribute: String) -> CGPoint? {
    var ref: AnyObject?
    guard AXUIElementCopyAttributeValue(element, attribute as CFString, &ref) == .success else { return nil }
    // 值不是 AXValue 时返回 nil——不再返回 (0,0) 伪坐标去参与面积/位置判定
    return AXValueHelpers.point(from: ref)
  }

  private func getSizeAttribute(_ element: AXUIElement, _ attribute: String) -> CGSize? {
    var ref: AnyObject?
    guard AXUIElementCopyAttributeValue(element, attribute as CFString, &ref) == .success else { return nil }
    // 值不是 AXValue 时返回 nil——不再返回 0×0 伪尺寸
    return AXValueHelpers.size(from: ref)
  }
}
