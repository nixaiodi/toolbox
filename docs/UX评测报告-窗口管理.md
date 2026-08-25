# 工具箱 · 窗口管理核心功能 UX 深度评测报告

> **评测视角**：普通 macOS 用户（非开发者）。以 `docs/INTERACTIONS.md`（v1.1.6 冻结交互基线）为验收标准，对全部链路做代码级走查（触发→过程→反馈→退出），对照 Magnet / Rectangle / BetterTouchTool / Hazel 式竞品常识找体验断点。
> **走查范围**：EdgeDock 全部 8 文件、WindowArrangementManager/Executor、WindowActionExecutor、SnapLayoutsOverlayView、MissionControlDetector、KeyboardInterceptor、CleaningMode 三件套、ScrollWheelFlipper、MenuBarController/PopoverView/FeatureToggleView/PermissionGuideView/AutoLaunchService/AppDelegate，约 8000 行。
> **证据格式**：`文件:行号`，均来自本次实读。

---

## 一、分功能链路走查表

### ① EdgeDock 窗口边缘吸附

| # | 步骤 | 预期（基线 §1-3） | 代码证据 | 体验判定 |
|---|------|------|------|------|
| 1 | **首次发现** | 用户应能知道"拖窗到边缘可以吸附" | 全项目无 onboarding；唯一说明是面板里 10pt 副标题「拖拽窗口到屏幕边缘吸附」`UI/WindowArrangementView.swift:53` | ❌ 纯盲手势。Magnet/BetterTouchTool 尚有菜单项可试，本功能的入口完全不可见——不知道就永远用不到 |
| 2 | 拖窗进入外缘 60px | 冰蓝磁吸线出现并跟随 | `EdgeDock/EdgeDockCoordinator.swift:118`（approachDistance=60）、`:121`（仅标题栏 60px 内判定）、30ms 轮询驱动 `:850-856` | ✅ 触发跟手，低通插值跟随顺滑（DragIndicator `followFactor=0.34`）|
| 3 | 贴近边缘 5px | 就绪态：冰蓝转暖金+呼吸脉冲 | `Coordinator:119,893-914`；配色与脉冲动画 `EdgeDockDragIndicator.swift:137-183` | ✅ 六个功能里最好的"状态语言"：颜色变化明确传达"松手就会吸" |
| 4 | 松手吸附 | 弹簧收束+涟漪+磨砂条 | `Coordinator:602-604` → `confirmAndHide()` + `showEdgeRipple()`（`DragIndicator:220-253,257-325`）| ✅ 成功反馈精致 |
| 4b | 松手但命中边界规则 | 应有解释 | 多屏内缘禁吸静默返回 nil（`Coordinator:935-941`）；`isAtScreenBoundary` 拦截只写日志（`Coordinator:1185-1187`）| ❌ 用户在接缝处松手"没反应"，不知为何 |
| 5 | 吸附后隐藏 | deepHide→alpha0.01→settle 校验重试 | `:1004-1021`（20000px 偏移 `:124`、alpha 写入 `:1009`）、重试序列 [0.3,0.6,1.0]s `:1124` | ⚠️ 工程上稳健，但 **settle 不收敛只写 Logger.warning**（`:1126-1129`），用户看到窗口露边/异常时零解释 |
| 6 | 点击磨砂条呼出 | 展开彩色线条列表 | bar 8×140px（`EdgeDockView.swift:250,245`）；bar 点击靠 CGEvent tap（`:104-149`）；点击后延迟 0.18s 展开列表（`Coordinator:1653-1657`）| ⚠️ 8px 极窄暗条**无 hover 放大、无 tooltip**（文件头注释宣称 hover 扩到 12px，实际只有 lineStrip 有 hover 态，注释失真 `EdgeDockView.swift:7`）；"这东西能点"完全靠猜 |
| 7 | 悬停色线 peek | 滑出预览，离开 0.18s 收回 | `handleLineHover→peekWindow`（`Coordinator:1660-1677,1430-1510`）、0.18s 收回 `EdgeDockSession.swift:115` | ⚠️ 预览本身流畅（0.35s easeOut），**但每次悬停都 `NSRunningApplication.activate()+AXRaise` 抢前台**（`Coordinator:1499-1500`）：扫视三条线的功夫前台应用被连续切换，正在打字会被劫走焦点 |
| 8 | 单击色线取回 | 取消吸附恢复原位 | `handleLineClicked`（`:1694-1713`）→ restore 动画回 preDockFrame（`:1316-1421`）| ✅ 恢复逻辑完备；preDockFrame 缺失时兜底屏幕居中（`:1330-1339`），重启恢复后"原位"退化为居中 |
| 9 | ⌃⌥ 锁定 | 切换锁定态，灰条+锁图标 | 按下沿触发 `:616-628`；目标优先级 peek>点击 `:623`；锁视觉 `EdgeDockView:573-588` | ⚠️ 无 peek/无点击目标时按 ⌃⌥ **静默无效**（`:623-625` 直接落空）；锁定语义实为"保持呼出"，解锁=重新藏回（`unlockSession→hideWindow` `:693`），与"锁定"字面直觉相反；磨砂条收起为 bar 模式后锁定视觉消失（`collapseToBar` 销毁线条 `EdgeDockView:315-325`）|
| 10 | Dock 图标联动呼出 | 点 Dock 图标自动呼出并锁定 | `handleDockApplicationClick`（`:407-485`），多窗歧义时放弃且吞掉本次行为只写日志（`:465-471`）| ⚠️ 用户想点图标开新窗口却被"呼出旧窗口+锁定"，歧义时又毫无动作，两种意外都无提示 |
| 11 | 重启自动恢复 | 从持久化精确恢复 | windowID 精确匹配防错藏（P0-7 修复 `:1771-1836`），陈旧条目清理 `:1810-1817` | ✅ 同登录会话内可靠；**恢复失败/跳过只写日志**（`:1778`）；强杀后窗口保持隐身直到工具箱被再次启动，期间无任何自救入口 |
| 12 | 显示器拔插迁移 | 300ms 后迁移到最外侧屏 | `:155-162`（300ms）+ 1s 节流 reconcile（`:739-744`）、迁移规则合理 `:786-809` | ⚠️ 迁移本身好；但 **暂停或关闭功能期间热插拔直接 return**（`:746` guard），已吸附窗口滞留在失效坐标区；迁移还会静默解除锁定态（`:769-777`）|
| 13 | 全屏 app / Stage Manager | 应有冲突策略 | 全文件无 AXFullScreen / Stage Manager 处理（grep 零命中）；指示线/磨砂条 `.fullScreenAuxiliary` 可覆盖全屏空间（`EdgeDockView:164`）| ❌ 未设防。全屏空间里拖不出窗口尚可自洽，但 MC/贴边 UI 与全屏空间的叠加行为未定义 |

**EdgeDock 特殊兼容策略的用户含义**：小米互联（com.xiaomi.hyperConnect）走 jump/directVisual 特殊通道（`EdgeDock/EdgeDockWindowCompatibility.swift:31-78`），红线源于实测"连续 AX 写入触发可见区保护争抢、主线程卡死 7.5 秒"（同文件 :70-73 注释）。对普通用户意味着：镜像窗口吸附/取回无动画（瞬间跳变）——**功能正确性优先于动效一致性，方向正确**，但这套"为什么有的窗口不动画"的差异没有任何用户侧解释。另发现 **`EdgeDockPeekOverlay.swift` 整文件死代码**（带可点锁定/取回按钮的胶囊，全项目 grep 仅定义处 3 处命中，从未实例化）：peek 时屏幕内没有任何操作按钮，一切操作被迫回到键盘/色条。

### ② 窗口排列 Snap（顶部三段条）

| # | 步骤 | 预期（基线 §4） | 代码证据 | 体验判定 |
|---|------|------|------|------|
| 1 | 拖标题栏到顶部 | 出现三段选择条 | 窗口顶边进入显示高 1/50 区域触发（`Core/WindowArrangementManager.swift:11,295-297`）；440×24 条、菜单栏下 15px（`:383-387`）| ✅ 触发区域合理，误触顶栏概率低于 Magnet 的整顶边（要求窗口顶边而非光标）|
| 2 | 视觉可读性 | 三段含义一目了然 | 实际绘制是三条 80×6px 细条（`Overlay/SnapLayoutsOverlayView.swift:22-27`），无布局示意图、无文字标注 | ❌ 对比 Windows Snap Layouts 的缩略布局图与 Magnet 的网格预览，"左条=左半屏、中条=全屏"只能靠猜；也没有悬停后的**落位幽灵预览** |
| 3 | 松手执行 | 松手即应分屏 | 松手后需**原地静止 0.6s** 二次校验（`Manager:224-247`，时长读自 `hoverDuration` `SnapLayoutsOverlayView:28`）；期间鼠标离开该段则取消 | ❌ 反直觉核心点：松手≠执行，必须"停住等 0.6s"；等待中移开鼠标**静默取消**（`:236-239` 只写日志）——用户最常见的抱怨将是"我明明放上去过却没分屏" |
| 4 | 执行动画 | 平滑过渡到目标位 | `AXPosition+AXSize` 两笔写入瞬时完成（`Core/WindowArrangementExecutor.swift:69-70`）| ⚠️ 窗口"闪现"到位，与系统/Magnet 的动画预期不符 |
| 5 | Finder 忽略 | Finder 不响应 | `ignoredBundleIDs` 含 finder/dock/自身（`Manager:27,456-460`）| ✅ 符合基线；但拖 Finder 窗口到顶部**完全无反应且无解释**（两模块一致忽略，`Coordinator:123` 同）|
| 6 | 撤销 | 分屏后 120s 内可撤销 | savedStates 以 `ObjectIdentifier(axElement).hashValue` 为键（`Executor:40`），命中即还原（`:42-48`），TTL 120s（`:12`）| ❌ **机制失效**：每次拖拽 `identifyWindow` 都新建 AXUIElement 实例，ObjectIdentifier 必不相同 → 恢复分支永远不可达；且撤销手势本身（再拖到顶部再选一次）无任何 UI 说明。基线承诺落空 |
| 7 | 与 EdgeDock 互斥 | 同时拖拽不冲突 | `setArrangementActive` 只被赋值从未被读取（`Coordinator:112,230`，全项目 grep 仅此 2 处）；两模块各自的全局 NSEvent monitor 并行追踪同一拖拽 | ❌ 死标志位。拖到屏幕**上角**时 Snap 条与磁吸线可同时出现，松手理论上同时触发吸附隐藏 + 0.6s 后对一个已隐藏的窗口执行 arrangeWindow |
| 8 | 布局完整度 | 至少满足半屏/全屏 | 仅 zone 0/1/2 = 左半/全屏/右半（`Executor:29-38`）| ⚠️ vs Magnet 四分格/三分格/六分格+数字键快捷键：缺四分格是最高频痛点（双显示器协作场景）；且**无任何键盘路径** |

### ③ Mission Control 增强

| # | 步骤 | 预期（基线 §5） | 代码证据 | 体验判定 |
|---|------|------|------|------|
| 1 | MC 检测 | AXObserver+稳定阈值+降级轮询+Dock 重启自愈 | 私有 AXExpose 通知（`Core/MissionControlDetector.swift:59-68`）、0.35s 稳定阈值 `:226`、2s 降级轮询 `:163`、Dock 重启重装 `:75-90` | ✅ 检测链路是全项目工程质量最高的部分之一 |
| 2 | 悬停出交通灯胶囊 | 可点击关/最小化/最大化 | `Overlay/HighlightView.swift`：红亮黄绿暗（`:105-124`）、hitTest 外扩 4px（`:63-69`）、圆点半径+3px 命中（`:176`）| ⚠️ 胶囊出现依赖 100ms 轮询的 hover 解析（`Core/WindowHoverTracker.swift:112`）；黄绿两点恒定半透明**无 hover 增亮、无 tooltip**，可点击性弱；单点命中区 ≈20px 直径，MC 缩略图密集时可点性一般 |
| 3 | ⌘Q 操作悬停窗口 | 关闭所指窗口 | **`quitApplication(pid:)` 退出整个应用**（`KeyboardInterceptor.swift:141-145` → `Core/WindowActionExecutor.swift:6-14`）| ❌ 高危语义放大：MC 里 ⌘Q 悬停某 Safari 缩略图 = 退出**全部** Safari 窗口。macOS 语义上 ⌘Q=退出 App 没错，但在"按缩略图操作单个窗口"的心智模型下极易误杀；无确认、无撤销 |
| 4 | 目标解析准确性 | 悬停哪个操作哪个 | 缩略图→CGWindow 匹配链最终兜底"宽高比最接近"（`Core/DockAXInspector.swift:297` aspect fallback）；closeWindow 同样有最终宽高比兜底（`ActionExecutor:213-223`）| ❌ 光标略偏到相邻缩略图 + 兜底链 = 可能 quit/close 一个**看都没看的窗口**。防呆缺失是本功能最大短板 |
| 5 | 匹配彻底失败时 | 应提示无法操作 | tracker 返回 pid=0 占位对象（`WindowHoverTracker:83-92`），⌘Q/⌘W 在 `guard pid > 0` 处静默返回（`ActionExecutor:19-21`）| ❌ 用户按键以为生效，实际什么都没发生，零反馈 |
| 6 | 与 EdgeDock 互斥 | MC 激活重置拖拽态 | `setMCActive(true)→resetDragState()`（`Coordinator:229`）；AppDelegate 接线（`App/AppDelegate.swift:303-333`）| ✅ 这条互斥是真实现并生效的 |

### ④ 清理模式

| # | 步骤 | 预期（基线 §12） | 代码证据 | 体验判定 |
|---|------|------|------|------|
| 1 | 进入（开关/右键） | 开启即锁定 | Combine 订阅开关即时注册 tap（`Core/CleaningModeController.swift:91-100,129-156`）；右键菜单项 `UI/MenuBarController.swift:174-181` | ⚠️ 无倒计时/确认（符合基线设计），误触成本由"常驻 HUD+鼠标逃生通道"兜住，可接受 |
| 2 | 锁定反馈 | HUD 常驻+图标变色 | 「清理模式 · 键盘已锁定 · 长按 ⌘L 三秒解锁」常驻（`Overlay/CleaningModeOverlayWindow.swift:33-50,91-99`）；图标强调色 `MenuBarController:259-267`；开启后面板自动收起（`:101-105`）| ✅ **六个功能中反馈设计最完整**：解锁手势在黑屏状态下始终可见可学，直接回答了"黑屏时怎么知道要长按 ⌘L" |
| 3 | 键盘拦截范围 | 全键盘消费含 F 区 | keyDown/keyUp/flagsChanged 全掩码、优先级 100（`Controller:36-43`）；未锁定零注册 `:116-118` | ✅ 外接键盘天然覆盖（CGEvent tap 系统级）|
| 4 | 解锁手势 | ⌘L 同按 3.0s，混键作废 | holdDuration=3.0（`Controller:53`）、autorepeat 不作废 `:204`、其他修饰键作废 `:245-262`、先 L 后 ⌘ 兼容 `:255` | ✅ 严格规则全部落实；进度环 30fps 且仅在按住期间存活（`OverlayWindow:106-110`），能耗合规 |
| 5 | 安全输入防护 | 开启前拒绝+期间复检警告 | `IsSecureEventInputEnabled` 预检拒绝（`Controller:138-145`）、2s 复检 fail-open+琥珀警告 `:303-328`、HUD 副标题变警示色 `OverlayWindow:235-243` | ✅ fail-open 是正确的安全取向，且用户可见 |
| 6 | 退出/崩溃 | 键盘必恢复 | 状态不持久化、tap 随 Mach port 销毁（`Controller:16-19` 注释与实现一致）| ✅ |
| 7 | 鼠标/触控板 | 不锁定 | 掩码不含鼠标事件；HUD 明示「触控板不受影响」`OverlayWindow:44` | ✅ 符合本期范围，且把边界写进了文案（好实践）|

### ⑤ 滚轮方向翻转

| # | 步骤 | 预期（基线 §6） | 代码证据 | 体验判定 |
|---|------|------|------|------|
| 1 | 开关即时性 | 即开即用即停 | Combine 订阅 `$enableScrollWheelFlip` 即时注册/注销（`Core/ScrollWheelFlipper.swift:36-44,77-84`）| ✅ |
| 2 | 区分触控板 | 连续事件放行 | `scrollWheelEventIsContinuous==1` 放行、==0 翻转（`:103-114`）；integer+point delta 双翻 `:117-135` | ✅ 原理是社区标准做法；**失效场景**：罗技 Options+/MX Master 等驱动开启平滑滚动后以连续事件投递"鼠标"滚轮 → 被当触控板放行，翻转失效。设置处只有一个孤零零的「翻转滚轮」标签（`UI/PopoverView.swift:150`），无任何原理说明、无失效排查指引 |
| 3 | tap 自愈 | 被禁自动重启 | `tapDisabledByTimeout/UserInput → tapEnable(true)`（`Core/EventTapManager.swift:195-207`）| ✅ |
| 4 | 生效感知 | 应能确认"当前已翻转" | 无状态提示、无测试滚动区、与系统"自然滚动"的关系未说明 | ⚠️ 用户唯一验证方式是拿去滚两下试 |

### ⑥ 菜单栏主界面（Popover + 右键）

| # | 步骤 | 预期（基线 §7） | 代码证据 | 体验判定 |
|---|------|------|------|------|
| 1 | 左键 Popover | 权限页/五 tab+底部卡片 | 340px 宽（`UI/PopoverView.swift:59`）；五 tab 等宽胶囊防压缩（`:85-121`，2026-08-24 踩坑修复留档）；tab 即时切换无动画 `:100-101` | ✅ 组织清晰；注：任务书所述"两 tab"已演进为五 tab（截图/剪切板/调度中心/窗口排列/清理模式，`:9-25`）|
| 2 | 权限引导流 | 状态灯+跳转+手动"+"指引 | 双状态灯、跳转按钮、屏幕录制"+"图文指引、刷新检测（`UI/PermissionGuideView.swift:12-91`）；授权前 5s 轮询授权后自停（`Services/AccessibilityService.swift:13,117`）| ✅ 引导完整；⚠️ 但权限未齐时**整个面板只剩权限页**，功能无法预览——新用户在授权前对"这工具能干嘛"一无所知 |
| 3 | 底部卡片 | 暂停/自启/翻转滚轮 | 三开关挤一行，标签各 2 字无副标题（`PopoverView:146-154`）| ⚠️ "暂停"暂停的是什么、"自启"失败与否均无说明；AutoLaunchService 注册异常仅 Logger 吞掉（`Services/AutoLaunchService.swift:40-42`），开关状态可能与真实注册状态背离而无提示 |
| 4 | 右键菜单 | 暂停/清理模式/截图三项/自启/恢复吸附(N)/关于/退出 | `MenuBarController:161-232`；「解除清理模式（键盘已锁定）」动态文案 `:174`；「恢复所有吸附窗口（N个）」仅有吸附时显示 `:201-210` | ✅ 结构合理、动态状态文案是好实践 |
| 5 | 关于页 | 版本以外信息 | 系统标准 About Panel，仅名称+版本（`:54-63`）| ⚠️ 无更新渠道/功能一览/隐私声明（纯本地是卖点却没写）|

---

## 二、跨功能共性问题

1. **静默失败是系统性风格，而 toast 基建其实已经存在**。截图模块有成熟的 `HUD.show()` 轻量提示组件并在 30+ 处调用（`Toolbox/Screenshot/UI/Support.swift:33` 起、`SessionCoordinator.swift:209-435` 等），但 EdgeDock/Snap/MC/滚轮四个模块**零接入**：吸附被边界规则拒绝（`Coordinator:1185-1187`）、settle 不收敛（`:1126-1129`）、Snap 校验取消（`Manager:237-239`）、⌘Q pid=0 空操作（`ActionExecutor:19-21`）、自启动注册失败（`AutoLaunchService:40-42`）……全部只进 Logger。产品优化清单 P1-1 所指的 toast 缺失，准确说是"**基建闲置，未接入窗口管理链路**"。修复成本低（组件现成），收益极高。

2. **成功反馈与失败反馈严重不对称**。成功时有涟漪、弹簧收束、呼吸脉冲、dock 变形动画（精雕细琢），失败时一律无声无息。用户对"为什么没反应"的归因成本全部转嫁给自己。

3. **新手引导整体缺失**。六个功能无一有首用引导；EdgeDock 和 Snap 是纯"盲手势"（拖到边缘/拖到顶部），其存在感在 UI 上分别只有一行 10pt 副标题和零说明。对比 Hazel 的规则模板库、BetterTouchTool 的示例预设，本工具的功能价值发现全靠运气。

4. **互斥矩阵不完整**：MC↔EdgeDock ✅（`Coordinator:229`）、MC↔Snap ✅（`Manager:125-131`）、清理模式↔其余 ✅（优先级 100 先消费，`Controller:43`）；唯独 **Snap↔EdgeDock 是死标志位**（`isArrangementActive` 从未被读取）。

5. **中断恢复体系是显著强项**：睡眠/唤醒全模块 suspend/resume（`AppDelegate:169-194`）、Dock 重启重装 observer（`Detector:75-90`）、event tap 被系统禁用自动重启（`EventTapManager:195-207`）、SIGTERM 恢复窗口+还原系统设置（`AppDelegate:81-86,455-478`）。这套底座比多数竞品扎实，问题只在"恢复的结果不告诉用户"。

6. **私有 API 依赖无降级告知**：CGSSetWindowAlpha、_AXUIElementGetWindow、AXExpose 通知贯穿主链路，一旦未来 macOS 收紧，故障形态会是"整体失灵"且用户无从得知原因。

---

## 三、完整问题清单

| 严重度 | 场景 | 证据 (file:line) | 改进建议 |
|---|---|---|---|
| **P0** | MC 中 ⌘Q 悬停略偏 → 宽高比兜底错配 → **退出整个无关应用**，无确认无撤销 | `KeyboardInterceptor.swift:143` + `WindowActionExecutor.swift:213-223` + `DockAXInspector.swift:297` | ⌘Q 降级为 closeWindow 或加一次确认 HUD（"将退出 Safari 的全部 N 个窗口 ⏎确认"）；兜底匹配失败宁可不做 |
| **P0** | EdgeDock 强杀/崩溃后窗口保持隐身（alpha0.01+屏外），直到工具箱下次启动；若期间持久化失效则永久失联，恢复失败仅日志 | 隐藏机制 `Coordinator:1004-1021`；优雅退出才恢复 `App/AppDelegate.swift:196-208` vs SIGTERM `:81-86`；恢复失败日志 `Coordinator:1778` | 提供"急救"入口：菜单栏常驻「恢复所有吸附窗口」即使 count=0 也显示并可按持久化 JSON 兜底还原；启动时若发生恢复失败弹一次性说明 |
| **P1** | Snap 的 120s 撤销永不生效（ObjectIdentifier 每次新建必变），承诺落空且手势无说明 | `WindowArrangementExecutor.swift:40-48` | 改用 windowID/pid 为键；同时在 Snap 执行后 HUD 提示「已左半屏 · 再拖到顶部可选原位置还原」 |
| **P1** | 窗口管理四模块静默失败零反馈（toast 基建闲置） | `Screenshot/UI/Support.swift:33`（现有组件）vs `Coordinator:1186,1127`、`Manager:237`、`ActionExecutor:20` | 把 HUD.show 接入上述四处及以上失败分支 |
| **P1** | Snap 松手后需静止 0.6s 才执行、移开即静默取消，违背"松手即贴"直觉 | `Manager:224-247`、`SnapLayoutsOverlayView:28` | 缩短至 0.15-0.2s 或改为松手立即执行+抖动容差；取消时 HUD 说明原因 |
| **P1** | peek 悬停即 activate+raise 抢前台，打字输入被劫 | `Coordinator:1499-1500` | peek 预览阶段只 raise 不 activate（去掉 NSRunningApplication.activate，保留 kAXRaiseAction 于取回时） |
| **P1** | 滚轮翻转对平滑滚动型鼠标（罗技驱动等）失效且无任何说明 | `ScrollWheelFlipper.swift:103-114`；`PopoverView.swift:150` | 设置行副标题注明"模拟传统滚轮的鼠标有效；驱动级平滑滚动可能不适用"；提供最近一次翻转命中状态的诊断行 |
| **P1** | 首次使用零引导：EdgeDock/Snap 盲手势不可发现 | 全局；仅 `WindowArrangementView.swift:53` 一句副标题 | 首次授权完成后播一次 10s 图解引导（拖窗示意→磁吸线→磨砂条），或在 Popover 增加「玩法」卡片 |
| **P1** | 暂停/关闭功能期间拔显示器，reconcile 直接跳过，吸附窗口滞留失效坐标 | `Coordinator:746` | guard 前先做纯坐标迁移（不依赖功能开关），或暂停恢复时强制补一次 reconcile |
| **P2** | Snap↔EdgeDock 无互斥，上角同拖可双触发；isArrangementActive 是死标志 | `Coordinator:112,229-230`（grep 全项目仅 2 处赋值无读取） | 让 EdgeDock 在 arrangement overlay 可见时挂起 dock 判定，反之亦然；或删除死标志避免误导 |
| **P2** | 磨砂条 8px 无 hover 放大/tooltip，可点击性不可发现；头注释宣称 hover 12px 与实现不符 | `EdgeDockView.swift:7,250`；bar 模式 ignoresMouseEvents=true 靠 tap 命中 `:104-149` | bar 加 hover 增亮+微扩（需改 tap 命中为区域判定即可）；修正注释 |
| **P2** | EdgeDockPeekOverlay（peek 胶囊操作钮）整文件死代码，peek 无屏幕内操作 | grep 全项目仅定义 3 处 | 接线或删除；接线则 peek 时显示锁定/取回胶囊，可替代部分键盘操作 |
| **P2** | 色线颜色可重复：colorIndex=当前数量，取回后再吸附会撞色 | `Coordinator:1189-1190` | 改为"未占用色号中最小者"分配 |
| **P2** | lineStrip 打开期间整条 40px 边缘竖栏吞掉落点点击 | `EdgeDockView.swift:165,308-310,459-477` | contentView hitTest 限定在线条 frame 内，空白区放行 |
| **P2** | MC 胶囊黄/绿钮恒暗、无 hover 增亮，命中区 ~20px | `HighlightView.swift:116-123,176` | tracking-area hover 增亮对应圆点；命中半径再放宽至 +5px |
| **P2** | 自启动注册失败静默，开关状态与 SMAppService 实际状态可能背离 | `AutoLaunchService.swift:31-43`；`SettingsService.swift:34-37` | 失败时 HUD 提示并把开关回读到 isEnabled 真值 |
| **P2** | 首启静默改写系统 WindowManager 两项设置（接管原生分屏默认开） | `AppDelegate.swift:100-108,400-449` | 首改时 HUD/通知告知"已临时关闭原生窗口整理，退出/关闭开关时自动还原" |
| **P2** | settle 不收敛、Dock 点击歧义、恢复跳过等用户可感知异常仅 Logger | `Coordinator:1126-1132,465-471,1778` | 统一映射为一条 HUD/状态中心条目 |
| **P3** | ⌃⌥ 无有效目标时静默无效 | `Coordinator:623-625` | 无目标时轻微 shake 提示或忽略即可（记录在引导里） |
| **P3** | Finder 窗口拖顶/拖边完全无反应无解释（两模块一致忽略） | `Manager:27`、`Coordinator:123` | 引导文案注明"Finder 窗口不支持" |
| **P3** | 多屏内缘禁吸无提示 | `Coordinator:935-941` | 内缘拖入时磁吸线短暂显示为禁止色（红）一闪 |
| **P3** | 重启恢复后 preDockFrame 丢失，"恢复原位"退化为居中 | `Coordinator:1793,1330-1339` | 持久化 preDockFrame 四元组即可修复 |
| **P3** | 关于页信息极简，纯本地隐私卖点未展示 | `MenuBarController.swift:54-63` | 关于页加一行"所有数据仅存本机"与反馈渠道 |

---

## 四、评分

| 功能 | 完整度（百分制） | 体验（10 分制） | 一句话依据 |
|---|---|---|---|
| ① EdgeDock 吸附 | **82** | **6.5** | 核心链路/多屏/恢复/特殊窗口兼容全部落地且工程底座强；扣在发现性为零、peek 抢焦点、失败静默、胶囊死代码、跨场景兜底提示缺失 |
| ② Snap 排列 | **55** | **4.5** | 能用但反直觉（0.6s 静止校验+静默取消）、撤销机制实际失效、仅三种布局无键盘路径、与 EdgeDock 无真互斥 |
| ③ MC 增强 | **70** | **5** | 检测与自愈一流、胶囊可用；⌘Q 整应用退出+宽高比兜底构成误伤链，pid=0 静默空转 |
| ④ 清理模式 | **92** | **8.5** | 常驻 HUD 解决了解锁手势可发现性，安全输入 fail-open+复检+琥珀警告齐备，能耗合规；仅缺进入前确认这类锦上添花项 |
| ⑤ 滚轮翻转 | **75** | **6** | 原理正确、即时生效、自愈可靠；对驱动级平滑滚动鼠标静默失效且无说明 |
| ⑥ 菜单栏主界面 | **78** | **7** | 五 tab 组织清晰、权限引导完整、右键动态文案好；底部开关无解释、关于页单薄、权限前无法预览功能 |

---

## 五、30 秒电梯点评

这是一款**底座像老手、门面像新手**的菜单栏工具箱：睡眠唤醒自愈、Dock 重启重装、事件 tap 自愈、崩溃恢复防错藏（P0-7）这套"看不见的地方"做得比多数竞品扎实，清理模式更是教科书级——常驻 HUD 把"长按 ⌘L 三秒"变成黑屏状态下也学得会的手势。但它把最贵的成本花在了用户看不见处，最便宜的成功学却没做：**失败一律沉默**——吸附被拒、校验取消、⌘Q 空转、自启失败，全都不吭声，而现成的 HUD 组件就在隔壁截图模块里闲置；**招牌功能靠缘分**——EdgeDock 和 Snap 都是没有任何引导的盲手势，第一次拖到边缘前的用户根本不知道它们存在；**两个危险缺口**——MC 里 ⌘Q 会以"宽高比最接近"的兜底逻辑退出整个应用，Snap 的 120 秒撤销因一个 ObjectIdentifier 键位选择从未生效过。修好"沉默"、堵住"误伤"、接活"撤销"，这个产品的体感分能从 6 分档直接跳到 8 分档。
