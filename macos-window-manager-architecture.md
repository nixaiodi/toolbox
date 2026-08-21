# macOS 窗口管理工具：技术选型与架构设计

## 1. 需求 Recap
- 窗口排列（ halves / thirds / grid / stack / maximize / center ）
- 窗口吸附（ screen edges / 屏幕分区吸附 ）
- 快捷键调度（ launcher / switcher / custom key binding ）
- 滚轮翻转（ hover scroll trigger / 窗口切换或调整 ）
- EdgeDock（ 屏幕边缘 Dock / 悬浮工具条 / 快速启动与放置目标 ）

## 2. 技术选型（推荐）

### 2.1 开发语言
- **Swift + AppKit**（首选）
  - macOS 原生 API：AXUIElement、CGWindow、NSEvent、CGEvent
  - 性能好、延迟低、权限模型清晰
  - 长期维护成本最低
- **Swift + SwiftUI**（辅助 UI）
  - 设置面板、EdgeDock 浮窗可用 SwiftUI
  - 核心窗口操作仍走 AppKit/Private API 封装层

### 2.2 运行形态
- **Menu Bar App + Accessibility App**（推荐）
  - 主程序驻留后台，状态栏菜单
  - 通过 Accessibility 获取/控制窗口
- **Agent / Login Item**
  - launchd 或 SMLoginItemSetAsAgent 实现开机启动
  - 推荐 SMAppService（ macOS 13+ ）

### 2.3 核心系统 API
| 能力 | 推荐 API |
|------|----------|
| 窗口枚举/属性 | CGWindowListCopyWindowInfo（快速枚举）；AXUIElement（精确控制） |
| 窗口移动/缩放 | AXUIElementSetAttributeValue |
| 屏幕与空间 | NSScreen、CGDisplay |
| 全局快捷键 | NSEvent addGlobalMonitorForEventsMatchingKey / addLocalMonitor |
| 快捷键抢焦 | CGEventTap / EventTap（需辅助功能权限） |
| 鼠标滚轮 | CGEventTap 或 Mouse Event Monitoring |
| 悬浮窗/EdgeDock | NSWindowCollectionBehavior.canJoinAllSpaces + .stationary |
| 点击穿透悬浮层 | NSWindow.ignoresMouseEvents + level(.floating / .screenSaver) |

### 2.4 权限与沙箱
- **必须申请**：Accessibility（辅助功能）
- **可选**：Screen Recording（仅用于窗口标识/去重，非必须）
- **Sandbox**：建议不启用沙箱，或使用 App Sandbox + Temporary Exception（分发复杂度高）
- **签名与公证**：Developer ID + Notarization（避免弹 Gatekeeper 阻止 Accessibility 注入）

### 2.5 第三方依赖（尽量少）
- 推荐纯系统 API 实现，避免 heavy dependency
- 可选：
  - **HotKey**（Swift）：全局快捷键映射
  - **AXEssibility**：AX 节点解析
  - **ImGui** / **Metal**：EdgeDock 高性能自定义渲染（可选）
  - **Defaults**：偏好存储

## 3. 架构设计

### 3.1 分层架构
```
+--------------------------------------------------+
|                   UI Layer                        |
|  MenuBar / Settings / EdgeDock / HUD / Overlay   |
+--------------------------------------------------+
|                 Interaction Layer                 |
|  ShortcutEngine / ScrollEngine / GestureEngine   |
+--------------------------------------------------+
|                  Window Layer                     |
|  WindowController / WindowInfo / LayoutEngine     |
+--------------------------------------------------+
|                System Abstraction Layer           |
|  AXWrapper / ScreenWrapper / EventWrapper / CGWrapper |
+--------------------------------------------------+
|                    Core                           |
|  App / Permission / Logger / Config / IPC         |
+--------------------------------------------------+
```

### 3.2 核心模块职责

#### WindowController
- 管理所有窗口的 AX 引用
- 提供：list / focused / move / resize / minimize / close / tab group
- 维护 WindowInfo 缓存（ owner / role / title / bounds / space / isHidden / isFullscreen ）

#### DragMonitor（新增）
- 通过 CGEventTap 监听鼠标拖拽事件
- 实时检测窗口是否被拖动到屏幕边缘 / EdgeDock 区域 / 自定义吸附区
- 命中吸附区时：
  - 高亮预览目标区域（SnapPreviewOverlay， transient NSWindow，click-through）
  - 记录当前拖拽源窗口与目标 layout slot
- 鼠标释放时调用 LayoutEngine.commitSnap()
- 与 ScrollEngine、ShortcutEngine 共享 EventTap，统一事件分发

#### LayoutEngine
- 内置布局模板：halves / thirds / quad / grid / focus-left-right / maximize / center
- 支持多屏幕
- 支持 Space / Stage Manager 兼容处理
- 计算目标 frame 并调用 AX 设置

#### ShortcutEngine
- 监听全局快捷键
- 支持 multi-stroke（如 `cmd` -> `opt` -> `h`）
- 支持 context-aware（当前 frontmost app / focused window 维度）

#### ScrollEngine
- CGEventTap 捕获鼠标滚轮
- 判定触发条件：特定 modifier / 在屏幕边缘区域 / hover 在无标题栏窗口上
- 动作：switch window / move to another space / resize

#### EdgeDock
- 屏幕边缘悬浮条（左右或底部）
- 窗口吸附目标区（drag target）
- 支持自动隐藏 / 常驻 / 仅全屏时显示
- 渲染建议用 layer-backed NSWindow，降低 CPU

#### ScreenManager
- 监听屏幕变化（USB-C 热插）
- 统一坐标系转换（screen-relative）
- 处理 Retina / 缩放因子

### 3.3 关键流程

#### 窗口排列流程
1. 用户触发快捷键
2. ShortcutEngine -> LayoutEngine.apply(rule)
3. LayoutEngine 枚举 candidate windows
4. 计算目标 frame
5. WindowController.move(window, frame)
6. 异常：窗口不支持 AX resize 时回退为 minimize / center / 提示

#### EdgeDock 吸附流程
1. 用户 drag window 到 EdgeDock 区域
2. Dock 返回对应 layout slot
3. LayoutEngine 计算相邻窗口重排
4. 执行动画（可选 Core Animation）

#### 滚轮翻转流程
1. EventTap 捕获 scroll event
2. ScrollEngine.match(rule) 命中
3. 基于 frontmost app / window position 选择 next window
4. 激活目标窗口（AXRaise / CGEvent post）

## 4. 多屏幕 / 多 Space 处理策略
- 使用 `NSScreen.screens` + `CGGetActiveDisplayList`
- 建立全局逻辑坐标（主屏原点为 0,0；外接屏相对坐标）
- Space 切换用：
  - `CGSCopyManagedDisplayForSpace`（私有，谨慎）
  - 或监听 `NSWorkspace.activeSpaceDidChangeNotification`
- Stage Manager：使用 `AXUIElementAttribute.role` 判断 `AXWindow` / `AXGroup` 兼容

## 5. 稳定性与性能
- 核心循环用 RunLoop，不频繁轮询 AX；用 AXObserver 驱动
- 对不支持 AX 的窗口（OpenGL 全屏、游戏、虚拟机）优雅降级
- 限制并发操作，避免短时间内大量 AX 调用导致系统卡顿
- 异常捕获：所有 AX 调用包 try-catch 并打 metric

## 6. 数据存储
- UserDefaults 或轻量 Config 文件（JSON / YAML）
- 快捷键 schema 设计为 action + modifiers + trigger
- 支持导入导出配置

## 7. 日志与调试
- OSLog + unified logging
- 提供 debug 模式记录 AX tree dump
- 提供 `axutil` 工具命令供终端调试

## 8. 发布与合规
- 不越权使用私有 API（尽量只用 AX/CG 公开 API）
- 如需私有 API，做好回退 + 灰度 + 法律风险评估
- 考虑 Setapp / 独立发行 / Mac App Store（MAS 对 Accessibility 工具限制较多，通常走独立分发）

## 9. MVP 建议范围（第一版）
1. 基础窗口排列（halves / thirds / maximize / center）
2. 全局快捷键绑定
3. 单屏支持
4. 菜单栏设置面板
5. EdgeDock 占位原型（先做静态悬浮条）

后续迭代：多屏、多 Space、滚轮翻转、EdgeDock 拖拽重排、动画、Stage Manager 适配。
