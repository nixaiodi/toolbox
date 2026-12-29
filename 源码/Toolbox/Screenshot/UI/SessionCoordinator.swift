import AppKit

/// 截图会话编排（设计文档 §4.1 状态机）。
/// 纪律：同一时刻最多一个会话；teardown 幂等；空闲期不持有任何窗口/位图引用。
@MainActor
final class SessionCoordinator {

    /// 由 App 壳注入：发起权限引导，授权后回调继续
    var onPermissionRequest: ((@escaping @MainActor () -> Void) -> Void)?
    /// 可选：用户在框选工具栏点击「录屏」时交由宿主转入区域录屏会话
    var onStartRecording: ((CGRect, NSScreen, CGDirectDisplayID, CGFloat) -> Void)?
    /// 错误/引导提示回调（由宿主注入 ToastHUD；成功导出仍保持零提示）
    var onFeedback: ((String) -> Void)?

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
                self.dispatchHoverUpdate(globalPoint: global)
                return event
            case .keyDown where event.keyCode == 53:
                // F4-12：选项面板开着时 Esc 先收面板，会话保留；再按才走取消链
                //（F4-8 色板同纪律的接续，收口统一到 ToolbarView 选项面板）
                if let bar = self.toolbarView ?? self.auxPanels.compactMap({ $0.contentView as? ToolbarView }).first,
                   bar.isOptionsPanelShown {
                    bar.closeOptions()
                } else {
                    self.resolveEventTargetView()?.escRequest()
                }
                return nil                                  // 已消费
            case .keyDown where (event.keyCode == 51 || event.keyCode == 117)
                && event.modifierFlags.intersection([.command, .option, .control]).isEmpty:
                // F4-12 优化#3：删除键与 Esc/⌘Z 同纪律路由——不依赖 key 窗口归属
                //（部分环境覆盖层拿不到 key，走 responder 链的删除键会静默丢失）。
                // 文字/注释编辑中不拦截：删除键归输入框删字符。
                guard let view = self.resolveEventTargetView(), view.phase == .annotating,
                      !view.isTextEditing else { return event }
                if view.ocr.isActiveOrLoading || view.translate.isActiveOrLoading { return nil }
                view.deleteSelectedOrTop()
                return nil                                  // 已消费
            case .keyDown where event.modifierFlags.contains(.command)
                && (event.charactersIgnoringModifiers == "z"
                    || event.charactersIgnoringModifiers == "Z"):
                // ⌘Z/⇧⌘Z 与 Esc 同纪律：不依赖 key 窗口归属直接路由
                // （M3 实测部分环境下覆盖层拿不到 key）。文字编辑中让位给
                // 输入框自身的文本撤销；选区阶段无标注可撤，不拦截。
                guard let view = self.resolveEventTargetView(), view.phase == .annotating,
                      !view.isTextEditing else { return event }
                if view.ocr.isActiveOrLoading || view.translate.isActiveOrLoading { return nil }
                if event.modifierFlags.contains(.shift) { view.redo() } else { view.undo() }
                return nil                                   // 已消费
            case .keyDown where event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command
                && (event.charactersIgnoringModifiers == "c"
                    || event.charactersIgnoringModifiers == "C"):
                if let view = self.resolveEventTargetView(), view.phase == .annotating, view.ocr.mode == .active {
                    _ = view.copyOCRText(allIfNoSelection: true)
                    return nil
                }
                if let view = self.resolveEventTargetView(), view.phase == .annotating, view.translate.mode == .active {
                    _ = view.copyAllTranslatedText()
                    return nil
                }
                return event
            case .keyDown where event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command
                && (event.charactersIgnoringModifiers == "a"
                    || event.charactersIgnoringModifiers == "A"):
                if let view = self.resolveEventTargetView(), view.phase == .annotating, view.ocr.mode == .active {
                    view.selectAllOCRText()
                    return nil
                }
                return event
            case .keyDown where (event.keyCode == 36 || event.keyCode == 76)
                && event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty:
                if let view = self.resolveEventTargetView(), view.phase == .annotating, view.ocr.mode == .active {
                    _ = view.copyOCRText(allIfNoSelection: true)
                    return nil
                }
                if let view = self.resolveEventTargetView(), view.phase == .annotating, view.translate.mode == .active {
                    _ = view.copyAllTranslatedText()
                    return nil
                }
                return event
            case .keyDown where event.keyCode == 49
                && event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty:
                if let view = self.resolveEventTargetView(), view.phase == .annotating, view.translate.mode == .active {
                    _ = view.translateHandleKeyDown(with: event)
                    return nil
                }
                return event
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
            self.dispatchHoverUpdate(globalPoint: NSEvent.mouseLocation)
        }
    }

    /// 更新当前鼠标所在屏的悬停高亮，并清空其他屏残留的旧高亮
    private func dispatchHoverUpdate(globalPoint global: NSPoint) {
        let hitPanel = panelContaining(global)
        for panel in panels {
            guard let view = panel.contentView as? SelectionView else { continue }
            if panel === hitPanel {
                view.externalHoverUpdate(globalPoint: global)
            } else {
                view.clearHoverWindow()
            }
        }
    }

    /// 解析快捷键路由目标视图：优先已确认选区视图 → 当前 key 覆盖层 → 会话初始视图
    private func resolveEventTargetView() -> SelectionView? {
        if let sel = selectionView, panels.contains(where: { $0.contentView === sel }) {
            return sel
        }
        if let keyView = panels.first(where: { $0.isKeyWindow })?.contentView as? SelectionView {
            return keyView
        }
        return activeView
    }

    private func panelContaining(_ globalPoint: NSPoint) -> OverlayPanel? {
        panels.first { $0.frame.contains(globalPoint) }
    }
    private var panels: [OverlayPanel] = []
    private var auxPanels: [NSPanel] = []      // 工具栏 / 文字编辑器等子窗口
    weak var activeView: SelectionView?
    /// 最近一次确认选区的视图（F4-14：导出目标解析基准，见 ExportTargetPolicy）
    private weak var selectionView: SelectionView?
    /// 当前工具栏的宿主视图（F4-14：工具栏按钮必须作用在它自己那块屏上）
    private weak var toolbarOwner: SelectionView?
    private weak var keyPanel: OverlayPanel?
    private var activeTranslateTask: Task<Void, Never>?
    private var longCapture: LongScreenshotCaptureController?
    private var longEditor: LongScreenshotEditorController?
    private var active = false

    /// 是否有进行中的截图会话（宿主停用模块时判断是否需要收尾）
    var isActive: Bool { active }

    // MARK: - 入口

    /// 性能埋点（能耗验收报告用；发布无副作用）
    nonisolated(unsafe) static var perfStart: CFAbsoluteTime = 0
    nonisolated(unsafe) static var perfExportStart: CFAbsoluteTime = 0

    func start() {
        Self.perfStart = CFAbsoluteTimeGetCurrent()
        // 会话进行中忽略新触发（2026-09-18 用户裁定：一次只允许一个会话，
        // 副屏框选未保存时主屏再按热键不得开始新截图；Esc 取消当前会话）
        // P1-4 的「重复触发把覆盖层拍进图里」问题也随之消失（不再重入）。
        if active {
            onFeedback?("已有截图会话进行中（Esc 取消当前会话）")
            return
        }
        active = true
        onPermissionRequest? { [weak self] in self?.beginRegionSession() }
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
                FSPerf.mark("latency,ms=\(Int((CFAbsoluteTimeGetCurrent()-Self.perfStart)*1000))")
                self.presentOverlays(captured, windows: wins)
            } catch {
                Logger.error("冻结帧捕获失败: \(error)", module: "Screenshot")
                self.onFeedback?("截图捕获失败，请检查屏幕录制权限")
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
            // F-8（2026-09-16）：面板必须按所在屏显式同步 layer 渲染倍率——
            // layer-backed 视图的 contentsScale 首显时可能以错误倍率建出（坑#4），
            // 冻结帧整屏位图按 1x 栅格化即"选区画面发虚"。照排列窗口同款修法。
            WindowBackingScale.apply(panel, for: NSScreen.screens.first { $0.displayID == target.displayID })
            panels.append(panel)
            // 闪烁消除（2026-09-16 用户反馈「截图先闪一下」）：整屏覆盖窗瞬间盖上来
            // 是突变的视觉跳变，改为 0.12s 一次性淡入（无定时器，CA 隐式动画）——
            // 冻结帧与实时画面本就几乎一致，淡入只抹平出现瞬间的突变。
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.12
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().alphaValue = 1
            }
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
            }
        }
        keyPanel = target
        activeView = target?.contentView as? SelectionView
        installEventMonitor()
        installGlobalMouseMonitor()
        // 方案 A：仅在本进程首次进入截图会话时于后台低优先级按需预热 OCR 与翻译引擎 1 次
        // （平时未截图 0 驻留；已预热过则直接 no-op，避免增加额外能耗）
        ScreenshotOCRService.setLogHandler { msg in
            Logger.info(msg, module: "Screenshot")
        }
        ScreenshotTranslateService.setLogHandler { msg in
            Logger.info(msg, module: "Screenshot")
        }
        ScreenshotOCRService.warmupIfNeeded()
        ScreenshotTranslateService.warmupIfNeeded()
    }

    private func configureCallbacks(of view: SelectionView) {
        view.onSelectionConfirmed = { [weak self, weak view] rect in
            guard let self, let view else { return }
            // F4-14：导出目标跟着「谁确认了选区」走。activeView 同步跟随当前操作屏，
            // 避免多屏下 Esc/⌘Z/⌫ 仍路由到会话起始屏。
            self.selectionView = view
            self.activeView = view
            if let panel = view.window as? OverlayPanel {
                self.keyPanel = panel
                if !panel.isKeyWindow { panel.makeKeyAndOrderFront(nil) }
            }
            self.showToolbar(for: view, selectionRect: rect)
        }
        view.onRequestFinish = { [weak self, weak view] in
            self?.exportActive(.clipboard, from: view)
        }
        view.onCancel = { [weak self] in self?.teardown() }
        view.onStateChanged = { [weak self] in self?.refreshToolbarState() }
        view.onSelectionRectChanged = { [weak self, weak view] rect in
            guard let self, let view, let window = view.window,
                  let bar = self.auxPanels.compactMap({ $0 as? ToolbarPanel }).first,
            // NSScreen.main 可空（唤醒/拔屏瞬间）；拿不到屏幕就本轮不吸附工具栏
            let screenFrame = window.screen?.frame ?? NSScreen.main?.frame ?? NSScreen.screens.first?.frame else { return }
            bar.snapTo(selectionGlobalRect: Self.globalRect(fromViewRect: rect, in: window),
                       screenFrame: screenFrame)
            view.ocr.avoidToolbarGlobalRect = bar.frame
            view.translate.avoidToolbarGlobalRect = bar.frame
            (bar.contentView as? ToolbarView)?.repositionOptionsIfNeeded()
        }
        // 双击空白=复制到剪贴板（2026-08-24 用户裁定：高频去向是粘贴而非存档）
        view.onRequestSaveFile = { [weak self, weak view] in
            self?.exportActive(.clipboard, from: view)
        }
    }

    // MARK: - 工具栏

    private func showToolbar(for view: SelectionView, selectionRect viewRect: NSRect) {
        guard let window = view.window else { return }
        // 若此前在另一块屏已确认选区创建了工具栏，先关闭清理避免多栏并存冲突
        for old in auxPanels where old is ToolbarPanel {
            (old.contentView as? ToolbarView)?.closeOptions()
            old.parent?.removeChildWindow(old)
            old.close()
        }
        auxPanels.removeAll { $0 is ToolbarPanel }

        toolbarOwner = view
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
            setMosaicStyle: { [weak view] s in view?.panelSetMosaicStyle(s) },
            setEraserRect: { [weak view] b in view?.panelSetEraser(rect: b) },
            undo: { [weak view] in view?.undo() },
            redo: { [weak view] in view?.redo() },
            ocr: { [weak self, weak view] in self?.ocrActive(from: view) },
            translate: { [weak self, weak view] in self?.translateActive(from: view) },
            longScreenshot: { [weak self, weak view] in self?.beginLongScreenshot(from: view) },
            recordRegion: { [weak self, weak view] in self?.beginRegionRecording(from: view) },
            // F4-14：工具栏按钮绑定它自己那块屏的视图——此前走全局 activeView，
            // 跨屏框选后点「复制」会去读另一块屏的空选区 → 导出失败、粘贴仍是上一张。
            pin: { [weak self, weak view] in self?.exportActive(.pin, from: view) },
            download: { [weak self, weak view] in self?.downloadActive(from: view) },
            copy: { [weak self, weak view] in self?.exportActive(.clipboard, from: view) },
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
        // 子窗口挂在框选所在屏的面板上（跨屏框选时 keyPanel 是另一块屏的面板，
        // 子窗口被约束在父窗口的屏幕空间 → 工具栏在框选屏上不可见，2026-09-18 用户报告）
        window.addChildWindow(panel, ordered: .above)
        panel.orderFrontRegardless()
        auxPanels.append(panel)
        view.ocr.avoidToolbarGlobalRect = panel.frame
        view.translate.avoidToolbarGlobalRect = panel.frame
        refreshToolbarState()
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
              // F4-14：工具栏回刷必须读工具栏自己那块屏的视图，而不是会话起始视图
              let view = toolbarOwner ?? activeView else { return }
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
                        mosaicStyle: view.mosaicStyle,
                        eraserRect: view.eraserMode == .rect,
                        isOCRMode: view.ocr.isActiveOrLoading,
                        isTranslateMode: view.translate.isActiveOrLoading)
    }

    // MARK: - 导出（Enter=复制 · 💾=保存 · 📌=贴图）+ 历史入库

    enum Destination { case clipboard, pin }

    /// 贴图快捷键/菜单入口：仅当存在活动会话且已确认选区时生效，
    /// 否则只提示不动作（全局热键随时可能触发，必须幂等安全）。
    func pinActiveSelection() {
        guard active, let view = resolveExportView(preferred: nil), view.exportSnapshot() != nil else {
            onFeedback?("先截图并选定区域，再按贴图快捷键")
            return
        }
        exportActive(.pin, from: view)
    }

    /// 导出目标解析（F4-14）：不再盲信会话开始瞬间的 activeView。
    /// 多屏下用户按完热键把鼠标移到另一块屏框选时，activeView 指向的那块屏没有选区，
    /// 旧实现直接读它 → 导出静默失败 → 粘贴仍是上一张（UU远程全屏铺满副屏时必踩）。
    /// 现在按「谁确认过选区」解析；显式来源（工具栏/视图回调）优先。
    private func resolveExportView(preferred: SelectionView?) -> SelectionView? {
        let views = panels.compactMap { $0.contentView as? SelectionView }
        guard !views.isEmpty else { return preferred ?? activeView }
        let keyView = views.first { $0.window?.isKeyWindow == true }
        let candidates = views.map { v in
            ExportTargetPolicy.Candidate(
                hasSelection: v.hasConfirmedSelection,
                isKeyWindow: v.window?.isKeyWindow == true,
                isLastConfirmed: v === selectionView)
        }
        let preferredIndex = preferred.flatMap { p in views.firstIndex { $0 === p } }
        guard let idx = ExportTargetPolicy.pick(preferred: preferredIndex, candidates: candidates) else {
            // 没有任何视图持有选区：交回最贴近用户操作的视图，让上层日志带出诊断信息
            return preferred ?? keyView ?? activeView ?? views.first
        }
        return views[idx]
    }

    nonisolated private static func compositeSelectionImage(from snap: SelectionView.ExportSnapshot) -> CGImage? {
        var usedStyles = Set(snap.annotations.filter { $0.kind == .mosaic }.map(\.mosaicStyle))
        if snap.annotations.contains(where: { $0.kind == .callout }) { usedStyles.insert(.blur) }
        var mosaicMap: [MosaicStyle: CGImage] = [:]
        for s in usedStyles {
            if let img = AnnotationRenderer.styledMosaic(snap.base, style: s) {
                mosaicMap[s] = img
            }
        }
        return AnnotationRenderer.composite(
            base: snap.base,
            annotations: snap.annotations,
            selectionPointWidth: snap.selectionPointWidth,
            mosaicImage: mosaicMap[.pixel] ?? mosaicMap.values.first,
            mosaicImages: mosaicMap
        )
    }

    private func ocrActive(from source: SelectionView? = nil) {
        HUD.dismiss()
        guard let view = resolveExportView(preferred: source) else { return }
        if view.ocr.isActiveOrLoading {
            view.exitOCRMode()
            return
        }
        guard let snap = view.exportSnapshot() else {
            view.ocr.showToast("请先框选需要识别的区域", on: view)
            return
        }
        // 保持截图覆盖层不退出：进入加载态并直接在当前选区原位渲染识别结果（含世代防串台校验）
        let gen = view.enterOCRLoading()

        Task.detached(priority: .userInitiated) {
            let lines: [ScreenshotOCRLine]
            if let targetImage = Self.compositeSelectionImage(from: snap) {
                lines = ScreenshotOCRService.recognizeLines(in: targetImage)
            } else {
                lines = []
            }
            await MainActor.run { [weak self, weak view] in
                guard let self, self.active, let view,
                      view.ocr.mode == .loading,
                      view.ocr.requestGeneration == gen else { return }
                view.applyOCRLines(lines)
            }
        }
    }

    private func translateActive(from source: SelectionView? = nil) {
        HUD.dismiss()
        guard let view = resolveExportView(preferred: source) else { return }
        if view.translate.isActiveOrLoading {
            activeTranslateTask?.cancel()
            activeTranslateTask = nil
            view.exitTranslateMode()
            return
        }
        guard let snap = view.exportSnapshot() else {
            view.translate.showToast("请先框选需要翻译的区域", on: view)
            return
        }
        // 若当前已在 OCR 识别态，直接复用已识别行省去二次 OCR
        let cachedOCRLines: [ScreenshotOCRLine]? = (view.ocr.mode == .active && !view.ocr.lines.isEmpty) ? view.ocr.lines : nil
        activeTranslateTask?.cancel()
        let gen = view.enterTranslateLoading()

        let onPartial: @Sendable ([ScreenshotTranslatedBlock], Int, Int) -> Void = { [weak self, weak view] partialBlocks, completed, total in
            Task { @MainActor in
                guard let self, self.active, let view,
                      view.translate.isActiveOrLoading,
                      view.translate.requestGeneration == gen else {
                    self?.activeTranslateTask?.cancel()
                    return
                }
                view.applyPartialTranslatedBlocks(partialBlocks, completedCount: completed, totalCount: total)
            }
        }

        activeTranslateTask = Task.detached(priority: .userInitiated) { [weak self, weak view] in
            let sampleImage = snap.annotations.isEmpty ? snap.base : Self.compositeSelectionImage(from: snap)

            let result: ScreenshotTranslateResult
            if let cachedOCRLines {
                result = await ScreenshotTranslateService.translateStreaming(
                    image: sampleImage,
                    existingOCRLines: cachedOCRLines,
                    onPartialUpdate: onPartial
                )
            } else if let sampleImage {
                result = await ScreenshotTranslateService.translateStreaming(
                    image: sampleImage,
                    onPartialUpdate: onPartial
                )
            } else {
                result = .empty
            }

            if Task.isCancelled { return }

            await MainActor.run { [weak self, weak view] in
                guard let self, self.active, let view,
                      view.translate.isActiveOrLoading,
                      view.translate.requestGeneration == gen else { return }
                self.activeTranslateTask = nil
                switch result {
                case .success(let blocks):
                    view.applyTranslatedBlocks(blocks)
                case .empty:
                    view.failTranslate(message: "未在选区中检测到英文内容")
                case .unsupportedOS:
                    view.failTranslate(message: "离线翻译需 macOS 15.0 及以上系统")
                case .failed(let msg):
                    view.failTranslate(message: msg)
                case .needsLanguageDownload:
                    // 先收起全屏遮罩，以免遮挡系统级离线语言包下载授权弹窗
                    let feedback = self.onFeedback
                    self.teardown()
                    ScreenshotTranslateService.presentSystemLanguageDownload { ok in
                        feedback?(ok
                            ? "英译中语言包已就绪，请重新截图翻译"
                            : "请在「系统设置 → 通用 → 语言与地区 → 翻译语言」下载英语与简体中文")
                    }
                }
            }
        }
    }

    private func exportActive(_ destination: Destination, from source: SelectionView? = nil) {
        Self.perfExportStart = CFAbsoluteTimeGetCurrent()
        // 2026-09-23 零提示：导出瞬间收掉 HUD，避免与「复制」同时被看到
        HUD.dismiss()
        // 2026-10-19 用户报修「截图后粘贴的是上一个截图」：导出三条静默失败路径
        // （无会话 / 快照失败 / PNG 编码失败）原先全都直接 return，剪贴板原封不动
        // 留着上一张，而零提示设计让用户毫无感知。现在每条路径都留 WARN/ERROR。
        guard let view = resolveExportView(preferred: source) else {
            Logger.warning("截图导出：无活动会话，本次未写剪贴板（剪贴板仍是上一次的内容）", module: "Screenshot")
            teardown(); return
        }
        guard let snap = view.exportSnapshot() else {
            Logger.warning("截图导出：快照失败（视图内没有有效选区），本次未写剪贴板（剪贴板仍是上一次的内容）｜" + view.diagnosticSummary, module: "Screenshot")
            teardown(); return
        }
        // F4-14：命中「跨屏选择」时留一行——这就是旧实现会静默失败的那条路，
        // 下次真机复验只要看到它，就说明导出目标已按选区所在屏纠正。
        if let startDisplay = activeView?.frozenFrame.displayID, startDisplay != snap.displayID {
            Logger.info("截图导出：热键起始屏 displayID=\(startDisplay) ≠ 选区所在屏 displayID=\(snap.displayID) → 已按选区所在屏导出（旧实现会在此静默失败）", module: "Screenshot")
        }
        // 贴图落位（全局矩形；F-1："上次区域"台账已随功能删除）
        let global = CoordinateMapper.globalRect(fromPixel: snap.pixelRectInFrame,
                                                 geometry: snap.geometry)
        let pinRect = global
        teardown()

        Task.detached(priority: .userInitiated) {
            // 合成失败也绝不丢图：退回原始裁剪图，保证剪贴板一定拿到「这一张」
            let final = Self.compositeSelectionImage(from: snap) ?? snap.base
            let png = ScreenCaptor.pngData(final)

            await MainActor.run {
                switch destination {
                case .clipboard:
                    if let png {
                        // F4-14：留一行「这次写的是哪块屏、多大」，跨屏故障现场可直接对齐
                        Logger.info("截图导出：目标屏 displayID=\(snap.displayID) 像素=\(final.width)x\(final.height)", module: "Screenshot")
                        Clipboard.write(png)
                        FSPerf.mark("export,ms=\(Int((CFAbsoluteTimeGetCurrent()-Self.perfExportStart)*1000))")
                    } else {
                        // BUG-2g：导出失败必须给反馈，不能静默吞掉
                        Logger.error("截图导出：PNG 编码失败（\(final.width)x\(final.height)），剪贴板仍是上一次的内容", module: "Screenshot")
                        self.onFeedback?("截图导出失败，请重试")
                    }
                    // 2026-09-18 用户裁定：导出成功后的描述性提示（已复制/含 N 个标注）不保留
                case .pin:
                    self.pinController?.pin(image: final, at: pinRect)
                }
                // F-4：截图历史归档已删除，导出只进剪贴板/贴图
            }
        }
    }

    /// F4-12「下载」：合成 → 会话收尾 → NSSavePanel 自选保存位置（方案 §6.2 时序隔离）。
    /// 画面在 teardown 前定格进快照，存储面板浮于正常桌面之上，规避覆盖层层级/焦点问题。
    func downloadActive(from source: SelectionView? = nil) {
        guard let view = resolveExportView(preferred: source), let snap = view.exportSnapshot() else {
            teardown(); return
        }
        teardown()   // 画面已捕获进 snap，先收会话再弹面板

        let feedback = self.onFeedback
        Task.detached(priority: .userInitiated) {
            guard let final = Self.compositeSelectionImage(from: snap) else {
                await MainActor.run { feedback?("截图合成失败，请重试") }
                return
            }
            let png = ScreenCaptor.pngData(final)
            await MainActor.run {
                Self.presentSavePanel(png: png, onFeedback: feedback)
            }
        }
    }

    /// 存储面板：默认名沿用现有时间戳命名惯例；确认写盘并入库，取消无任何副作用（决策#10）
    private static func presentSavePanel(png: Data?, onFeedback: ((String) -> Void)?) {
        guard let png else { onFeedback?("截图合成失败，请重试"); return }
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = defaultScreenshotName()
        guard panel.runModal() == .OK, let url = panel.url else {
            return
        }
        do {
            try png.write(to: url)
            // 2026-09-18 用户裁定：保存成功后的路径/信息提示不保留
        } catch {
            Logger.warning("下载保存失败: \(error.localizedDescription)", module: "Screenshot")
            onFeedback?("保存失败，请检查目录权限")
        }
    }

    private static let filenameDateFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyyMMdd-HHmmss"
        return fmt
    }()

    /// 下载默认文件名（与 saveToFile 同一命名惯例）
    private static func defaultScreenshotName() -> String {
        "工具箱截图-\(filenameDateFormatter.string(from: Date())).png"
    }

    // F-4：截图历史归档已整删（copyHistory/pinHistory 为无 UI 调用的死代码，一并移除）

    /// 有截图写入默认保存目录（<root>/Screenshots）后触发的通知回调，供宿主按需节流清理过期文件
    nonisolated(unsafe) static var onDidSaveToFolder: (() -> Void)?

    /// 自动保存到统一截图目录（F4-3：<数据根>/Screenshots），返回文件名（同秒冲突自动加后缀）
    static func saveToFile(_ png: Data) -> String? {
        let dir = SaveFolder.url
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let base = "工具箱截图-\(filenameDateFormatter.string(from: Date()))"
        var name = "\(base).png"
        var index = 2
        while FileManager.default.fileExists(atPath: dir.appendingPathComponent(name).path) {
            name = "\(base)-\(index).png"
            index += 1
        }
        do {
            try png.write(to: dir.appendingPathComponent(name))
            onDidSaveToFolder?()
            return name
        } catch {
            Logger.warning("保存截图文件失败: \(error.localizedDescription)", module: "Screenshot")
            return nil
        }
    }

    // F-1：全屏 / 上次区域流程已按用户裁定整功能删除（热键、按钮、菜单、模式代码一并移除）

    // MARK: - 纯手动长截图（采集 → 无缝编辑态 → 导出复用）

    private func beginLongScreenshot(from source: SelectionView? = nil) {
        HUD.dismiss()
        guard let view = resolveExportView(preferred: source),
              let sel = view.confirmedRect,
              sel.width >= 30, sel.height >= 30,
              let window = view.window else {
            onFeedback?("请先框选需要长截图的滚动区域")
            return
        }
        let globalSel = Self.globalRect(fromViewRect: sel, in: window)
        let screen = NSScreen.screens.first { $0.frame.intersects(globalSel) }
            ?? window.screen ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen else {
            onFeedback?("未找到选区所在显示器")
            return
        }
        let displayID = view.frozenFrame.displayID
        let scaleFactor = view.frozenFrame.actualScale(viewSize: view.bounds.size)

        // 先收起普通截图的暗幕与工具栏，仅留穿透边框与侧边实时缩略浮窗
        activeTranslateTask?.cancel()
        activeTranslateTask = nil
        removeEventMonitor()
        for panel in auxPanels { (panel.contentView as? ToolbarView)?.closeOptions() }
        for panel in auxPanels { panel.orderOut(nil); panel.close() }
        auxPanels.removeAll()
        toolbarView = nil
        toolbarOwner = nil
        for panel in panels {
            (panel.contentView as? SelectionView)?.ocr.reset()
            (panel.contentView as? SelectionView)?.translate.reset()
            panel.orderOut(nil)
            panel.close()
        }
        panels.removeAll()
        activeView = nil
        selectionView = nil
        keyPanel = nil

        let cap = LongScreenshotCaptureController()
        cap.onLog = { msg in
            Logger.info(msg, module: "Screenshot")
        }
        cap.onError = { [weak self] msg in
            self?.onFeedback?(msg)
        }
        cap.onCancelled = { [weak self] in
            self?.teardown()
        }
        cap.onCompleted = { [weak self] result, _, scr in
            guard let self, self.active else { return }
            self.longCapture = nil
            let editScreen = scr ?? NSScreen.main ?? NSScreen.screens.first
            guard let editScreen else {
                self.teardown()
                return
            }
            self.presentLongScreenshotEditor(result: result, on: editScreen)
        }
        longCapture = cap
        cap.start(
            globalSelectionRect: globalSel,
            screen: screen,
            displayID: displayID,
            scaleFactor: scaleFactor
        )
    }

    private func presentLongScreenshotEditor(result: LongScreenshotResult, on screen: NSScreen) {
        let editor = LongScreenshotEditorController()
        editor.onFeedback = self.onFeedback
        editor.onExportClipboard = { [weak self] final in
            let feedback = self?.onFeedback
            Task.detached(priority: .userInitiated) {
                if let png = ScreenCaptor.pngData(final) {
                    await MainActor.run {
                        Logger.info("长截图导出：像素=\(final.width)x\(final.height)", module: "Screenshot")
                        Clipboard.write(png)
                    }
                } else {
                    await MainActor.run { feedback?("长截图导出失败，请重试") }
                }
            }
        }
        editor.onExportSave = { [weak self] final in
            let feedback = self?.onFeedback
            Task.detached(priority: .userInitiated) {
                let png = ScreenCaptor.pngData(final)
                await MainActor.run {
                    Self.presentSavePanel(png: png, onFeedback: feedback)
                }
            }
        }
        editor.onExportPin = { [weak self] final, pinRect in
            self?.pinController?.pin(image: final, at: pinRect)
        }
        editor.onFinished = { [weak self] in
            self?.teardown()
        }
        longEditor = editor
        editor.present(result: result, on: screen)
    }

    private func beginRegionRecording(from source: SelectionView? = nil) {
        HUD.dismiss()
        guard let view = resolveExportView(preferred: source),
              let sel = view.confirmedRect,
              sel.width >= 32, sel.height >= 32,
              let window = view.window else {
            onFeedback?("请先框选需要录制的区域")
            return
        }
        let globalSel = Self.globalRect(fromViewRect: sel, in: window)
        let screen = NSScreen.screens.first { $0.frame.intersects(globalSel) }
            ?? window.screen ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen else {
            onFeedback?("未找到选区所在显示器")
            return
        }
        let displayID = view.frozenFrame.displayID
        let scaleFactor = view.frozenFrame.actualScale(viewSize: view.bounds.size)
        let callback = onStartRecording
        teardown()
        callback?(globalSel, screen, displayID, scaleFactor)
    }

    // MARK: - 会话收尾（幂等）

    func teardown() {
        // 2026-09-23 零提示：收尾立刻 dismiss 任何历史 HUD（点复制时不再残留黑条）
        HUD.dismiss()
        activeTranslateTask?.cancel()
        activeTranslateTask = nil
        longCapture?.teardown()
        longCapture = nil
        longEditor?.teardown()
        longEditor = nil
        // P0-9：随会话收尾拆除本地/全局事件监视器（installEventMonitor 注释承诺的行为）。
        // 此前 removeEventMonitor 为零调用死代码，首次截图后 mouseMoved/keyDown
        // 监听伴随进程终身——违反能耗红线①，见《能耗审计报告》问题 #1。
        removeEventMonitor()
        // F4-12：先收二级选项面板再关子窗口，避免面板锚定的视图随窗口销毁（幂等：未弹出时空操作）
        for panel in auxPanels { (panel.contentView as? ToolbarView)?.closeOptions() }
        for panel in auxPanels { panel.close() }      // 先关子窗口（工具栏/编辑器）
        auxPanels.removeAll()
        for panel in panels {
            (panel.contentView as? SelectionView)?.ocr.reset()
            (panel.contentView as? SelectionView)?.translate.reset()
            panel.orderOut(nil)
            panel.close()
        }
        panels.removeAll()
        activeView = nil
        selectionView = nil      // F4-14：会话收尾清空导出目标/工具栏归属，防下次会话误认
        toolbarOwner = nil
        keyPanel = nil
        active = false
        let c = captor
        Task { await c.invalidateCache() }
    }
}
