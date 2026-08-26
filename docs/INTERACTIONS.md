# 交互基线规格（INTERACTIONS.md）

> **文档性质**：本文件是工具箱 v1.1.6 全部用户交互链路的冻结基线，从源码逐条核实（2026-08-21）。
> **用途**：任何代码改动前对照本文档理解现状；改动后按第 10 节逐条回归。**智能体不得改变本文档描述的行为**（除非任务卡标注 ⚠️ 且用户批准）。
> **参数速查**：所有数值常量均标注源码位置，改动任何常量 = 交互变更，需用户批准。

---

## 1. EdgeDock 窗口吸附

**触发**：按住窗口标题栏拖动，鼠标进入屏幕最外侧（多显示器时仅最外侧）左/右边缘 60px 感应区（`approachDistance=60`，Coordinator:118；仅判定标题栏高度内 `titleBarHeight=60`，:121）。

**过程**：
1. 进入 60px 区：冰蓝色磁吸指示线出现并跟随鼠标（EdgeDockDragIndicator，发光呼吸动画）。
2. 贴近边缘 5px 内（`dockDistance=5`，:119）：指示线进入「就绪」状态（呼吸脉冲加强），松手即吸附。
3. 松手：窗口执行隐藏——先 deepHidden（移出屏幕 20000px，`deepHideOffset=20000`，:124），再 settle 至 visualHidden 位置；同时通过私有 API `CGSSetWindowAlpha` 设 alpha=0.01（:1003）。
4. 隐藏位置未收敛时按 [0.3s, 0.6s, 1.0s] 延迟重试最多 3 次（:1118）。
5. 屏幕边缘出现磨砂条：宽 8px、色 rgba(28,28,32,0.72)（EdgeDockView:250-251）。

**反馈**：吸附成功播放磁吸弹簧 + 边缘涟漪动画；指示线颜色按窗口分配（六色循环：蓝/青/橙/绿/琥珀/紫，EdgeDockView:17-24）。

**退出**：见第 2/3 节的解除方式。

**小米互联红线**：`com.xiaomi.hyperConnect` 窗口 peek 必须单次 jump、隐藏必须 directVisual、解除吸附必须单次 jump 到最终坐标（禁止尺寸写入与滑入动画）（`EdgeDockWindowCompatibility.swift`，构建门禁保护，任何改动不得绕过）。

---

## 2. EdgeDock 呼出与取回

**呼出**：点击屏幕边缘磨砂条 → 展开彩色线条列表（每吸附窗口一条色线，线高 44px 于 58px 行内，EdgeDockView:562-564）。

**peek 预览**：悬停某色线 → 对应窗口从边缘滑出预览；鼠标离开 0.18s 后滑回（`peekLeaveTimer`，EdgeDockSession:115）。小米互联窗口 peek 为单次 jump 无动画。

**取回**：单击色线 → 取消吸附，窗口动画恢复原位，会话删除。

**Dock 栏联动**：点击 Dock 栏中已吸附窗口所属应用的图标 → 自动呼出该窗口并进入锁定态（`handleDockApplicationClick`，Coordinator:407-479）。空闲（无吸附会话）时点击 Dock 图标不做 AX 查询（P0-6 优化后行为）。

**自动隐藏**：磨砂条 2.0s 无交互自动收起（`autoHideTimer`，Coordinator:1672）。

---

## 3. EdgeDock 锁定/解锁

**锁定**：按 **Control+Option**（按下沿触发，非按住）→ 切换当前目标会话锁定态。目标优先级：正在 peek 的会话 > 最近点击的锁定窗口所属会话（`handleFlagsChanged`，Coordinator:610-623）。

**锁定视觉**：磨砂条变灰条 + 锁图标（barH 44px 内居中，EdgeDockView:562-580）。

**解锁**（两种方式）：
1. 再按一次 Control+Option；
2. 锁定态下拖拽窗口，拖离边缘 100px 以上（`unlockDistance=100`，Coordinator:120）自动解锁。

**锁定含义**：锁定窗口不参与自动隐藏的收起逻辑，保持可见。

---

## 4. 窗口排列（顶部 Snap Layouts）

**触发**：按住窗口标题栏拖到屏幕顶部区域（`enableWindowArrangement` 开启时）。

**过程**：
1. 顶部菜单栏下方 15px 处浮现三段式横条：440×24px（WindowArrangementManager:383-387），左半屏/全屏/右半屏三段。
2. 悬停某段 → 该段延伸高亮（悬停延伸动画时长 0.6s，`hoverAnimDuration`，SnapLayoutsOverlayView:28）。
3. 松手于某段上 → 启动一次延迟校验：等 0.6s（`hoverDuration`，Manager:226）后重新读取鼠标位置，**仍停留在同一段**才执行分屏；期间鼠标离开该段则静默取消（Manager:229-243）。
4. 分屏执行：左半屏/右半屏/全屏三种布局（WindowArrangementExecutor:29-38）。

**排除规则**：Finder（com.apple.finder）、工具箱自身、Dock 进程的窗口被忽略（`ignoredBundleIDs`，Manager:27）。

**撤销**：分屏后 120 秒内可撤销恢复原 frame。

---

## 5. Mission Control 增强

**检测**：监听 Dock 私有 `AXExpose*` 通知（AXObserver，MissionControlDetector:59-68）；Observer 创建失败时降级 2.0s 轮询（:163）；Dock 重启自动重装 observer。激活判定需稳定 0.35s（`minimumActivationDelay=0.35`，:226）。

**悬停操作**：MC 激活期间，悬停窗口缩略图 → 出现 macOS 交通灯胶囊（HighlightView），可直接点击关闭/最小化/最大化。

**快捷键**：MC 激活期间按 ⌘Q / ⌘W → 关闭/退出悬停所指窗口（KeyboardInterceptor:140-158，keyCode 12/13 硬编码）。仅在 MC 内生效，有独立开关。

**互斥**：MC 激活时 EdgeDock 拖拽状态重置（`setMCActive`，Coordinator:229）。

---

## 6. 滚轮方向翻转

**触发**：设置开关 `翻转滚轮`（底部卡片）。

**行为**：CGEvent tap 拦截滚轮事件——仅翻转**非连续**滚动（`scrollWheelEventIsContinuous == 0`，即鼠标滚轮）；触控板（==1）精确放行不翻转（ScrollWheelFlipper:104-114）。同时翻转 integer delta 与 point delta，直接修改原始事件。

**可靠性**：tap 被系统禁用时自动重新安装（EventTapManager:191-204）。

---

## 7. 菜单栏

**左键**：弹出 340px 宽 Popover（毛玻璃深色）：
- 权限未齐 → 权限引导页（辅助功能+屏幕录制状态灯、跳转按钮、屏幕录制手动「+」指引、5s 自动检测）
- 权限已齐 → 五个等宽分段 tab（顺序按李工 2026-08-24 指定）：「截图」「剪切板」「调度中心」（⌘Q/⌘W 拦截开关）、「窗口排列」「清理模式」+ 底部卡片（暂停/自启/翻转滚轮 + 关于/退出）
  - ⚠ 分段必须 `frame(maxWidth:.infinity)` 等宽均分：若按文字自然宽度排布，五段总宽超出面板会触发 SwiftUI 不均匀压缩，胶囊被挤成近圆形（2026-08-24 实测踩坑，勿回退）
  - tab 切换无动画（F4-1，李工 2026-08-25 要求剔除）：点击即内容即时交换，无过渡插值；各控件自身反馈动画不受影响

**右键**：暂停功能（图标变灰）· 清理模式 · 截图三项（区域/全屏/上次区域，功能开启时显示，见 §13.1）· 开机自动启动 · 恢复所有吸附窗口（N个，仅有吸附时显示）· 关于 · 退出。

---

## 8. 生命周期行为

| 场景 | 行为 |
|---|---|
| 合盖/休眠 | 全模块 suspend（停 Timer/monitor）；唤醒 resume（Coordinator:235-260） |
| 正常退出/SIGTERM | 先恢复所有吸附窗口到原位再退出（AppDelegate:65-70） |
| 崩溃/强杀后重启 | 从 JSON 持久化恢复吸附会话并重新隐藏（recoverPersistedSessions；P0-7 已修：按 windowID 经 `_AXUIElementGetWindow` 精确匹配，匹配不到放弃恢复并清理陈旧条目） |
| 显示器热插拔 | 300ms 延迟后 reconcileScreens 迁移吸附窗口（f3ebb7e） |
| 首启 | 当「接管系统原生分屏」开启时写两项系统设置：`com.apple.WindowManager GloballyEnabled NO` + `EnableStandardClickToShowDock NO`（AppDelegate；P0-8 已可逆化：设置项 `manageNativeTiling` 默认 true 行为不变；关闭后启动不改写、退出/SIGTERM 自动还原并清标记） |
| 权限检查 | 授权前 5s 轮询，授权后自停（AccessibilityService:13,117） |

---

## 9. 关键常量速查表

| 常量 | 值 | 位置 |
|---|---|---|
| 边缘感应区 | 60px | Coordinator:118 |
| 磁吸就绪距离 | 5px | Coordinator:119 |
| 标题栏判定高度 | 60px | Coordinator:121 |
| 拖离解锁距离 | 100px | Coordinator:120 |
| 深隐藏偏移 | 20000px | Coordinator:124 |
| 隐藏透明度 | 0.01 | Coordinator:1003 |
| 磨砂条宽 | 8px | EdgeDockView:250 |
| 自动隐藏延时 | 2.0s | Coordinator:1672 |
| peek 收回延时 | 0.18s | EdgeDockSession:115 |
| settle 重试序列 | 0.3/0.6/1.0s | Coordinator:1118 |
| Snap 条尺寸 | 440×24px | Manager:383-384 |
| 悬停校验时长 | 0.6s | SnapLayoutsOverlayView:28 |
| MC 激活稳定阈值 | 0.35s | MissionControlDetector:226 |
| MC 降级轮询 | 2.0s | MissionControlDetector:163 |
| 权限轮询 | 5.0s（授权后自停） | AccessibilityService:13 |

---

## 10. 回归清单（交互类任务完成后逐条执行）

1. 拖窗口到右边缘 60px 内 → 磁吸线出现跟随；贴边 5px → 就绪态；松手 → 吸附 + 涟漪动画 + 磨砂条
2. 点磨砂条 → 色线列表；悬停 → peek 滑出；离开 0.18s → 收回；单击色线 → 窗口恢复
3. 吸附后点 Dock 应用图标 → 自动呼出并锁定
4. ⌃⌥ → 锁定视觉；拖离 100px → 解锁；再按 ⌃⌥ → 切换
5. 磨砂条静置 2s → 自动隐藏
6. 拖窗口到顶部 → 440×24 Snap 条 → 悬停左段 0.6s（期间不动鼠标）→ 左半屏；悬停后移开鼠标 → 静默取消
7. Finder 窗口拖到顶部 → 无反应（忽略）
8. 进调度中心 → 悬停缩略图 → 交通灯胶囊可点 → ⌘W 关闭悬停窗口
9. 开滚轮翻转 → 鼠标滚轮反向、触控板不变；关闭 → 还原
10. 右键菜单暂停 → 图标变灰、全部功能停用 → 恢复
11. 吸附一个窗口 → 正常退出 → 重启 → 窗口恢复原位
12. （多屏）吸附后拔显示器 → 300ms 后窗口迁移到剩余屏幕

---

## 11. 剪切板（F1，2026-08-21 李工批准新增，本节为新增基线）

> 本节为 F1 新功能的交互基线（非冻结项的修改，而是新增链路的首次冻结）。
> 实现依据：`开源剪贴板项目调研/技术方案与能耗评估报告.md`（25 个开源项目源码调研）。

### 11.1 捕获链路（后台，用户无感）

**触发**：功能开关开启（默认开）→ `ClipboardMonitor.start()`。

**过程**：唯一 Timer 轮询 `NSPasteboard.general.changeCount`（`ClipboardMonitor.swift`）：
- 间隔动态：面板打开 0.3s → 常态 0.5s → 面板关闭且连续 10 分钟无变化 2.0s；
- tolerance = 间隔 × 0.5（系统合并唤醒）；
- changeCount 未变 → 立即返回（O(1)）；变化 → 读内容并分类（文本/图片/链接）入库。

**过滤**（2026-08-24 李工修订：纯本地软件，任何用户复制内容一律入库，禁止内容规则过滤）：
- **无类型黑名单、无大小上限**——原 ConcealedType/TransientType/AutoGeneratedType 忽略与 文本 1MB/图片 5MB 上限已全部剔除（任务卡 F1-R1）；
- 防自捕获（非内容过滤）：写回剪贴板时打 `com.toolbox.clipboard.internal` 标记，轮询读到即跳过（仅针对本工具箱自己写回的条目，防无限回环）；
- 唯一跳过项：完全空字符串不入库（剪贴板被应用清空场景）；纯空白文本照常入库；
- 图片 TIFF→PNG 转码在后台队列；绝不读取 promised 类型（读取会永久挂起，属安全措施非过滤）。

**清理**：无独立定时器——搭轮询节拍车约每 60s 一次保留期检查（保留期 关闭/1/7/30 天 + 条数上限），空闲时随轮询间隔自然变懒。

**退出**：功能开关关闭 / 合盖睡眠 → Timer invalidate 归零；唤醒重启并重新基线 changeCount。

### 11.2 面板呼出与操作

**呼出**：⌥V（Carbon RegisterEventHotKey 系统级注册，可自定义改键）→ 无焦点面板出现在鼠标附近（380×480，夹紧屏幕内），不抢当前应用焦点。

**过程**：
- 分类筛选 pill：全部/文本/图片/链接（`ClipboardFilter`）；
- 条目行：图标 + 文本预览（2 行）/图片缩略图 + 相对时间 + 来源应用；
- 悬停高亮选中；↑↓ 移动选中；悬停/选中联动。

**粘贴（Deck 式）**：点击条目或按 ↩ → 写回剪贴板（带内部标记）→ CGEvent 模拟 ⌘V 投递前台应用 → 面板关闭。辅助功能权限复用现有授权，未授权时降级为仅写回。

**退出**：Esc / 失焦自动关闭；关闭后键盘监听移除、捕获间隔回落。

### 11.3 设置页（工具箱面板「剪切板」tab）

- 「启用剪切板历史」开关（默认开）；
- 呼出快捷键：显示当前组合键，「修改」进入录制态（本地事件监视器，仅录制期间存在；需含 ⌘/⌥/⌃；Esc 取消）；
- 定时清理：不清理/保留 1 天/7 天/30 天（默认 30 天）；
- 条数上限：100/200/500（默认 200）；
- 「清空」按钮：删除全部历史与图片文件，面板若打开同步刷新。
- 存储位置（F4-3 起 = 工具箱唯一数据目录设置）：显示当前**数据根目录**（默认 `~/Library/Application Support/Toolbox`，设置键 `toolboxStorageRoot`，空即默认；旧键 clipboardStoragePath 启动时一次性换算为本键后删除），「选择…」换根目录并自动迁移剪切板数据，「恢复默认」回迁默认根。派生目录三件套：`<root>/Clipboard`（剪切板库）、`<root>/Screenshots`（截图保存，F4-3）、`<root>/ScreenshotHistory`（截图历史，F4-4）。迁移流程：暂停捕获→关库→搬 history.db 与 Images 至 `<新根>/Clipboard`→新位置重开→**改写库内图片绝对路径记录**→恢复运行；失败自动按原位置回滚重开。目标已有 history.db 时保留目标数据（原数据原地不动）。

### 11.4 剪切板关键常量

| 常量 | 值 | 位置 |
|---|---|---|
| 常态轮询间隔 | 0.5s | ClipboardMonitor.swift `baseInterval` |
| 面板活跃间隔 | 0.3s | ClipboardMonitor.swift `activeInterval` |
| 闲置放宽间隔 | 2.0s | ClipboardMonitor.swift `idleInterval` |
| 闲置判定阈值 | 600s | ClipboardMonitor.swift `idleThreshold` |
| tolerance 比例 | 间隔×0.5 | ClipboardMonitor.swift `toleranceRatio` |
| 内容入库上限 | 无（2026-08-24 剔除，F1-R1） | — |
| 预览长度 | 300 字符 | ClipboardConstants `previewLimit` |
| 清理节拍 | ~60s 一次 | ClipboardMonitor.swift `runHousekeepingIfNeeded` |
| 存储路径（默认） | 数据根 ~/Library/Application Support/Toolbox（可改，设置键 toolboxStorageRoot；F4-3 起剪切板=根/Clipboard、截图保存=根/Screenshots、截图历史=根/ScreenshotHistory） | ToolboxStorage.swift |

### 11.5 剪切板回归清单（新增）

13. ⌥V 呼出面板（不抢焦点）→ 复制文本/图片/链接 → 条目实时出现且分类正确
14. 点击条目 → 内容写回剪贴板 + 自动粘贴到当前应用 + 面板关闭；Esc/失焦关闭
15. 重启工具箱 → 历史仍在；设置页改清理档位/条数上限 → 过期记录被清；「清空」→ 全部删除
16. 关闭「启用剪切板历史」→ 日志出现「监听停止/能耗归零」；再开启恢复

---

## 12. 清理模式（F2，2026-08-22 李工批准新增，本节为新增基线）

> 场景：擦拭键盘/屏幕时锁定键盘防误触。触控板与鼠标**不**锁定（本期范围）。

### 12.1 锁定链路

**触发**（二选一，开启即立即锁定）：
- 面板第四个 tab「清理模式」→「锁定键盘」开关；
- 菜单栏右键菜单「清理模式（锁定键盘）」。

**过程**：注册到统一 CGEvent Tap（最高事件优先级）→ keyDown/keyUp/flagsChanged 全部消费，
系统内任何应用收不到键盘输入（含 F 区亮度/音量键）；触控板滚动与鼠标点击不受影响。

**反馈**：
- 屏幕中上方磨砂 HUD：「清理模式 · 键盘已锁定 · 长按 ⌘L 三秒解锁」；
- 从面板开启时面板自动收起（屏幕提示由 HUD 呈现，李工 2026-08-22 反馈）；
- 菜单栏图标变强调色；右键菜单项变为「解除清理模式（键盘已锁定）」（鼠标逃生通道）。

**安全输入防护**：开启前检测安全输入（密码框等），命中则拒绝并短暂提示
「无法开启清理模式」；锁定期间每 2 秒复检，占用时 HUD 副标题变琥珀色警告
（此时系统屏蔽键盘事件投递，锁定失效开放），解除后自动恢复。

### 12.2 解锁手势（唯一键盘途径）

**手势**：⌘ 与 L 同时按住、无任何其他修饰键（Shift/Control/Option/Fn/CapsLock 均不合格）、
无其他按键，持续 **3.0 秒**。

**严格规则**：
- 长按期间按下任何其他键 → 本次进度立即作废，须重按 ⌘L 重新计满；
- 连发（autorepeat）不算新按键；
- 「先按 L 再按 ⌘」与「先按 ⌘ 再按 L」均可。

**反馈**：HUD 进度环随按住时长填充（30fps）；不足 3 秒松开 → 进度环复位不解锁；
满 3 秒 → 解锁 + HUD 显示「已解锁 · 键盘已恢复」约 1.2 秒后淡出 + 图标还原。

### 12.3 生命周期与安全设计

| 场景 | 行为 |
|---|---|
| 未锁定 | 不注册到 EventTapManager，零开销 |
| 合盖/唤醒 | 注册关系保持，tap 随 EventTapManager 卸载/重建，锁定状态跨睡眠延续 |
| 退出/崩溃/强杀 | tap 随进程 Mach port 自动销毁，键盘立即恢复；锁定态不持久化，重启必为未锁定 |
| 锁定期间其他快捷键 | MC ⌘Q/⌘W、EdgeDock ⌃⌥、剪贴板 ⌥V 均不触发（事件被最先消费/收不到） |
| tap 被系统超时禁用 | EventTapManager 自动重启 tap（短暂间隙可能穿透按键，已知可接受边界） |

### 12.4 清理模式关键常量

| 常量 | 值 | 位置 |
|---|---|---|
| 解锁按住时长 | 3.0s | CleaningModeController.swift `holdDuration` |
| 解锁键 keyCode | 37（L） | CleaningModeController.swift `keyCodeL` |
| 安全输入复检间隔 | 2.0s | CleaningModeController.swift `startSecureInputWatch` |
| 进度环刷新率 | 30fps（仅按住期间存活） | CleaningModeOverlayWindow.swift `holdDidBegin` |
| 解锁成功展示时长 | 1.2s | CleaningModeOverlayWindow.swift `showUnlocked` |
| 拒绝提示展示时长 | 2.6s | CleaningModeOverlayWindow.swift `showRefused` |
| HUD 纵向位置 | 可视区顶部下方 22% 处居中 | CleaningModeOverlayWindow.swift `positionAtTopCenter` |
| 事件优先级 | 100（全模块最高） | CleaningModeController.swift `eventPriority` |

### 12.5 清理模式回归清单（新增）

17. 开启开关 → 任意按键（字母/F 区/亮度音量/Esc）系统内无反应；鼠标点击与触控板滚动正常；HUD 出现、图标变色
18. 按住 ⌘L 不足 3 秒松开 → 进度环消失、不解锁；持续 3 秒 → 「已解锁」提示、键盘恢复
19. 长按期间按下其他键 → 进度作废，须重按 ⌘L；锁定期间 ⌘Q/⌃⌥/⌥V 均无效果
20. 锁定状态下退出工具箱 → 键盘立即恢复；重启后为未锁定态

## 13. 截图（F3，2026-08-24 李工批准新增，原独立应用「轻截图」并入，本节为新增基线）

> 来源：轻截图 FeatherSnap M3 完成态整体迁入 `Toolbox/Screenshot/`；交互行为与独立版一致，
> 仅入口收敛到工具箱。数据（历史库/fs.* 设置键/输出目录）零迁移原位续用。

#### 13.1 触发链路

| 入口 | 动作 |
|---|---|
| 全局热键 ⌥A | 区域截图（多屏冻结帧暗幕 + 拖拽选区） |
| 全局热键 ⌥F | 光标所在屏全屏截图，直接复制剪贴板 |
| 全局热键 ⌥D | 上次区域重截（归一化存储跨屏复用），直接复制 |
| 全局热键 ⌥T | 贴图当前选区（无活动会话时仅 HUD 提示，幂等安全） |
| 菜单栏右键「区域截图 / 全屏截图 / 上次区域截图」 | 等价鼠标入口（功能开启时显示） |
| Popover「截图」标签页三按钮 | 同上；触发前自动收起面板防层级抢占 |

**热键冲突回退链**：⌥X → ⌃⌥X → ⇧⌥X → ⌃⇧⌥X；用户自定义（fs.hotkeys.v1）优先于默认表。

**改键入口（2026-08-24 F3-R2 修订）**：面板「截图」页快捷键卡片行内「修改」按钮——本地监视器仅录制期间存在，
Esc 取消，组合须含 ⌘/⌥/⌃ 至少一个；展示一律用实际键名（如 ⌥F1），不再用动作固定字母。
独立版自绘设置窗已删除。
启动时注册失败仅记日志与 HUD 提示（与独立版一致）。

#### 13.2 选区会话（继承轻截图冻结基线）

- 选区确认前：Esc 取消；悬停高亮=窗口提亮（CGWindowList 每会话扫描一次）；单击整窗选中；
- 选区确认后：工具栏恒在选区下方外部、放不下才内侧底部（两级吸附，永不翻上方）；
- 无工具态：选区内按住即整体移动选区；边框 8 把手调整大小（归一化绝对重映射，零累积漂移）；
- 标注工具：矩形/椭圆/箭头/画笔/文字/数字/马赛克/橡皮擦；再次点击同工具=取消；
  马赛克与橡皮擦为三段式（方框默认→画笔→取消）；数字序号删除后回收复用；
- 颜色（F4-8 起，2026-08-26 用户批准交互变更）：工具栏只显示当前色单钮（色点+展开指示），
  点击弹出二级色板（自建无边框子面板，随工具栏拖动）；点色板外任意处自动收起；
  选中即收起并更新主钮；弹层开着时 Esc 先收弹层、再按才走会话取消链；
  工具切换/会话结束自动收起；
- 橡皮擦=像素抠洞（destinationOut），按数组时序交错渲染，「擦除即事实」不可选中；
- 撤销/重做全程可用（⌘Z 撤销 / ⇧⌘Z 重做，或工具栏 ↩/↪；文字编辑中 ⌘Z 归输入框），收笔落栈；双击空白=复制到剪贴板；Enter=复制；💾=存 `<数据根>/Screenshots`（F4-3 起，随剪切板存储位置打通）；
- 贴图：悬浮窗拖拽/滚轮缩放（光标锚点）/四角等比缩放；双击或 ⌘W 关闭（canBecomeKey=false 红线）。

#### 13.3 与宿主模块的互斥关系

| 场景 | 行为 |
|---|---|
| 「暂停功能」开启 | 四个热键与菜单项均不动作（动作时点检查，与其他模块语义一致） |
| 「清理模式」锁定期间 | 截图热键不触发——清理模式 EventTap 以最高优先级全量消费键盘事件在前（预期行为） |
| enableScreenshot 关闭 | 注销全部截图热键并结束进行中会话；右键菜单项隐藏；已存在贴图保留 |
| 合盖/唤醒 | 无需处理：会话瞬态自清理，贴图为静态窗口零轮询 |
| 屏幕录制权限缺失 | 触发时弹引导窗 + 0.75s 临时轮询，授权后自动继续（宿主已授权，正常不出现） |

#### 13.4 截图关键常量

| 常量 | 值 | 位置 |
|---|---|---|
| 默认热键 | ⌥A/⌥F/⌥D/⌥T（keyCode 0x00/0x03/0x02/0x11） | HotkeyCombo.swift `defaultCombo` |
| 历史保留条数 | 默认 50，可调 10–100（截图页 Picker） | HistoryStore.swift `maxKeep` |
| 历史库路径 | `<数据根>/ScreenshotHistory`（F4-4 迁入，首次启动自动从 FeatherSnap/history 合并迁移） | HistoryStore.swift `dir`（宿主经 `relocate` 注入） |
| 输出目录 | `<数据根>/Screenshots`（F4-3 起） | Support.swift `SaveFolder.url` |

#### 13.5 截图回归清单（新增）

21. ⌥A → 多屏暗幕覆盖层 → 拖拽选区 → 工具栏出现在选区下方 → 双击空白复制成功
22. ⌥F 直接复制全屏；⌥D 重截上次区域；⌥T 在有选区时贴图、无会话时仅提示
23. 右键菜单三项触发同样会话；Popover 截图页开关关闭后热键失效、再开恢复
24. 清理模式锁定期间按 ⌥A 无反应；解锁后恢复
25. 「暂停功能」后 ⌥A 不动作；恢复暂停后正常
26. 截图页行内改 ⌥A 为其他组合（如 ⌥F1）→ 显示实际键名、即刻生效且重启保持（fs.hotkeys.v1）
27. 旧历史记录（含并入前的记录）迁移后仍可复制/贴图；首次启动日志出现「截图历史库已从 FeatherSnap/history 迁移至…」，旧目录被清空移除；截图页不再显示「历史数据目录」行（F4-4）
28. 标注后按 ⌘Z 撤销最近一笔（HUD「已撤销 ⌘Z」）、⇧⌘Z 重做；文字输入框编辑期间 ⌘Z 仍为文本撤销不误触画布（F4-5）
