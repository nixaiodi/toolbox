# 更新日志（CHANGELOG）

> 记录规范：每个条目标注日期与版本构建戳；「修复」需附验证证据；智能体每完成一个任务应在此追加一行。
> 版本规则见 PROJECT_CONVENTIONS.md：主版本号经李工批准才改，构建戳由 build.sh 自动生成。

---

## 2026-08-26 · 修复 F4-10b：工具栏图标颜色随系统外观自适应（白→黑）

- **问题**：图标写死白色，浅色系统外观下玻璃底渲染偏亮（hudWindow+0.45 深色 tint 压不深），
  白图标在浅底上几乎不可见（用户实机反馈）。
- **修复**：图标与颜色钮展开指示、色点初值改 `NSColor.labelColor` 自适应——浅色外观渲染黑色
  （用户所要），深色外观自动回白，任何外观下均可见；背景玻璃不动。
- **验证**：浅色外观样张目检（黑图标+浅底=参考图样式）；build 门禁 78/0。

## 2026-08-26 · 优化 F4-10：标注工具栏图标 UI 统一（细线描边语言）

- **问题**：七个工具图标混搭四种风格（实心箭头/字体 T/实心马赛克块/描边方框），
  且马赛克·橡皮激活后的子模式态用 SF Symbols，与自绘图标两套语言。
- **统一**：全部重绘为同一规格——1.7pt 圆头圆角描边、12pt 统一内容域、描边为主 + 小面积
  实心点缀（箭头头部/像素点）；文字 T 改笔画绘制（线宽与其他图标严格一致）；序号=圆圈描边 +
  笔画"1"（保留数字语义）；四个子模式态（马赛克方框/画笔、橡皮画笔/虚线方框）同语言自绘，
  弃 SF Symbols 混搭。
- **验证**：图标条样张（深色工具栏底 + 静息 7 枚 + 激活态 4 枚）人工目检；./build.sh 门禁
  全绿（SelfTest 78/0）。

## 2026-08-26 · 功能 F4-9：注释气泡标注工具（新增第七工具）

- **交互**（用户批准 + 三轮反馈迭代定稿）：点击放置「锚点色点+深色圆角气泡」，放置瞬间实时
  预览完整气泡（框+帆形曲尾+色点，与渲染器共用 CalloutLayout 几何）；默认尾朝左；空文本时
  点框体=翻转尾巴；Enter 提交（空文本/Esc 放弃）；已提交后原地点击=回填编辑、按住拖动=整体
  移动、⌫ 删除、滚轮缩放；快捷键 7；IME 组字中 Enter/Esc 不劫持。
- **视觉**（反馈③）：聊天气泡式——大圆角（随字号 8~16pt）+ 两侧外弧「帆形曲尾」（细长弯角，
  尖端与色点留呼吸间隙）+ 深色框（#262629 @0.96）；文字与锚点跟色板色打通（反馈②，黑回落白，
  编辑中换色实时生效）；多行自动换行（CTFramesetter，限宽=选区 45%）。
- **实现**：ToolKind.callout（末位追加不打乱 1-6 肌肉记忆）；Annotation 复用 points[锚点,框位]
  +text 零迁移；尾巴方向由框-锚点相对方位推导（零新增字段）；CalloutLayout 共享几何模块
  （渲染器/编辑器/命中三方同源）；CalloutEditorView 多行编辑器（透明底、Enter/Esc 直采、
  空文本点框翻转、文字变化框高自适应）；编辑走 ReplaceAnnotationCommand（撤销完整往返）。
- **验证**：./build.sh 成功；SelfTest 像素回归 78/0（新增注释 11 项：框位/曲尾/色点/色板色
  文字/翻转/钳位/垂直分支/框内无尾）；渲染样张四形态（默认/翻转/深底/多行）人工目检通过。
- **文档**：INTERACTIONS §13.2 注释条目。

## 2026-08-26 · 修复 F4-8b：色板点击切换不生效（NSPopover transient 吞点击 → 改自建子面板）

- **症状**：色板能弹出收起，但点击颜色不切换——弹层直接关闭、色值不变（李工实机反馈）。
- **根因**：macOS 26 下 NSPopover 的 transient 关闭机制在「高层级覆盖层 + 子窗口」组合下，
  把弹层内部 mouseDown 误判为外部点击——先收弹层再吞事件（合成点击探针 4/4 复现；
  performClick 对照 100% 通，锁定事件路由层）；外部改层级后 `isShown` 还会粘滞。
- **修复**：弃用 NSPopover，改与工具栏同源的无铬边框子面板（`ColorPalettePanel`，
  addChildWindow 随工具栏拖动、层级 screenSaver+2、直角深空底色与工具栏统一）；
  外部点击关闭用展开期限定的本地监视器（show 装 / close 拆 / teardown 兜底，非常驻）；
  点主钮放行由主钮自身开合，避免关了又开。
- **证据**：合成真实点击压测三轮全过（colorIndex 4→5→4，选中即收起）；李工物理点击实机抓栈
  `dotTapped → sendAction → selectColor` 全链路命中。
- **验证**：./build.sh 成功（小米兼容门禁 + 截图 SelfTest 门禁全绿）。
- **踩坑归档**：`docs/decisions/2026-08-26-NSPopover-transient吞色板点击改子面板.md`
  （通用规则：macOS 26 悬浮体系不用 NSPopover 承载可点击内容；双通道探针定位法）。

## 2026-08-26 · 功能 F4-8：标注颜色收起为二级色板（交互变更·已批准）

- **改动**：工具栏六色点全展（~155pt）收缩为「当前色单钮 + 展开指示」（34pt），点击弹出
  NSPopover 二级色板（transient 点外自动关闭、darkAqua 同调深空玻璃、层级抬至 screenSaver+2）；
  选中即收起回刷主钮；Esc 在弹层开着时先收弹层（会话监视器单汇合点拦截）再走取消链；
  teardown 先收弹层再关子窗口。工具栏总宽 597 → 476。
- **证据**：实机钩子全链路断言：展开 shown=true → 选第 3 色 → shown=false 且 colorIndex=2、
  主钮变绿；零新增事件监视器/定时器。
- **验证**：./build.sh 成功（小米兼容门禁 + 截图 SelfTest 门禁全绿）。
- **交互基线**：INTERACTIONS §13.2 增补颜色弹层链路（李工 2026-08-26 批准）。

## 2026-08-26 · 修复 F4-7：截图工具栏贴屏幕左右缘溢出

- **改动**：`snapTo` 水平钳位用设计常量 513，而面板实际被控件栈约束撑到 ≈597（实机 frames.log
  两次证实），贴右缘时整条溢出屏幕 84pt 且居中偏移 42pt；所在屏经 `window.screen` 传参，
  为 nil 时副屏选区按主屏钳位直接出屏。修复：钳位前先把窗口尺寸同步到内容视图 `fittingSize`
  并以真实 `frame.size` 计算；所在屏改按选区矩形反推（`intersects(sel)`），传参仅兜底；
  垂直两级吸附冻结策略不变。
- **证据**：实机程序化断言 FS_TOOLBAR_EDGE=left/right 各一次会话：contained=true，
  overflowL/overflowR=0（贴左钳在屏左+8，贴右收在屏右-8）。
- **验证**：./build.sh 成功（小米兼容门禁 + 截图 SelfTest 门禁全绿）。
- **踩坑归档**：`docs/decisions/2026-08-26-工具栏钳位必须用约束解算真实尺寸.md`
  （通用规则：钳位几何一律取约束解算真实值；多屏所在屏从目标矩形反推）。

## 2026-08-26 · 修复 F4-6：截图工具栏圆角直角残影（裁定改直角）

- **改动**：macOS 26 液态玻璃下 NSVisualEffectView 材质 backdrop 与窗口阴影均不服从
  layer.cornerRadius 裁剪，官方 maskImage 通道也无法同时收敛（2026-08-25 三轮迭代实机证实），
  「圆角内容 + 直角窗口」的形状差以圆角外侧直角残影形式稳定泄漏。按李工裁定放弃圆角：
  删除玻璃层/色调层 cornerRadius=15 并拆除 maskImage/shadowPath 补救代码，
  工具栏内容与边窗同为直角，形状恒一致后残影几何上不可能出现。
- **证据**：实机会话截屏四角 4× 放大全部干净（`docs/decisions/assets/2026-08-26-toolbar-square/`）；
  吸附位置、控件布局与改前一致。
- **验证**：./build.sh 成功（小米兼容门禁 + 截图 SelfTest 门禁全绿）。
- **踩坑归档**：`docs/decisions/2026-08-26-截图工具栏圆角残影改直角.md`
  （通用规则：覆盖层 HUD 圆角须逐层核对内容 alpha 形状；macOS 26 下悬浮条一律直角或自绘底色）。

---

## 2026-08-25 · 修复 F4-5：截图标注 ⌘Z 撤销失效（keyCode 静默分支吞键）

- **改动**：`SelectionView.keyDown`（.annotating）中 Z 键 keyCode=6 先命中静默备用位分支
  `case 6, 7, 8, 9, 11: break` 被整体吞掉，永远走不到 `default:` 里的 ⌘Z 判定——
  撤销快捷键自集成日起从未生效（工具栏 ↩ 按钮不经 keyDown 故一直正常）。
  修复：⌘Z/⇧⌘Z 判定提前到 keyCode switch 之前（同时接纳 ⇧ 大写 "Z"，原 `chars == "z"`
  小写比对连重做也是坏的）；`SessionCoordinator` 会话期本地监视器补 ⌘Z/⇧⌘Z 直连路由
  （与 Esc 同纪律、不依赖 key 窗口归属；文字编辑中让位输入框文本撤销、选区阶段不拦截）；
  备用位注释由误标的 y u i o p 更正为实际键位 Z X C V B。
- **证据**：kVK_ANSI_Z=0x06 恰在静默集合内；⌫/Enter/Esc/数字选工具/↩↪ 行为零变化；
  文字编辑期 ⌘Z 仍为文本撤销。
- **验证**：./build.sh 成功（小米兼容门禁 + 截图 SelfTest 67/67 全绿）。
- **踩坑归档**：`docs/decisions/2026-08-25-keyCode静默分支吞掉⌘Z撤销.md`（通用规则：
  修饰键组合判定必须先于裸键静默分支；静默吞键是高危结构）。

## 2026-08-25 · 紧急修复 P0-11：剪切板闲置降频死路径激活（空闲唤醒 -75%）

- **改动**：`ClipboardMonitor.poll()` 未变化分支补闲置判定——面板关闭且持续无变化超过 600s 时
  重建 Timer 至 `idleInterval=2.0s`；任一次复制经既有恢复逻辑立即回到 0.5s。
  此前「闲置放宽」策略从未生效（scheduleTimer 仅在 poll 到变化时被调用），空闲恒为 2 wakeups/s。
- **证据**：能耗审计报告·白捡清单 #2；代码走查：落到 idleInterval 后条件不再满足、无重复重建；
  tolerance（间隔×0.5）行为不变；捕获/去重/回贴与 INTERACTIONS §11 无差异。
- **验证**：./build.sh 成功（双门禁全绿）。
- **能耗自评**：空闲 10 分钟后唤醒 2/s→0.5/s（**-75%**），叠加 P0-9 后「极低能耗」宣称实质兑现。

## 2026-08-25 · 紧急修复 P0-10：分屏撤销功能复活（savedStates 键 ObjectIdentifier→windowID）

- **改动**：`WindowArrangementExecutor.arrangeWindow` 撤销键改用稳定的 `CGWindowID`；
  此前 `ObjectIdentifier(axElement).hashValue` 因 AXUIElement 实例每次拖拽手势都重建而永不命中，
  恢复分支自交付起不可达——INTERACTIONS §4「120s 内再次 Snap 即还原」承诺落空（UX 评测报告裁决项）。
- **证据**：Manager.identifyWindow 每次经 `AXUIElementCreateApplication(pid)` 新建实例（Manager:427）；
  修复后同 windowID 二次 Snap 命中 `savedStates` 走恢复分支；无 windowID 时跳过保存并记 warning。
- **验证**：./build.sh 成功（双门禁全绿）；§4 其余链路（三段布局/0.6s 校验/Finder 排除）零改动。
- **能耗自评**：无新增常驻资源；仅字典键类型变化。

## 2026-08-25 · 紧急修复 P0-9：截图会话事件监视器泄漏（能耗红线违例 #1）

- **改动**：`SessionCoordinator.teardown()` 补调 `removeEventMonitor()`——此前该方法为零调用死代码，
  首次区域截图后本地 `[.mouseMoved,.keyDown]` 与全局 `[.mouseMoved]` 监听伴随进程终身。
- **证据**：能耗审计报告问题#1；grep `removeEventMonitor` 此前全库零调用，现 teardown 内恰一处调用；
  截图四链路行为与 INTERACTIONS §13 无差异。
- **验证**：./build.sh 成功（小米兼容门禁 + 截图 SelfTest 门禁全绿）。
- **能耗自评**：空闲基线下降（消除终身高频事件投递唤醒），符合「只降不升」。

## 2026-08-25 · 细节优化四连：F4-1~F4-4（tab 动画剔除 / 截图页紧凑化 / 存储位置打通 / 历史库并入）

> 需求来源：李工 2026-08-25 口头需求四点（已转任务卡 F4-1~F4-4 执行）。总目标：降低冗余设计、
> 降低功耗、提升使用体验。

### 改动明细

1. **F4-1 tab 切换动画剔除**：`PopoverView.pillTab` 移除 `withAnimation(.easeInOut 0.18)` 包裹，
   五个 tab 点击即时交换内容。能耗自评：消除每次切换的一次瞬时插值动画开销；空闲基线功耗本就
   不受动画影响，如实记录不夸大。
2. **F4-2 截图页快捷键一排四项**：原 4 行纵向列表（约 190pt）压缩为单行等宽单元格（约 80pt），
   上=动作名、下=实际组合键，点击即进入录制态；提示语仅录制期间出现一行。录制规则不变
   （须含 ⌘/⌥/⌃、Esc 取消、displayFull 展示、占用冲突原组合保持）。
3. **F4-3 存储位置打通**：新增 `ToolboxStorage` 统一数据根（设置键 `toolboxStorageRoot`，
   默认 `~/Library/Application Support/Toolbox`），派生 `<root>/Clipboard`、`<root>/Screenshots`、
   `<root>/ScreenshotHistory` 三目录；截图保存（💾/贴图另存/HUD 文案/工具栏提示/截图页数据卡片）
   全部改走统一目录，随剪切板「存储位置」一处设置全局生效；旧键 clipboardStoragePath 启动时
   一次性换算后删除（分支A 目录名 Clipboard 零搬运；分支B 库文件下移一层）。
   `~/Pictures/轻截图` 已导出的历史文件原地保留。
4. **F4-4 历史库并入并隐藏入口**：HistoryKit 保持纯净（宿主经 `relocate(to:)` 注入目录），
   新增幂等一次性迁移把 FeatherSnap/history 合并迁入统一目录（旧条目按时间接续排在后），
   完成后清空旧目录与空壳 FeatherSnap；截图页「数据」卡片删除「历史数据目录」行，仅保留
   动态路径的「截图保存目录」。决策依据见 `docs/decisions/2026-08-25-存储位置统一打通.md`
   （显式推翻 2026-08-24 集成决策三的「零迁移」条款）。

### 验证

- `./build.sh` 成功（小米兼容门禁 + 截图 SelfTest 门禁全绿）；
- 新增独立迁移测试工具 `Tests/F4StorageMigrationTests/main.swift`（编译真实源码 + 临时目录模拟），
  18 项断言全部通过：合并顺序 / 幂等重跑 / WAL+Images 下移 / 分支A 零搬运 / 空旧键清键 / 路径缩写；
- 本机实况核对：剪切板自定义目录为「任意目录」形态（走分支B），FeatherSnap/history 仅空索引 0 条待迁；
- 能耗红线：无新增常驻 Timer / EventTap / 轮询（迁移均为启动时一次性事件驱动）。

---

## 2026-08-24 · 修复：截图热键设置闪退面移除 + 改键显示错误 + Carbon 串扰（F3-R2）

> 需求来源：李工实测反馈——①设置截图快捷键后应用闪退；②设置 ⌥F1 后界面仍显示默认 ⌥A；
> ③旧设置窗风格与工具箱不统一。

### 根因与修复

1. **改键后仍显示旧默认（实锤修复）**：旧界面渲染文案 = 修饰键符号 + **动作固定字母**
   （`displayString + displayLetter`），与实际录制的键码无关——⌥F1 存储成功
   （defaults 解码实锤 `{"region":{"keyCode":122,"modifiers":2048}}`）但显示恒为 "⌥A"。
   修复：HotkeyKit 新增 `HotkeyKeyName` 键码表（含 F1–F12）+ `HotkeyCombo.displayFull`，
   所有展示一律用实际键名；用户已保存的 ⌥F1 无需重设即正确显示。
2. **Carbon 热键跨模块串扰（真实缺陷，顺手根治）**：剪贴板热键 handler 不校验签名、
   对一切 kEventHotKeyPressed 返回 noErr 并触发自己——同进程的截图热键按下时会同时误开剪切板面板。
   双向修复：剪贴板（'TBCB'）与截图（'fshp'）两个 handler 均校验 EventHotKeyID 签名+ID，
   不匹配返回 eventNotHandledErr 交还事件流。
3. **闪退面整体移除**：两次注入复现未果（无 .ips 崩溃报告），但崩溃发生在旧自绘设置窗栈
   （NSWindow+自定义第一响应者录制器+通知回环）。处置：整个旧栈删除，热键设置改为面板内行内录制
   （复刻剪切板页成熟模式：本地监视器仅录制期间存在），既满足风格统一诉求也消灭该类故障面。

### 其他改动

- 「截图」页新增「历史记录」保留档位（10–100 条 Picker）与「数据」目录卡片；
- 截图动作入口加单行 INFO 日志（低频，[FSBAR] 先例），路由问题可凭日志定位；
- 删除 `Toolbox/Screenshot/UI/SettingsWindow.swift`（SettingsController/HotkeyRecorderView 随之退役）。

- 改动文件：`Toolbox/Screenshot/ScreenshotModule.swift`、`Toolbox/Screenshot/HotkeyKit/HotkeyCombo.swift`、
  `Toolbox/Screenshot/HotkeyKit/HotkeyManager.swift`、`Toolbox/UI/ScreenshotSettingsView.swift`、
  `Toolbox/Clipboard/ClipboardHotkeyManager.swift`。
- 验证：build 成功（双门禁）；系统级按键注入实测——⌥F1 触发区域会话日志 ✅、⌥V 剪贴板面板状态翻转 ✅、
  未注册组合零路由 ✅、全程进程存活 ✅。⚠ 注意：从终端直启二进制时 TCC 屏幕录制归属终端上下文，
  权限引导窗会出现属正常现象；经 Finder/open 启动不受影响。

---

## 2026-08-24 · 优化：面板 tab 顺序与 UI 统一（F3-R1）

> 需求来源：李工验收反馈三条——①tab 顺序调整为截图、剪切板居前；②部分 tab 胶囊被挤成圆形；
> ③截图页蓝色系与其他四页黑色磨砂风格不统一。

- **tab 顺序**：`PopoverTab` 重排为 截图(0)/剪切板(1)/调度中心(2)/窗口排列(3)/清理模式(4)，默认选中截图；
- **圆形胶囊根因**：五段自然宽度总和超出面板可用宽度，SwiftUI 对超宽 HStack 不均匀压缩所致
  （非样式差异）。修复：每段 `frame(maxWidth:.infinity)` 强制等宽均分（57.6pt/段 ≥ 最长标题 47.7pt，
  余量 9.9pt），容器内边距 20→16、间距 6→5；实测渲染无压缩；
- **截图页重写**：复用剪切板页同款黑色半透明磨砂卡片语言（black 0.4 卡片 + white 0.1 描边 +
  白色胶囊按钮 + GlassToggle），移除全部强调色；快捷入口改为图标卡片按钮。
- 改动文件：`Toolbox/UI/PopoverView.swift`、`Toolbox/UI/ScreenshotSettingsView.swift`、`docs/INTERACTIONS.md` §7。
- 验证：build 成功（双门禁通过）；离屏渲染 harness 实际布局成功；标题宽度逐字测量余量 9.9pt。

---

## 2026-08-24 · 新增：截图功能（F3）——轻截图（FeatherSnap）整体并入工具箱，只保留一个应用

> 需求来源：李工 2026-08-24 指令「把轻截图集成到工具箱中，只保留一个应用」。集成评估确认
> 轻截图设计文档 §12 早已按「可插拔引擎」预留整合路线，本次按其 A 形态清单执行。
> 决策与踩坑记录见 `docs/decisions/2026-08-24-轻截图并入工具箱集成决策.md`。

### 本次交付了什么（用户视角）

1. **单应用常驻**：菜单栏只有「工具箱」一个图标；区域/全屏/上次区域/贴图四热键（⌥A/⌥F/⌥D/⌥T）由工具箱接管；
2. **入口三合一**：右键菜单新增三个截图项；Popover 新增「截图」标签页（开关+快捷入口+生效热键表）；原设置窗（热键自定义/历史条数）从「更多设置…」打开；
3. **数据零迁移**：历史库 `~/Library/Application Support/FeatherSnap/history`、设置键 `fs.*`、输出目录 `~/Pictures/轻截图` 原位续用，旧记录全部可见；
4. **权限零新增**：截图仅需屏幕录制权限，工具箱已持有且签名证书一致（Toolbox Developer），无需重新授权。

### 技术要点

- 四个 Kit（CaptureKit/HotkeyKit/AnnotateKit/HistoryKit）+ 壳层 UI 共 24 文件迁入 `Toolbox/Screenshot/`，
  剥离跨模块 import 后并入单模块编译；build.sh 动态收集源码零改动即纳入；
- 入口收敛：不搬 main.swift / 轻截图 AppDelegate / 轻截图 MenuBarController；启动逻辑收拢为
  `ScreenshotModule`（组合根），随 `enableScreenshot` 开关启停，动作时点检查 `isPaused`（与其他模块一致）；
- SelfTest 67 用例移植为 `Tests/ScreenshotSelfTest/` 并接入 build.sh 构建门禁（失败即构建失败）；
- 独立版源码迁移前已留档（commit c1d3ac3），验证通过后删除 `轻截图/FeatherSnap`。

- 改动文件：`Toolbox/Screenshot/**`（新）、`Toolbox/UI/ScreenshotSettingsView.swift`（新）、
  `Tests/ScreenshotSelfTest/main.swift`（新）、`Toolbox/App/AppDelegate.swift`、`Toolbox/UI/MenuBarController.swift`、
  `Toolbox/UI/PopoverView.swift`、`Toolbox/Services/SettingsService.swift`、`Toolbox/Models/AppSettings.swift`、
  `build.sh`、`docs/INTERACTIONS.md` §7/§13。
- 验证：`./build.sh` 成功（小米兼容门禁 + SelfTest 门禁 67/67 全绿）；/Applications 安装版启动日志
  「截图模块已启动（4 个热键就绪）」；独立版进程已退出释放热键。热键实测与选区交互待李工验收。

---

## 2026-08-24 · 修复：剪切板部分内容不入库（剔除全部内容过滤规则，F1-R1）

> 需求来源：李工口头反馈「有时候复制的一些内容无法记录到剪切板」。踩坑决策记录见
> `docs/decisions/2026-08-24-剪切板禁止内容规则过滤.md`。

- **根因**：捕获路径存在三层内容规则过滤——①类型黑名单（ConcealedType 密码管理器打标/TransientType/AutoGeneratedType 命中即整条丢弃，主因）；②文本 >1MB 丢弃；③图片 >5MB 丢弃；另纯空白文本也被跳过。
- **修复**：李工明确「纯本地软件，任何内容都要记录」——删除 `ignoredTypeSet` 黑名单与 1MB/5MB 上限常量及对应丢弃分支；纯空白文本照常入库（仅完全空字符串不入库）；文本按原文原样入库（NFC 归一化保留）。
- **刻意保留**：防自捕获内部标记（防回环，非内容过滤）、content_hash 去重合并置顶、promised 类型不读取（防挂起安全措施）。
- **验证**：`./build.sh` 成功（含小米兼容门禁）；全库 grep 旧过滤常量零残留；改动仅 Clipboard 模块两文件，轮询与启停逻辑零改动，能耗基线不变。
- 改动文件：`Toolbox/Clipboard/ClipboardModels.swift`、`Toolbox/Clipboard/ClipboardMonitor.swift`、`docs/INTERACTIONS.md` §11.1/§11.4。

---

## 2026-08-22 · v2.0.1（08221819 构建）★重大版本：清理模式（键盘锁定）

> 主版本号 2.0.0 → 2.0.1 经李工批准（全新功能模块 + 新设置页 tab + 全局键盘拦截，李工 2026-08-22 明确「算是重大升级」）。
> 任务卡：产品优化清单.md F2。需求来源：擦拭键盘/屏幕时防止误触。

### 本次升级实现了什么（用户视角）

1. **一键锁定键盘**：面板新增「清理模式」标签页或菜单栏右键菜单，开启即锁定**全键盘**（字母/数字/F 区/亮度/音量/媒体键全部失效），可放心擦拭屏幕与键盘；
2. **长按 ⌘L 三秒解锁**：屏幕中上方 HUD 进度环实时显示解锁进度，转满一圈即恢复；期间碰到任何其他键立即作废进度、须重按 ⌘L 重新计满（严格防误解锁）；
3. **触控板与鼠标完全不受影响**：擦拭过程中仍可正常移动指针与滚动；
4. **面板自动收起**：从工具箱面板开启锁定后面板即刻收起，屏幕提示交由 HUD 呈现，画面干净（李工反馈项）；
5. **安全输入防护**：光标位于密码框等安全输入区域时拒绝开启并提示；锁定期间被占用时 HUD 显示琥珀色警告，解除后自动恢复；
6. **多重保险不卡死**：锁定态仅存内存，退出/崩溃/强杀进程键盘必然恢复；重启后必为未锁定态；菜单栏图标锁定时变强调色，右键菜单随时可鼠标强制解锁；
7. **能耗承诺**：未锁定时该模块零注册零开销（统一事件 tap 中无此 handler）；锁定期间除 2 秒一次的安全输入复检外无任何轮询。

### 实现要点（技术视角）

- **拦截引擎** `CleaningModeController`：实现 `EventHandler` 注册到统一 CGEvent Tap（`EventTapManager`），
  消费 keyDown/keyUp/flagsChanged 全部键盘事件；新增 `eventPriority` 优先级机制（协议默认值 0，
  清理模式 = 100），保证锁定期间最先消费——MC ⌘Q/⌘W、EdgeDock ⌃⌥ 锁定、剪贴板 ⌥V 热键在锁定期间自然失效；
- **解锁状态机**：⌘ 按住态由 flagsChanged 维护、L 键按住态由 keyDown/keyUp 维护，
  两键同时按住且无其他修饰键（Shift/Control/Option/Fn/CapsLock 均不合格）时启动
  `DispatchWorkItem` 3 秒倒计时（可取消）；autorepeat 连发过滤；兼容「先 L 后 ⌘」「先 ⌘ 后 L」两种顺序；
- **HUD 覆盖层** `CleaningModeOverlayWindow`：无边框透明 NSWindow（level 35、ignoresMouseEvents 不抢焦点、
  canJoinAllSpaces 跨空间常驻）+ SwiftUI 进度环（Date 差值驱动，Timer 仅按住期间存活，30fps）；
- **安全输入检测**：Carbon `IsSecureEventInputEnabled()`，开启前预检 + 锁定中每 2s 复检（日志仅在状态翻转时记录）；
- **运行时状态**：`isCleaningModeActive` 刻意不持久化——锁定必须随进程消失，杜绝「重启后键盘仍被锁」。

### 开发过程中修复的问题

| 问题 | 根因 | 修复 |
|---|---|---|
| 长按 ⌘L 期间蹭到 Shift 再松开，计时会自动重启而非作废 | flagsChanged 失格分支只清了 ⌘ 态未作废 L 态 | 失格分支同步 `lDown = false`，与其他按键同规则须重按 |
| 面板开启锁定后仍展开遮挡视线 | 初版无收起逻辑 | 锁定生效即 `performClose` 收起面板（李工反馈） |

### 质量验证

- ./build.sh 成功（48 源文件，含小米兼容门禁测试 EDGE_DOCK_COMPAT_OK）；新代码零编译警告；
  无新增 Info.plist 权限键/私有 API/as!/try!/fatalError；
- 李工实机验证结论：「测试完美了」——全键盘拦截、⌘L 三秒解锁、误触作废重计、面板自动收起均通过；
- 回归基线：docs/INTERACTIONS.md 新增第 12 节（含常量表与回归清单 17–20 条）。

---

## 2026-08-22 · v2.0.0（08221308 构建）★重大版本：剪切板历史功能

> 主版本号 1.1.6 → 2.0.0 经李工批准（全新模块 + 新设置页 tab + 全局热键 + 持久化存储，体量达到新大版本标准）。
> 本节为发布总览；当日开发过程明细见下方 v1.1.6 小节。

### 本次升级实现了什么（用户视角）

1. **剪切板历史**：复制任何文本、图片、链接自动记录，重启应用不丢失；
2. **⌥V 一键呼出**面板（快捷键可自定义改键），面板出现在鼠标附近、不抢当前应用焦点；
3. **分类筛选**：全部/文本/图片/链接；条目显示内容预览/图片缩略图/相对时间/来源应用；
4. **点击即粘贴**（Deck 式）：写回剪贴板并自动模拟 ⌘V 粘贴到当前应用，面板随即关闭；↑↓↩Esc 键盘全程可操作；
5. **历史管理**：定时清理档位（不清理/1 天/7 天/30 天）、条数上限（100/200/500）、「立即清空」按钮；
6. **存储位置自定义**：设置页显示当前存储路径，可换目录，数据（含图片）自动迁移；
7. **能耗承诺**：开启时闲置 CPU 占用趋近于零；关闭开关后运行时开销完全归零（零定时器/零监听/零热键注册，日志留痕「能耗归零」）。

### 实现要点（技术视角）

- **捕获引擎** `ClipboardMonitor`：全模块唯一 Timer 轮询 `NSPasteboard.changeCount`（macOS 公开 API 无剪贴板变更回调，
  25 个开源项目调研结论）；动态间隔 面板开 0.3s / 常态 0.5s / 闲置 10 分钟后 2s；tolerance=间隔×0.5 合并唤醒；
  轮询回调 O(1)；清理搭轮询节拍车（无独立定时器）；合盖停表唤醒重基线。
- **持久化** `ClipboardStore`：SQLite WAL + synchronous=NORMAL + busy_timeout=3s；content_hash UNIQUE 去重合并置顶；
  图片按内容哈希分片落盘（`Images/<哈希前2位>/<哈希>.png`）；目录迁移支持幂等 open + 数据搬运 + 库内绝对路径改写。
- **隐私与安全**：忽略密码管理器打标（org.nspasteboard.ConcealedType）/瞬态/自动生成类型；绝不读取 promised 文件名类型（读取即永久挂起）；
  写板打内部标记防自捕获循环；单条上限 文本 1MB / 图片 5MB；中文入库前 Unicode NFC 归一化。
- **面板** `ClipboardPanelController/View`：nonactivating NSPanel 不抢焦点；行身份用 contentHash（数据库唯一约束），
  键盘选中按哈希定位——从根上杜绝下标位移类渲染伪影；键盘监听仅面板可见期间存在。
- **热键** Carbon `RegisterEventHotKey` 系统级注册（空闲零开销）；快捷键录制态才挂本地事件监视器。
- **粘贴** `ClipboardPasteService`：写板带内部标记 → 辅助功能权限守卫 → CGEvent 模拟 ⌘V 投递前台应用。
- **设置页** 新增「剪切板」tab：开关 / 快捷键录制 / 定时清理 / 条数上限 / 立即清空 / 存储位置。
- **组合根** `ClipboardCoordinator`：功能开关统一启停（关闭 = Timer invalidate + 热键注销 + 面板释放 + 数据库关闭，零残留）；
  存储迁移编排（暂停→关库→搬运→重开→路径改写→恢复，失败自动回滚原位置）。

### 开发过程中修复的问题

| 问题 | 根因 | 修复 |
|---|---|---|
| 面板条目重复显示 | 行视图用下标当身份，置顶位移触发 LazyVStack 整批重建 | 行身份改 contentHash |
| 同形中文重复入库 | NFD/NFC 字节形式不同但视觉相同 | 入库前 NFC 归一化 |
| 图片去重失效 | 去重检查写在异步闭包内形同虚设 + lastHash 跨线程竞争 | 重构回主队列裁决 + 8×8 视觉指纹 |
| 关开开关后捕获静默丢失 | stop() 关库后 start() 不重开 | open 改幂等，start 时重开 |
| 停用后面板内存残留 | 面板对象留存至退出 | stop 时连窗口与视图树一并释放 |

### 质量验证

- ./build.sh 成功（45 源文件，含小米兼容门禁测试）；无新增 Info.plist 权限键/私有 API/as!/try!/fatalError；
- 实机冒烟：三类内容分类捕获正确、同内容去重合并、31 天前记录被自动清理、重启后历史保留、数据库落位正确；
- 迁移逻辑独立测试工具 8 项断言全过（建库→迁移→图片路径改写且文件存在→旧位置清空→迁移后写入）；
- 红线自查：R1 能耗豁免经李工批准且豁免条件全部落实；其余红线无违反。

---

## 2026-08-21 · v1.1.6（08212158 及此前今日构建）

### 产品评测
- 完成三视角产品评测：开发者 6.0 / PM 5.5(产品)·8.5(个人工具) / 用户 5.5，报告存于根目录四份 MD 文档。

### 规范与基建
- **宪法增补**：智能体开发规范（任务流、全局红线 R1-R8、DoD、编码规范）；提交政策修订为「任务完成即 commit」。
- **交互基线冻结**：新增 `docs/INTERACTIONS.md`——9 条交互链路、15 个关键常量、12 条人工回归清单。此后任何交互类改动必须对照回归。
- **版本号硬性规则落地**：build.sh 每次打包自动盖章 `CFBundleVersion = 月日时分(mmddhhmm)`；主版本号 1.1.6 未经李工明确允许禁止修改，脚本层面不存在修改路径。

### P0 止损清单（8 项全部完成）
| 编号 | 内容 | Commit |
|---|---|---|
| P0-0 | 交互基线规格文档化 | f843032 |
| P0-1 | 提交 274 行未提交功能 + 文档入库 + 清理僵尸 worktree | f3ebb7e / 483418b |
| P0-2 | 清理音频模块残留（Info.plist 权限描述 + Entitlements audio-input） | f5df9bb |
| P0-3 | 版本号兜底单一来源（消除硬编码 "1.1.4"） | 6d71c28 |
| P0-4 | 文档诚实化（README 特性/权限口径统一、LSMinimumSystemVersion 对齐 14.2） | 27913f9 |
| P0-5 | build.sh 加固：find 动态源收集、pkill 精确路径、codesign 错误可见、TOOLBOX_DEBUG=1 开关 | 319dd96 |
| P0-6 | 能耗优化：无吸附会话时鼠标抬起跳过 Dock AX IPC 查询 | c262573 |
| P0-7 | 修复重启恢复藏错窗口：按持久化 windowID 经 `_AXUIElementGetWindow` 精确匹配 AX 窗口，匹配不到放弃恢复并清理陈旧条目，绝不隐藏无关窗口 | ac104c1 |
| P0-8 | 原生窗口整理接管可逆化：`manageNativeTiling` 设置（默认 true 行为不变）+ Popover「系统整合」开关；关闭时启动不改写、退出/SIGTERM 自动还原两项系统设置并清标记；开关切换即时生效 | 0bd2279 |

### Bug 修复
- **小米互联解除吸附卡死主线程 7.5 秒**（d0e257d → 003b88e，三轮迭代）：
  - restore 路径补进兼容红线：单次 jump 写最终坐标，禁止尺寸写入/屏幕外动画起点/60fps 滑入；
  - line-click 跳过「先隐藏再恢复」的冗余 AX 写入；
  - AX 写入移至后台队列，主线程永不等待慢响应的镜像 App；
  - 门禁测试新增 restoreMotion 断言（3 条），宪法红线同步扩展。
  - **实测数据**：主线程占用 7,500ms → **4~12ms**；后台坐标写入稳定 72~87ms。
- **文件日志静默失效自愈**（569278e）：清理工具删除日志目录后所有 `try?` 写入静默丢失，现写入前自动重建目录。

### 踩坑记录
详见 `docs/decisions/2026-08-21-小米互联解除吸附卡死.md` 及下表速查：

| # | 坑 | 一句话教训 |
|---|---|---|
| 1 | 镜像窗口 restore 未纳入兼容策略，60fps 滑入触发可见区保护争抢 | 兼容策略必须覆盖窗口操作全生命周期；新路径先数 AX 写入次数 |
| 2 | 目标 App 主线程拥塞时单次 AX 调用也会阻塞秒级 | 对第三方 App 的 AX 调用一律后台队列，主线程永不等待 |
| 3 | 清理工具删除日志目录 → 所有 try? 静默失败 | 诊断基础设施必须有自愈能力 |
| 4 | bash 里 `$VAR（中文` 把全角字符解析进变量名报 unbound variable | shell 变量引用一律写 `${VAR}` |
| 5 | build.sh 手工源文件清单静默漏编文件（EdgeDockPeekOverlay 被漏半年） | 改为 find 动态收集 |
| 6 | Info.plist 残留已删模块的麦克风权限声明 | 删功能必须连配置一起删干净 |

---

## 2026-08-22 · v1.1.6（08221030 构建）

### 新功能
- **剪切板历史功能（F1）**：李工 2026-08-21 立项（口头需求转任务卡，四项决策已确认：自动粘贴/持久化/清理档位关闭-1天-7天-30天/默认⌥V 可改键）。
  - 捕获：唯一 Timer 轮询 changeCount，动态间隔 0.3/0.5/2.0s + tolerance 合并唤醒 + 睡眠停表 + 敏感类型过滤 + 防自捕获标记（红线 1 豁免已获李工批准，豁免条件全部落实）；
  - 存储：SQLite WAL（~/Library/Application Support/Toolbox/Clipboard/），图片内容寻址落盘，hash 去重合并；
  - 面板：nonactivating NSPanel 不抢焦点，分类筛选 全部/文本/图片/链接，↑↓↩Esc 键盘导航，点击条目自动粘贴（Deck 式）；
  - 设置页：工具箱面板新增「剪切板」tab（开关/快捷键录制/定时清理/条数上限/立即清空）；
  - 能耗自评：空闲期仅 changeCount 整型比较（≤0.5s 间隔、闲置降 2s、tolerance 合并），无任何其他定时器/常驻监听；功能关闭全组件 invalidate 归零。技术依据见 `开源剪贴板项目调研/技术方案与能耗评估报告.md`。
- **修复：剪切板列表条目重复显示**（用户实测反馈，08221400 构建）：
  - 面板渲染根因：行视图用「下标」当身份（`.id(index)`），新条目置顶使全体下标位移，LazyVStack 整批重建行视图产生每条显示两遍的伪影；改为 contentHash 稳定身份（数据库 UNIQUE 保证唯一）；
  - 数据层加固：文本入库前 Unicode NFC 归一化（同形异字节的 NFD/NFC 中文不再重复入库）；图片去重检查重构回主队列（原异步写法形同虚设且有 lastHash 跨线程竞争）；新增 8×8 视觉指纹拦截 TIFF→PNG 双写的同图重复；
  - 连带修复：功能关闭再开启后数据库不重开导致后续捕获静默丢失（open 改幂等，start 时重开）；
  - 验证：构建成功；复制两条不同内容均正确入库且仅一行一条。
  - 关闭零残留补强：停用时除 Timer invalidate/热键注销/数据库关闭外，连同已创建的面板窗口与 SwiftUI 视图树一并释放（此前面板对象会留存在内存直至退出）。
- **剪切板设置页新增「存储位置」卡片**（08221330 构建）：显示当前存储路径（等宽字体+悬停看完整路径），「选择…」经 NSOpenPanel 换目录并自动迁移现有数据（历史库+图片文件+库内绝对路径记录改写），「恢复默认」一键回迁；迁移期间捕获暂停，失败自动回滚原位置并恢复运行。迁移逻辑已用独立测试工具全流程验证（建库→迁移→路径改写→旧位置清空→迁移后写入，8 项断言全过）。


  - **验证**：./build.sh 成功（含小米兼容门禁）；实机冒烟通过——文本/链接/图片捕获分类正确、去重合并生效、31 天前记录被自动清理、数据库持久化正常；热键与面板 UI 待李工真机确认。
