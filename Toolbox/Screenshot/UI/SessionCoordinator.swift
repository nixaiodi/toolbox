import AppKit

/// 截图会话编排（设计文档 §4.1 状态机）。
/// 纪律：同一时刻最多一个会话；teardown 幂等；空闲期不持有任何窗口/位图引用。
@MainActor
final class SessionCoordinator {

    enum Mode { case region, fullScreen, lastRegion }

    /// 由 App 壳注入：发起权限引导，授权后回调继续
    var onPermissionRequest: ((@escaping @MainActor () -> Void) -> Void)?

    var pinController: PinController?
    private let captor = ScreenCaptor()
    private var eventMonitor: Any?
    private var globalMouseMonitor: Any?
    /// 工具栏视图弱引用（F4-12：onToolActivated 展开/收起选项面板、refresh 直达）
    private weak var toolbarView: ToolbarView?

    /// 会话期本地事件监视器：把「鼠标移动→悬停高亮」「Esc→取消」「⌘Z/⇧⌘Z→撤销/重做」
    /// 直接路由到覆盖层，不依赖 key 窗口归属（M3 实测部分环境下覆盖层拿不到 key，导致失效）。
    /// 监视器随会话创建、随 teardown 移除——纯事件驱动，无轮询（铁律①）。
    private func installEventMonitor() {
        guard eventMonitor == nil else { return }
        eventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.mouseMoved, .keyDown]) { [weak self] event in
            guard let self, self.active else { return event }
            switch event.type {
            case .mouseMoved:
                let global = NSEvent.mouseLocation
                let view = self.panelContaining(global)?.contentView as? SelectionView
                    ?? self.activeView
                view?.externalHoverUpdate(globalPoint: global)
                return event
            case .keyDown where event.keyCode == 53:
                // F4-12：选项面板开着时 Esc 先收面板，会话保留；再按才走取消链
                //（F4-8 色板同纪律的接续，收口统一到 ToolbarView 选项面板）
                if let bar = self.toolbarView ?? self.auxPanels.compactMap({ $0.contentView as? ToolbarView }).first,
                   bar.isOptionsPanelShown {
                    bar.closeOptions()
                } else {
                    self.activeView?.escRequest()
                }
                return nil                                  // 已消费
            case .keyDown where (event.keyCode == 51 || event.keyCode == 117)
                && event.modifierFlags.intersection([.command, .option, .control]).isEmpty:
                // F4-12 优化#3：删除键与 Esc/⌘Z 同纪律路由——不依赖 key 窗口归属
                //（部分环境覆盖层拿不到 key，走 responder 链的删除键会静默丢失）。
                // 文字/注释编辑中不拦截：删除键归输入框删字符。
                guard let view = self.activeView, view.phase == .annotating,
                      !view.isTextEditing else { return event }
                view.deleteSelectedOrTop()
                return nil                                  // 已消费
            case .keyDown where event.modifierFlags.contains(.command)
                && (event.charactersIgnoringModifiers == "z"
                    || event.charactersIgnoringModifiers == "Z"):
                // ⌘Z/⇧⌘Z 与 Esc 同纪律：不依赖 key 窗口归属直接路由
                // （M3 实测部分环境下覆盖层拿不到 key）。文字编辑中让位给
                // 输入框自身的文本撤销；选区阶段无标注可撤，不拦截。
                guard let view = self.activeView, view.phase == .annotating,
                      !view.isTextEditing else { return event }
                if event.modifierFlags.contains(.shift) { view.redo() } else { view.undo() }
                return nil                                   // 已消费
            default:
                return event
            }
        }
    }

    private func removeEventMonitor() {
        if let m = eventMonitor { NSEvent.removeMonitor(m) }
        eventMonitor = nil
        if let g = globalMouseMonitor { NSEvent.removeMonitor(g) }
        globalMouseMonitor = nil
    }

    /// 全局鼠标监视：即便覆盖层未持焦（事件被其他 key 窗口消费），
    /// 悬停高亮依然工作。鼠标类事件的全局监听不需要辅助功能授权。
    private func installGlobalMouseMonitor() {
        guard globalMouseMonitor == nil else { return }
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.mouseMoved]) { [weak self] _ in
            guard let self, self.active else { return }
            let global = NSEvent.mouseLocation
            (self.panelContaining(global)?.contentView as? SelectionView)?
                .externalHoverUpdate(globalPoint: global)
        }
    }

    private func panelContaining(_ globalPoint: NSPoint) -> OverlayPanel? {
        panels.first { $0.frame.contains(globalPoint) }
    }
    private var panels: [OverlayPanel] = []
    private var auxPanels: [NSPanel] = []      // 工具栏 / 文字编辑器等子窗口
    weak var activeView: SelectionView?
    private weak var keyPanel: OverlayPanel?
    private var active = false

    /// 是否有进行中的截图会话（宿主停用模块时判断是否需要收尾）
    var isActive: Bool { active }

    private(set) var lastRegion: LastRegion?

    // MARK: - 入口

    /// 性能埋点（能耗验收报告用；发布无副作用）
    nonisolated(unsafe) static var perfStart: CFAbsoluteTime = 0
    nonisolated(unsafe) static var perfExportStart: CFAbsoluteTime = 0

    func start(mode: Mode) {
        Self.perfStart = CFAbsoluteTime()
        // 任何新会话开始前先收尾旧会话（2026-09-09 P1-4）：区域会话的覆盖层
        // 铺满屏幕，此时按 ⌥F/⌥D 会把覆盖层与工具栏一起拍进图里
        // （OverlayPanel 未设 sharingType = .none），旧会话面板也不会回收。
        // 原先只有 .region 分支做了 teardown。
        if active { teardown() }
        switch mode {
        case .region:
            active = true
            onPermissionRequest? { [weak self] in self?.beginRegionSession() }
        case .fullScreen:
            onPermissionRequest? { [weak self] in self?.runFullScreen() }
        case .lastRegion:
            runLastRegion()
        }
    }

    // MARK: - 区域会话

    private func beginRegionSession() {
        Task { @MainActor in
            do {
                let captor = self.captor
                let targets = NSScreen.screens.map(ScreenTarget.init)
                let captured = try await withThrowingTaskGroup(
                    of: (ScreenTarget, FrozenFrame).self
                ) { group -> [(ScreenTarget, FrozenFrame)] in
                    for target in targets {
                        group.addTask {
                            let frame = try await captor.freeze(target: target)
                            return (target, frame)
                        }
                    }
                    var out: [(ScreenTarget, FrozenFrame)] = []
                    for try await pair in group { out.append(pair) }
                    return out
                }
                guard self.active else { return }
                // 窗口快照：每会话仅扫描一次（铁律①：无重复轮询）
                let wins = WindowScanner.scan(
                    excludingPID: ProcessInfo.processInfo.processIdentifier)
                FSPerf.mark("overlay,wins=\(wins.count)")
                FSPerf.mark("latency,ms=\(Int((CFAbsoluteTime()-Self.perfStart)*1000))")
                self.presentOverlays(captured, windows: wins)
            } catch {
                NSLog("❌ 冻结帧捕获失败: \(error)")
                self.teardown()
            }
        }
    }

    private func presentOverlays(_ captured: [(ScreenTarget, FrozenFrame)],
                                 windows: [WindowInfo]) {
        for (target, frame) in captured {
            let view = SelectionView(
                frame: NSRect(origin: .zero, size: target.geometry.frame.size),
                frozenFrame: frame
            )
            configureCallbacks(of: view)
            view.windows = windows
            let panel = OverlayPanel(contentFrame: target.geometry.frame, contentView: view)
            panel.acceptsMouseMovedEvents = true   // 悬停高亮需要 mouseMoved
            panels.append(panel)
            panel.orderFrontRegardless()
        }
        let mouse = NSEvent.mouseLocation
        let target = panels.first { $0.frame.contains(mouse) } ?? panels.first
        NSApp.activate(ignoringOtherApps: true)
        target?.makeKeyAndOrderFront(nil)
        if let t = target, !t.isKeyWindow {
            // 极少数情况下首抢失败（如残留贴图/其他 key 面板），下一拍补一次
            DispatchQueue.main.async { [weak self] in
                guard self?.active == true else { return }
                t.makeKeyAndOrderFront(nil)
                NSLog("[FSDBG] retry makeKey isKey=\(t.isKeyWindow)")
            }
        }
        NSLog("[FSDBG] keyPanel=\(target != nil) isKeyAfterMake=\(String(describing: target?.isKeyWindow)) keyWindow=\(String(describing: NSApp.keyWindow == target))")
        keyPanel = target
        activeView = target?.contentView as? SelectionView
        installEventMonitor()
        installGlobalMouseMonitor()
        NSApp.activate(ignoringOtherApps: true)
    }

    private func configureCallbacks(of view: SelectionView) {
        view.onSelectionConfirmed = { [weak self, weak view] rect in
            guard let self, let view else { return }
            self.showToolbar(for: view, selectionRect: rect)
        }
        view.onRequestFinish = { [weak self] in self?.exportActive(.clipboard) }
        view.onCancel = { [weak self] in self?.teardown() }
        view.onStateChanged = { [weak self] in self?.refreshToolbarState() }
        view.onSelectionRectChanged = { [weak self, weak view] rect in
            guard let self, let view, let window = view.window,
                  let bar = self.auxPanels.compactMap({ $0 as? ToolbarPanel }).first,
                  // NSScreen.main 可空（唤醒/拔屏瞬间）；拿不到屏幕就本轮不吸附工具栏
                  let screenFrame = window.screen?.frame ?? NSScreen.main?.frame ?? NSScreen.screens.first?.frame else { return }
            bar.snapTo(selectionGlobalRect: Self.globalRect(fromViewRect: rect, in: window),
                       screenFrame: screenFrame)
        }
        // 双击空白=复制到剪贴板（2026-08-24 用户裁定：高频去向是粘贴而非存档）
        view.onRequestSaveFile = { [weak self] in self?.exportActive(.clipboard) }
    }

    // MARK: - 工具栏

    private func showToolbar(for view: SelectionView, selectionRect viewRect: NSRect) {
        guard let window = view.window else { return }
        let barView = ToolbarView(frame: NSRect(origin: .zero, size: toolbarSize))

        barView.handlers = ToolbarView.Handlers(
            // 工具选择状态机在视图侧统一维护（含再次点击取消；激活后经 onToolActivated 展开面板）
            selectTool: { [weak view] kind in _ = view?.applyToolSelection(kind) },
            selectColor: { [weak view] index in view?.panelSetColor(index) },
            widthLive: { [weak view] v in view?.panelSetWidth(v, live: true) },
            widthCommit: { [weak view] in view?.commitWidthEdit() },
            setArrowLine: { [weak view] b in view?.panelSetArrowLine(b) },
            setRectEllipse: { [weak view] b in view?.panelSetRectEllipse(b) },
            setMosaicRect: { [weak view] b in view?.panelSetMosaic(rect: b) },
            setEraserRect: { [weak view] b in view?.panelSetEraser(rect: b) },
            undo: { [weak view] in view?.undo() },
            redo: { [weak view] in view?.redo() },
            pin: { [weak self] in self?.exportActive(.pin) },
            download: { [weak self] in self?.downloadActive() },
            copy: { [weak self] in self?.exportActive(.clipboard) },
            cancel: { [weak self] in self?.teardown() }
        )
        toolbarView = barView

        // F4-12：工具激活/取消的唯一汇聚点（工具钮与快捷键同路）→ 展开/收起二级选项面板
        view.onToolActivated = { [weak self, weak view] kind in
            guard let self else { return }
            guard let kind, let view else { self.toolbarView?.closeOptions(); return }
            self.toolbarView?.showOptions(for: kind, state: view.panelState(for: kind))
        }

        // 行内编辑（文字/注释气泡）期间自动收起二级选项面板，编辑结束按当前工具恢复
        // （2026-09-07 用户规格：面板遮挡截图区域视线；恢复时面板状态以视图为准）
        view.onInlineEditingChanged = { [weak self, weak view] editing in
            if editing {
                self?.toolbarView?.closeOptions()
            } else if let kind = view?.tool, let view {
                self?.toolbarView?.showOptions(for: kind, state: view.panelState(for: kind))
            }
        }

        let panel = ToolbarPanel(contentView: barView)
        let globalSel = Self.globalRect(fromViewRect: viewRect, in: window)
        // NSScreen.main 可空（唤醒/拔屏瞬间）；拿不到屏幕就不吸附（面板用默认位置）
        if let screenFrame = window.screen?.frame ?? NSScreen.main?.frame ?? NSScreen.screens.first?.frame {
            panel.snapTo(selectionGlobalRect: globalSel, screenFrame: screenFrame)
        }
        keyPanel?.addChildWindow(panel, ordered: .above)
        panel.orderFrontRegardless()
        // 新交互模型可发现性提示（进程生命周期内仅首会话一次）
        if !SelectionCoordinatorHints.shownMoveTip {
            SelectionCoordinatorHints.shownMoveTip = true
            HUD.show("拖边框调大小 · 空白处拖动移动 · 双击复制", duration: 2.6)
        }
        auxPanels.append(panel)
        refreshToolbarState()

        // 马赛克底图：确认选区后异步像素化一次（编辑期零重复计算——设计文档 §5.2）
        if view.mosaicBase == nil, let snap = view.exportSnapshot() {
            let base = snap.base
            Task.detached(priority: .userInitiated) { [weak view] in
                let mosaic = AnnotationRenderer.pixelated(base)
                await MainActor.run { [weak view] in
                    view?.mosaicBase = mosaic   // 会话若已结束，视图已释放，安全忽略
                }
            }
        }
    }


    /// 视图坐标（非翻转 NSView：原点左下、y 向上）→ AppKit 全局坐标。
    /// 两套坐标系同为 y 向上、x 向右，原点平移量即窗口 frame.origin——
    /// ⚠️ 直接叠加即可，禁止再做 `maxY - y` 式翻转（那是 y-down 公式，
    /// 2026-08-24 实测误用导致工具栏垂直镜像：拖下它上、拖左它右）。
    private static func globalRect(fromViewRect r: CGRect, in window: NSWindow) -> CGRect {
        CGRect(x: window.frame.origin.x + r.minX,
               y: window.frame.origin.y + r.minY,
               width: r.width, height: r.height)
    }

    private func refreshToolbarState() {
        guard let barView = toolbarView ?? auxPanels.compactMap({ $0.contentView as? ToolbarView }).first,
              let view = activeView else { return }
        // F4-12：显示值按「作用目标」解析——选中同类标注时显示它的值（滚轮/滑条调整后面板跟随）
        let disp = view.panelDisplayValues()
        barView.refresh(tool: view.tool,
                        colorIndex: disp.colorIndex,
                        strokeWidth: disp.width,
                        canUndo: view.engine.canUndo,
                        canRedo: view.engine.canRedo,
                        arrowLine: view.arrowAsLine,
                        rectEllipse: view.rectAsEllipse,
                        mosaicRect: view.mosaicMode == .rect,
                        eraserRect: view.eraserMode == .rect)
    }

    // MARK: - 导出（Enter=复制 · 💾=保存 · 📌=贴图）+ 历史入库

    enum Destination { case clipboard, pin }

    /// 贴图快捷键/菜单入口：仅当存在活动会话且已确认选区时生效，
    /// 否则只提示不动作（全局热键随时可能触发，必须幂等安全）。
    func pinActiveSelection() {
        guard active, activeView?.exportSnapshot() != nil else {
            HUD.show("先截图并选定区域，再按贴图快捷键", duration: 2.2)
            return
        }
        exportActive(.pin)
    }

    private func exportActive(_ destination: Destination) {
        Self.perfExportStart = CFAbsoluteTime()
        guard let view = activeView, let snap = view.exportSnapshot() else {
            teardown(); return
        }
        // 记录"上次区域"与贴图落位（归一化 & 全局矩形）
        let global = CoordinateMapper.globalRect(fromPixel: snap.pixelRectInFrame,
                                                 geometry: snap.geometry)
        if let normalized = CoordinateMapper.normalizedRegion(global: global, on: snap.geometry) {
            let region = LastRegion(displayID: snap.displayID, normalized: normalized)
            lastRegion = region
            LastRegionStore.save(region)
        }
        let pinRect = global
        teardown()

        Task.detached(priority: .userInitiated) {
            let mosaic = AnnotationRenderer.pixelated(snap.base)
            guard let final = AnnotationRenderer.composite(
                base: snap.base,
                annotations: snap.annotations,
                selectionPointWidth: snap.selectionPointWidth,
                mosaicImage: mosaic)
            else { return }
            let png = ScreenCaptor.pngData(final)

            await MainActor.run {
                let note = snap.annotations.isEmpty ? "" : "（含 \(snap.annotations.count) 个标注）"
                switch destination {
                case .clipboard:
                    if let png {
                        Clipboard.write(png)
                        FSPerf.mark("export,ms=\(Int((CFAbsoluteTime()-Self.perfExportStart)*1000))")
                    }
                    HUD.show("✓ 已复制到剪贴板\(note)", duration: 2.5)
                case .pin:
                    self.pinController?.pin(image: final, at: pinRect)
                    HUD.show("📌 已贴图（双击 / ⌘W 关闭，滚轮缩放）")
                }
                NSLog("[FSDBG] 导出耗时占位")
                // 统一历史入库
                if let png {
                    _ = HistoryStore.record(png: png,
                                            width: final.width,
                                            height: final.height)
                }
            }
        }
    }

    /// F4-12「下载」：合成 → 会话收尾 → NSSavePanel 自选保存位置（方案 §6.2 时序隔离）。
    /// 画面在 teardown 前定格进快照，存储面板浮于正常桌面之上，规避覆盖层层级/焦点问题。
    func downloadActive() {
        guard let view = activeView, let snap = view.exportSnapshot() else {
            teardown(); return
        }
        teardown()   // 画面已捕获进 snap，先收会话再弹面板

        Task.detached(priority: .userInitiated) {
            let mosaic = AnnotationRenderer.pixelated(snap.base)
            guard let final = AnnotationRenderer.composite(
                base: snap.base,
                annotations: snap.annotations,
                selectionPointWidth: snap.selectionPointWidth,
                mosaicImage: mosaic)
            else {
                await MainActor.run { HUD.show("合成失败，请重试", duration: 2.0) }
                return
            }
            let png = ScreenCaptor.pngData(final)
            let pixelW = final.width, pixelH = final.height
            await MainActor.run {
                Self.presentSavePanel(png: png, pixelWidth: pixelW, pixelHeight: pixelH)
            }
        }
    }

    /// 存储面板：默认名沿用现有时间戳命名惯例；确认写盘并入库，取消无任何副作用（决策#10）
    private static func presentSavePanel(png: Data?, pixelWidth: Int, pixelHeight: Int) {
        guard let png else { HUD.show("合成失败，请重试", duration: 2.0); return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = defaultScreenshotName()
        guard panel.runModal() == .OK, let url = panel.url else {
            HUD.show("已取消保存", duration: 1.5)
            return
        }
        do {
            try png.write(to: url)
            _ = HistoryStore.record(png: png, width: pixelWidth, height: pixelHeight)
            HUD.show("✓ 已保存：\(url.path)", duration: 4.0)
        } catch {
            NSLog("❌ 下载保存失败: \(error)")
            HUD.show("保存失败", duration: 2.5)
        }
    }

    /// 下载默认文件名（与 saveToFile 同一命名惯例）
    private static func defaultScreenshotName() -> String {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyyMMdd-HHmmss"
        return "工具箱截图-\(fmt.string(from: Date())).png"
    }

    /// 从历史记录复制到剪贴板
    func copyHistory(_ entry: HistoryEntry) {
        guard let image = HistoryStore.loadImage(entry),
              let png = ScreenCaptor.pngData(image) else {
            HUD.show("该记录已失效"); return
        }
        Clipboard.write(png)
        HUD.show("✓ 已复制历史截图（\(entry.width)×\(entry.height)）")
    }

    /// 从历史记录重新贴图（贴在鼠标所在屏幕中央）
    func pinHistory(_ entry: HistoryEntry) {
        guard let image = HistoryStore.loadImage(entry) else {
            HUD.show("该记录已失效"); return
        }
        let screen = NSScreen.screenContainingMouse() ?? NSScreen.main
        let frame = screen?.frame ?? .zero
        let maxW = frame.width * 0.6, maxH = frame.height * 0.6
        let ratio = min(1, maxW / CGFloat(image.width), maxH / CGFloat(image.height))
        let size = NSSize(width: CGFloat(image.width) * ratio,
                          height: CGFloat(image.height) * ratio)
        let rect = CGRect(x: frame.midX - size.width / 2,
                          y: frame.midY - size.height / 2,
                          width: size.width, height: size.height)
        pinController?.pin(image: image, at: rect)
        HUD.show("📌 已从历史贴图（双击 / ⌘W 关闭，滚轮缩放）")
    }

    /// 马赛克子模式弹层：画笔 / 方框（再次点击马赛克工具时出现）
    func showMosaicModeMenu() {
        let menu = NSMenu()
        for (idx, title) in [(0, "画笔打码"), (1, "方框打码")] {
            let it = NSMenuItem(title: title, action: #selector(mosaicModePicked(_:)), keyEquivalent: "")
            it.tag = idx
            let cur = activeView?.mosaicMode
            it.state = (idx == 0 && cur == .brush) || (idx == 1 && cur == .rect) ? .on : .off
            it.target = self
            menu.addItem(it)
        }
        let loc = NSEvent.mouseLocation
        menu.popUp(positioning: nil, at: NSPoint(x: loc.x + 8, y: loc.y - 8), in: nil)
    }

    @objc private func mosaicModePicked(_ sender: NSMenuItem) {
        guard let v = activeView else { return }
        v.mosaicMode = sender.tag == 0 ? .brush : .rect
        HUD.show(sender.tag == 0 ? "画笔打码（拖拽涂抹）" : "方框打码（拖拽框选）")
    }

    var pinCount: Int { pinController?.count ?? 0 }
    func closeAllPins() { pinController?.closeAll() }

    /// 自动保存到统一截图目录（F4-3：<数据根>/Screenshots），返回文件名
    static func saveToFile(_ png: Data) -> String? {
        let dir = SaveFolder.url
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyyMMdd-HHmmss"
        let name = "工具箱截图-\(fmt.string(from: Date())).png"
        do {
            try png.write(to: dir.appendingPathComponent(name))
            return name
        } catch {
            NSLog("❌ 保存失败: \(error)")
            return nil
        }
    }

    // MARK: - 全屏 / 上次区域（M0 流程不变）

    private func runFullScreen() {
        Task { @MainActor in
            do {
                guard let screen = NSScreen.screenContainingMouse() ?? NSScreen.main else { return }
                let frame = try await self.captor.freeze(screen: screen)
                let png = await Task.detached(priority: .userInitiated) {
                    ScreenCaptor.pngData(frame.image)
                }.value
                guard let png else { return }
                Clipboard.write(png)
                _ = HistoryStore.record(png: png, width: frame.image.width, height: frame.image.height)
                HUD.show("✓ 已复制全屏 (\(frame.image.width)×\(frame.image.height))")
            } catch {
                NSLog("❌ 全屏截图失败: \(error)")
                HUD.show("截图失败：\(error.localizedDescription)")
            }
        }
    }

    private func runLastRegion() {
        let stored = lastRegion ?? LastRegionStore.load()
        guard let region = stored else {
            HUD.show("暂无上次区域")
            return
        }
        onPermissionRequest? { [weak self] in self?.performLastRegion(region) }
    }

    private func performLastRegion(_ region: LastRegion) {
        Task { @MainActor in
            do {
                let target = NSScreen.screens.first { $0.displayID == region.displayID } ?? NSScreen.main
                guard let screen = target else { return }
                let frame = try await self.captor.freeze(screen: screen)
                let size = CGSize(width: frame.image.width, height: frame.image.height)
                let n = region.normalized
                let pixel = CGRect(x: floor(n.minX * size.width), y: floor(n.minY * size.height),
                                   width: floor(n.width * size.width), height: floor(n.height * size.height))
                guard let cropped = ScreenCaptor.crop(frame.image, pixelRect: pixel) else { return }
                let png = await Task.detached(priority: .userInitiated) {
                    ScreenCaptor.pngData(cropped)
                }.value
                guard let png else { return }
                Clipboard.write(png)
                _ = HistoryStore.record(png: png, width: cropped.width, height: cropped.height)
                HUD.show("✓ 已复制上次区域")
            } catch {
                NSLog("❌ 上次区域截图失败: \(error)")
                HUD.show("截图失败：\(error.localizedDescription)")
            }
        }
    }

    // MARK: - 会话收尾（幂等）

    func teardown() {
        // P0-9：随会话收尾拆除本地/全局事件监视器（installEventMonitor 注释承诺的行为）。
        // 此前 removeEventMonitor 为零调用死代码，首次截图后 mouseMoved/keyDown
        // 监听伴随进程终身——违反能耗红线①，见《能耗审计报告》问题 #1。
        removeEventMonitor()
        // F4-12：先收二级选项面板再关子窗口，避免面板锚定的视图随窗口销毁（幂等：未弹出时空操作）
        for panel in auxPanels { (panel.contentView as? ToolbarView)?.closeOptions() }
        for panel in auxPanels { panel.close() }      // 先关子窗口（工具栏/编辑器）
        auxPanels.removeAll()
        for panel in panels { panel.orderOut(nil)
            panel.close() }
        panels.removeAll()
        activeView = nil
        keyPanel = nil
        active = false
    }
}


/// 会话级一次性提示标记（进程生命周期，非单例状态——不持有任何会话对象）
enum SelectionCoordinatorHints {
    nonisolated(unsafe) static var shownMoveTip = false
}
