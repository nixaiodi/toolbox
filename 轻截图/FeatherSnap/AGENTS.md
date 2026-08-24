# FeatherSnap（轻截图）开发约定

> 设计文档：`../docs/轻截图-产品设计文档.md`（本文件只记执行层纪律与决策）

## 架构铁律（Code Review 一票否决，出处见设计文档 §3.3）

1. 空闲期禁止任何重复 Timer；所有周期 Timer 必须声明归属会话并在结束时 invalidate，且设置 tolerance。
2. Kit 包禁止 `import` App 壳、禁止全局单例持有状态；系统能力一律构造注入。
3. 单文件 ≤800 行、单类型 ≤400 行，超限必须拆分。
4. 出现 deprecated 编译警告当日修复；新增代码路径禁用 deprecated API（隔离的兼容层除外，须注释说明）。
5. 跨线程图像操作必须加 os_signpost（对照能耗验收指标）。
6. 依赖白名单：当前为空（GRDB 计划 M2 引入）。

## 当前工程形态（ADR-001：无 Xcode 工作流）

- 环境：macOS 26 + Command Line Tools（无 Xcode.app、无 Homebrew）
- 方式：SPM 多 target（CaptureKit / HotkeyKit / FeatherSnapApp）+ `scripts/build.sh` 组装 .app + ad-hoc codesign
- 迁移预留：`project.yml`（XcodeGen）待 Xcode 就绪后启用；target 划分与未来 Package 拆分一一对应
- 签名：固定证书（探测顺序 FeatherSnap Developer > Toolbox Developer > ad-hoc 回退），
  TCC 授权随签名身份持久，重建无需重新授权屏幕录制权限

## 决策日志（简版 ADR）

- 2026-08-22 采用「冻结帧双通道」：CG 快速通道抢时间 → SCK 主通道兜底（设计文档 §4.2）
- 2026-08-22 M0 不引入任何第三方依赖
- 2026-08-23 【坐标语义·最终版】AppKit 非翻转视图原点在**左下、y 向上**——此前
  "视图 y 向下"的错误假设引发两次镜像 bug：① M0 预览（NSImage srcRect 语义差异）
  ② M1 标注整体垂直镜像（normalized 漏做 1-y，2026-08-23 17 时修复）。
  规定：**任何从 NSView 取坐标进入图像/归一化管线前，必须显式声明并执行
  "y 向上 → y 向下"翻转**；禁止凭注释假设坐标系。渲染器方向回归由 SelfTest
  像素级用例守护（顶部放置/合成对齐/箭头朝向三项）。
- 2026-08-23 【并发】NSScreen 非 Sendable：跨任务只传 ScreenTarget 值快照（CaptureKit）。
- 2026-08-23 【签名】改用固定证书签名（Toolbox Developer，脚本自动探测
  FeatherSnap Developer > Toolbox Developer > ad-hoc 回退）：TCC 按签名身份识别应用，
  重建后屏幕录制授权持久，不再需要每次重新授权。ad-hoc 仅作无证书时的临时回退。
- 2026-08-23 【M1 架构】工具栏/文字编辑器 = 覆盖层 key 面板的子窗口（addChildWindow，
  canBecomeKey=false），键盘焦点始终留在覆盖层实现全键盘操作；标注预览与导出
  共用 AnnotateKit.AnnotationRenderer（手工 y 翻转换算、零 CTM 技巧），杜绝坐标漂移；
  数字标注 undo/redo 恢复原序号（领取制，不重排）。
- 2026-08-23 【M1 修复】① 预览升级为"直接调用导出 composite 函数渲染整张选区图"，
  位级一致，独立叠加层方案废弃；② 马赛克底图必须在选区确认后异步生成并注入视图
  （漏注入=笔刷无效果）；③ 无边框文字编辑面板 makeKey 后必须显式
  makeFirstResponder(textField)，否则键盘事件仍被覆盖层吞掉；④ 热键注册失败禁止只写
  NSLog——必须自适应回退修饰键并在菜单栏/HUD 呈现实效组合；⑤ 渲染方向回归由
  SelfTest 像素级用例守护（顶部放置/合成对齐/箭头朝向三项）。
- 2026-08-23 【橡皮擦·真部分擦除】核心算法抽为 AnnotateKit.EraserMath 纯函数
  （折线密集采样→轨迹线段距离切割→保留段重建），SelfTest 7 用例守护。
  教训①：笔刷半径必须相对选区宽度归一且不宜过大，否则小选区"轻擦=全删"；
  教训②：release 构建曾被 SelfTest 目标阻塞而静默失败，build.sh 打包了旧
  二进制——交付前必须校验 .app 内可执行文件 mtime/符号与源码一致。
- 2026-08-23 【M3 验收修正】① 窗口命中必须按 CG 返回的前→后 z 序取
  "光标上方最顶层"，禁止按面积排序（被完全遮挡的隐藏窗口会抢高亮）；
  悬停视觉=该区域从暗幕提亮（用户定义的"聚焦"），不要彩色边框与标签。
  ② 会话期键盘/悬停事件不得依赖覆盖层是否为 key 窗口：SessionCoordinator
  安装会话级本地监视器（Esc 路由）+ 全局鼠标监视器（悬停），teardown 移除。
  ③ PinPanel 等 key-capable 悬浮窗必须 canBecomeKey=false，否则残留贴图会
  吞掉截图会话的 Esc 与 mouseMoved（本轮两 bug 同根因）。
- 2026-08-23 【M3】窗口识别：CGWindowList 每会话扫描一次并注入视图（悬停高亮+
  单击整窗），坐标在 CaptureKit.WindowScanner 统一换算为 AppKit 底部原点；
  热键自定义走 HotkeyStore(UserDefaults fs.hotkeys.v1)，注册链=覆盖→默认→回退修饰键。
  i18n/Sparkle/公证按用户要求跳过（纯中文本地使用）。
- 2026-08-23 【M2·ADR-004】历史记录采用零依赖文件方案（PNG + index.json 原子写），
  GRDB 推迟至出现真正的关系查询需求再引入；清理为启动时一次性事件驱动，无定时器。
  新增 HistoryKit target（可被 SelfTest 直测）；贴图 Pin 为静态悬浮窗，
  滚轮缩放以光标为锚点，双击/Esc/右键关闭——全程零轮询。
- 2026-08-23 【坐标语义·第三次修正】标注位移真正根因：normalized 按**整屏**归一化，
  而渲染画布是**选区裁剪图**——两套参照系混用。规定：标注 points 一律相对选区
  归一化（SelectionView.normalized 在 annotating 阶段以 confirmedRect 为基准）。
  方向真值验证必须用 NSBitmapImageRep.colorAt（(0,0)=图像左上，AppKit 文档定义），
  禁止用"另一个位图上下文"自证（会与被测对象共享同一语义盲区）。
  工具栏图标一律使用系统中文字符或长青 SF Symbol，生僻 Unicode 字符
  （⮌⮎▒❶等）在部分材质上渲染为方框，禁止作为唯一标识。
- 2026-08-24 【坐标语义·第四次修正】外接显示器选区错乱根因：WindowScanner 的
  CG→AppKit 换算误用 max(各屏 maxY) 作垂直基准。两套全局坐标系分别锚定**主屏**
  左上角（CG，y 向下）与主屏左下角（AppKit，y 向上），平移量恒等于**主屏高度**，
  与外接屏数量/摆放无关。单屏时 max(maxY) 恰好等于主屏高，M0–M3 测试全绿属侥幸；
  外接屏顶边一旦高于主屏顶边（实测布局 +410pt），悬停高亮/单击整窗整体偏移。
  规定：跨坐标系换算的基准必须取「坐标系锚点所属的那块屏」的尺寸，
  禁止用多屏并集聚合作基准；SelfTest 已加"外接屏高于主屏"回归用例守护。
- 2026-08-24 【构建·防呆】菜单栏应用常驻后台：重建只替换磁盘文件，
  运行中的旧进程仍持有旧代码（实测：坐标修复落盘后，用户验证的仍是前一天
  启动的实例，导致误判"修复无效"多一轮往返）。规定：① build.sh 末尾检测
  FeatherSnap 运行中实例并自动 kill+重启；② 验证任何行为修复前，先核对
  进程启动时间晚于本次构建时间（ps -o lstart），否则结论无效。
- 2026-08-24 【橡皮擦·像素语义重构】用户裁定：标注层=一张画布，擦除=按像素抠洞；
  禁止任何"向量拆分/整体删除"语义（旧 EraserMath 导致箭头越擦越碎、框选整条消失，
  已删除）。实现：视觉标注（含马赛克）先绘入透明叠加层 → 擦除笔画以
  destinationOut 抠洞 → 整层盖回底图；无擦除笔画时保持旧单通道直绘路径
  （位级行为不变，既有渲染基准用例不迁移）。要点：① 擦除笔画是普通命令
  （Annotation(.eraser)+eraserRect），撤销一次=恢复一整笔；② 光标指示环属 UI
  反馈，画在 SelectionView 视图层，禁止进入渲染管线；③ 预览/导出仍共用
  composite，所见即所得；④ SelfTest 用 NSBitmapImageRep 绝对真值断言
  "洞内=原图逐位一致、洞外=纯标注输出逐位一致"，不依赖像素化内部灰度假设。
- 2026-08-24 【橡皮擦·时序语义 + 标注编辑】① 渲染改时序栈：视觉标注与抠洞按数组
  顺序交错执行，橡皮擦只影响它之前的内容——擦除后再标注不受影响（此前"统一最后
  抠洞"把新画的标注也抠掉，属架构级错误）。② 标注元素可二次调整（SelectionEditor
  扩展，≤800 行拆分）：点选最上层元素→选中+起手拖动；矩形族 8 把手（4角+4边中）、
  箭头双端点圆柄；文字/数字视图空间近似命中；画笔马赛克/画笔橡皮不可选（涂抹优先）。
  撤销纪律=「静默拖拽 + 收笔落栈」：drag 全程 mutateItem 不进栈，mouseUp 先静默还原
  快照再 perform ReplaceAnnotationCommand。③ ReplaceAnnotationCommand 必须在 init
  强制 new 继承 old 的 id：apply 后数组持有 new，revert 按 id 定位，id 不一致撤销
  失效（SelfTest 抓获）。④ 框选橡皮拖拽反馈标准：蒙层预填+黑白双描边虚线+四角把手
  +尺寸标签——纯白细虚线在浅背景不可见，且空白区域无实时洞效果时会零反馈。
- 2026-08-24 【橡皮擦·不可选中】用户裁定「擦除即事实」：橡皮擦笔画（含框选模式）
  落笔后不参与点选/二次调整——其他工具可能移来移去，擦除不会。isSelectable 对
  .eraser 恒 false，hitTest 无对应分支。附带收益：隐形擦除区域不再拦截后续点击。
  擦错了走撤销（一笔一命令），不做几何微调。
- 2026-08-24 【默认项】马赛克/橡皮擦子模式默认=方框（用户偏好）；切换到其他工具时
  马赛克子模式回归默认值。注意 SessionCoordinator.selectTool 里有一处切换工具时的
  子模式重置——改默认值必须同步这里，否则新默认被覆盖回旧值。
- 2026-08-24 【交互简化 + 贴图增强】① 文字行内输入框去黑底（drawsBackground=false）：
  打字中滚轮调字号时黑框不变会违和；框体高度随新字体自适应、顶边锚定。② 工具栏
  粗细三点（S/M/L）移除——滚轮已无级调节，重复控件只增噪音；toolbarSize 宽度同步
  收窄（618→513），Handlers.selectWidth 一并删除。③ 新增 HotkeyAction.pin（默认 ⌥T，
  设置页可自定义如 ⌘T；默认值刻意避开裸 ⌘+字母——全局热键会劫持系统级 ⌘T 新标签）；
  入口 SessionCoordinator.pinActiveSelection() 必须幂等：无活动会话时仅 HUD 提示。
  设置页热键列表按 allCases 枚举，新增动作自动出现。④ 贴图四角拖拽等比缩放：
  对角锚定、16pt 热区、黑白双描 L 形角标 + 十字光标；mouseDown 吞掉角落事件避免与
  isMovableByWindowBackground 拖动/双击关闭冲突。⑤ 教训：字符串插值误写 `\\(` 会
  静默显示字面反斜杠（设置页 HUD 存在此笔误，本轮修复）。
- 2026-08-24 【UI·光谱主题】工具栏按用户选定的 HTML 评审方案F 改造（评审稿在
  ../UI方案/，六方案同场景可交互对比）：hudWindow 材质上叠暗色调层，顶部 2pt
  蓝→青→紫品牌光带（CAGradientLayer 静态层）；工具选中态=NSGradient 药丸
  （GradientPillButton 自绘背景）。⚠ 关键教训：按钮背景不能用 sublayer 实现——CALayer
  渲染序为 backgroundColor→contents→sublayers，sublayer 会盖住图标；选中色点渐变环=
  外圆−内圆偶奇填充 CAShapeLayer 作蒙版。根层 masksToBounds=false 承载外部蓝色辉光，
  圆角裁剪下沉到 glass 子视图；高度 50→54。悬停反馈用 NSTrackingArea(.inVisibleRect)
  （布局前 bounds 为零，禁止裸 rect 跟踪区），取消键悬停红色警示。装饰全部静态，
  零动画循环（铁律①）。
- 2026-08-24 【交互·快捷导出】标注阶段双击选区外暗幕=保存文件（SelectionView 新回调
  onRequestSaveFile → exportActive(.file)）。判定依赖系统 clickCount，不自建计时器；
  单击语义不变（无操作），文字编辑器打开时首次点击仍只提交编辑不触发保存。
- 2026-08-24 【交互·⌘W 关贴图】贴图窗保持 canBecomeKey=false 不动摇（ADR 红线），
  ⌘W 由 PinController 在「存在贴图期间」挂本地 keyDown 监视器实现：光标下贴图优先、
  否则最新一贴；点击贴图时 NSApp.activate(ignoringOtherApps:) 保证监视器可达
  （nonactivatingPanel 点击不激活 App，⌘W 需 App 处于接收状态）；末贴图关闭即拆监视器，
  纯事件推送零轮询。统一关闭出口 PinPanel.requestClose()（双击/⌘W/右键共用），
  保证 controller 登记同步移除。
- 2026-08-24 【修复·三连】① 全屏选区工具栏消失：snapTo 翻转到上方后未钳制屏幕上缘，
  全屏时飞出屏外。改三级策略：下缘→翻转上方（校验放得下）→选区内侧底部兜底
  （对齐 Flameshot/CleanShot 贴边行为）。② 双击语义冲突：双击保存最初只认「选区外暗幕」，
  用户在选区内双击落入绘制路径，微抖动超阈值画出小箭头。改为参考微信/QQ「双击完成」：
  标注阶段双击任意空白=保存；空白判定用新增只读 hitSelectableItem（命中可选元素或
  已选项把手即非空白，让位编辑）；text/counter 单击即主操作，排除在双击保存外。
  ⚠ 教训：NSButton(target:action:) 构造的按钮 tag 默认为 0——色点漏设 b.tag=i 导致
  六个色点全部上报索引 0，「颜色无法切换」。凡靠 tag 路由的 action，构造后立刻设 tag。
  ③ 渐变选中环按用户裁定移除（与整体不和谐），色点选中态回归白色描边加粗。
- 2026-08-24 【体验·马赛克灰罩】pixelated() 在像素化输出上叠两拍中性罩（暗 0.14 →
  白 0.07）：暗部微升、亮部微降、中间调几乎不动——打码区域呈「雾面」与周边一眼可辨
  （用户反馈）。改底图而非 composite 绘制路径：预览/导出/贴图三条管线自动一致，
  SelfTest 马赛克断言全部为「同源对比」或「洞内=原图」，对罩层天然免疫（实测 59/59）。
- 2026-08-24 【UI·色点双环指示】用户反馈色点切换不明显（白点+白圈融合）。方案：
  选中态=悬浮双环（内圈黑 55% 分隔环 d27/1.4pt + 外圈白环 d30/1.8pt），任意色
  （含纯白）均可辨；几何外扩 5pt < 相邻间距半径，不互压。CAShapeLayer 惰性构建，
  layout() 补建首轮 refresh 时 bounds 未就绪的指示；悬停退出按 lastIndex 还原描边。
- 2026-08-24 【交互·选区二次调整】确认选区后拖拽边框/角点（8 把手，角容差 10pt、
  边 5pt，角优先）可扩大/缩小截取范围。核心语义：标注钉在冻结帧像素上——归一化
  坐标按新旧矩形绝对重映射（每帧从「原始矩形+快照」推导，零累积漂移）；收笔走
  「还原快照 → perform ReplaceAllItemsCommand」（新 Kit 命令，按下标继承 id，
  撤销完整往返）；马赛克底图异步重建；工具栏经 onSelectionRectChanged 实时重新
  snapTo（三级吸附自动适配）。Esc 优先级最高先退调整手势。最小尺寸 24pt、
  不允许翻转、钳制屏幕内。光标反馈 cursorUpdate + .inVisibleRect 跟踪区，
  对角方向 macOS 无公共对角光标，以十字替代。
- 2026-08-24 【逻辑·数字回收复用】用户裁定：删除 3 后再标注应补 3、继续则 6。
  Kit 新增 CanvasState.nextGapCounter（未占用最小正整数），视图放置时改用它；
  nextCounter 领取制机制保留未动（既有项永不改号，undo/redo 原号恢复语义不变——
  序号存于标注对象本身）。SelfTest 补两组用例：回收补号序列、批量替换撤销往返。
  ⚠ 教训：写像素级测试前先手算期望值——本轮 3 个失败全是测试期望算错（补号后
  总数、重映射 y=0.35 非 0.25），实现无错。
- 2026-08-24 【交互·无工具态 + 选区整体移动】用户裁定交互模型升级：① 默认不选
  任何工具——无工具态下选区内空白按住左键即整体移动选区（selMove 手势，与
  resize 共用「绝对重映射+ReplaceAllItemsCommand 收笔」管线，几何无变化时静默
  清理不污染撤销栈）；命中元素仍让位给选中编辑。② 再次点击同一工具=取消选择
  （applyToolSelection 状态机，视图侧统一维护，数字键同语义）；马赛克/橡皮为
  三段式：首点选中方框默认→再点切换画笔/方框→三点取消。③ 工具栏 refresh(tool:)
  改收 Optional，无工具态全部药丸熄灭。④ 双击保存判定先于移动起手，防止第二次
  按下被手势吞掉。⑤ 光标可供性：无工具态悬停空白=张开手掌、拖动中=握拳。
  ⚠ 结构纪律：SelectionView 拆出 SelectionGeometry.swift（几何手势）+
  SelectionTools.swift（状态机/撤销动作），主文件回到 ≤800 行铁律内。
- 2026-08-24 【修复·⌘Z 失效】根因判定为响应者漂移（文字编辑器提交/元素拖拽后
  焦点未回覆盖层）：annotating 阶段每次 mouseDown 先 makeFirstResponder(self)
  加固；undo/redo 增加 HUD 反馈（"已撤销 ⌘Z"/"没有可撤销的操作"），操作结果
  可感知，避免"按了没反应"的误报循环。
- 2026-08-24 【交互·无工具态纯移动 + 工具栏松手吸附】用户反馈两问题定位：
  ①「标注跟着动」真凶=无工具态下按在标注元素附近被 beginItemEditing 抢先进入
  元素拖拽。裁定后语义：无工具态下按住任意位置（含元素上）一律整体移动选区，
  标注绝不跟手；标注自身的选中/拖动微调只在工具激活态可用（点工具→点选元素
  拖动）。selectionMoveMouseDown 与光标可供性均不再让位给元素命中。
  ②「工具栏乱跳」=上一轮实时跟随在拖动中每帧 snapTo，途经屏幕边缘即触发内侧
  兜底来回横跳。改为 onSelectionRectChanged 仅在收笔/取消时发一次（applyGeometry
  拖动帧不再通知），松手后一次性吸附到新区域下方。
- 2026-08-24 【UI·snapTo 诊断】策略保持三级（下方外→上方外→放不下才内侧底部），
  新增 [FSBAR] 单行日志记录每次吸附的分支/输入矩形（低频事件，不违反能耗纪律），
  用于在真机抓「非大选区意外进内侧」的现场数据——静态推演未复现该路径，
  若再现可凭日志直接定位是坐标换算还是兜底条件问题。
- 2026-08-24 【交互·双击=复制到剪贴板】用户裁定：双击空白的高频去向是粘贴而非
  存档，onRequestSaveFile 改指 exportActive(.clipboard)（HUD「✓ 已复制到剪贴板」
  复用既有反馈）；保存文件仍走工具栏保存键。首次提示与 save 按钮 tooltip 文案
  同步改为「双击复制」。⚠ 教训：批量补丁的 assert 只验证了锚点存在、没验证替换
  发生（str.replace 对不匹配静默 no-op），导致首会话提示行此前一直未落盘——
  改补丁脚本必须断言 count==1 并回读验证。
- 2026-08-24 【存储·答疑记录】截图数据去向（HistoryStore，ADR-004）：
  ~/Library/Application Support/FeatherSnap/history/<UUID>.png + index.json；
  每次截图统一入库（保存/复制/贴图共用），「保存到 ~/Pictures/轻截图」为独立
  副本不受清理影响。清理=事件驱动：启动时 + 每次入库后 prune，只留最近
  fs.history.keep 条（默认 50，设置页可调），孤儿 PNG 一并删除；零定时器。
- 2026-08-24 【UI·吸附改两级】用户反馈「区域往下拖、工具栏往上跳」：旧三级策略
  的上翻分支（下方放不下→翻到上方）在区域拖近屏幕底部时触发，观感即「顺序反了」。
  按用户裁定改为两级：① 恒在选区下方外部；② 下方放不下 → 选区内侧底部，
  永不翻转到上方。全屏选区行为不变（原③兜底即现在的②）。[FSBAR] 日志分支
  同步精简为 below/inside。⚠ 自检教训：断言关键词撞上新注释里的否定式子串
  （"不再翻转到上方"包含"翻转到上方"），验证逻辑要用更精确的锚点。
- 2026-08-24 【坐标·第五次修正·工具栏镜像根因】用户实测「拖下它上、拖左它右、
  位置总不对」：SessionCoordinator 两处 视图→全局 换算误用 y-down 公式
  （`frame.maxY - rect.maxY`），而 confirmedRect 实为**非翻转视图的原始坐标
  （原点左下、y 向上）**——normalized() 的注释与 1-y 翻转早已写明这一点。
  垂直镜像完美解释此前全部悬案：①「不全屏工具栏也跑进区域内」（镜像点落入
  真实区域）②改三级/两级吸附策略均无效（策略没错，输入矩形是错的）③「拖下
  工具栏上」（镜像随动）。修复：新增 globalRect(fromViewRect:in:) 统一同向
  叠加换算（global = window.frame.origin + viewPoint），两处调用点收口，
  并断言文件内不再存在 maxY-翻转式。⚠ 教训：① rect 的空间标注注释与实际
  不符时，以 normalized() 等既有换算函数的文档为准回溯定界；②「策略调了
  三次都没好」应尽早怀疑输入数据而非继续调策略；③ 本轮 [FSBAR] 日志因统一
  日志系统查不到应用 NSLog 而失效，最终靠读源码+手算坐标定位——日志方案
  需换 stderr 重定向到文件才可靠（待办）。
