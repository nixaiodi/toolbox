# 工具箱功耗优化记录

## 日期：2026-07-13

---

## 优化目标

降低工具箱应用的空闲功耗，从"持续高开销"优化到"接近零开销"。

---

## 优化前状态

### CGEvent Tap（4个，全部24/7运行）
1. KeyboardInterceptor — 监听 keyDown/keyUp
2. EdgeDockCoordinator — 监听 mouseDown/Dragged/Up + flagsChanged
3. WindowArrangementManager — 监听 mouseDown/Dragged/Up
4. ScrollWheelFlipper — 监听 scrollWheel（条件性）

### 轮询 Timer（7个）
1. MissionControlDetector — 每3s AX树遍历（空闲）
2. WindowHoverTracker — 每100ms AX查询（MC期间）
3. AudioProcessMonitor — 每30s CGWindowList + CoreAudio（空闲）
4. HealthCheckTimer — 每30s 检查EventTap是否被禁用
5. AccessibilityService — 每5s 检查权限
6. CleanupTimer — 每60s（轻量）
7. WindowArrangementManager positionPollingTimer — 0.03s（拖拽期间）

### 其他开销
- DockAXInspector 缓存仅80ms（几乎无缓存）
- CGWindowListCopyWindowInfo 每次调用都重新获取
- PID→parent PID 映射无缓存

---

## 优化方案与实施

### Phase 1: EdgeDockCoordinator → NSEvent Monitor
**文件**: `EdgeDock/EdgeDockCoordinator.swift`
**改动**:
- 移除 `EventHandler` 协议遵循
- 移除 `CGEvent.tapCreate` 和 EventTapManager 注册
- 改用 `NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp, .flagsChanged])`
- `handleNSEvent(_:)` 方法将 NSEvent 的 AppKit 坐标转换为 CG 坐标后分发给原有 handler
- `handleFlagsChanged` 改用 `NSEvent.ModifierFlags` 替代 `CGEvent.flags`
**效果**: 消除1个24/7 CGEvent Tap

### Phase 2: WindowArrangementManager → NSEvent Monitor
**文件**: `Core/WindowArrangementManager.swift`
**改动**:
- 移除 `eventTap`/`runLoopSource` 属性
- `install()` 改用 `NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp])`
- `uninstall()` 改用 `NSEvent.removeMonitor()`
- `handleEvent` 替换为 `handleNSEvent`，坐标转换同 Phase 1
**效果**: 消除第2个24/7 CGEvent Tap

### Phase 3: KeyboardInterceptor 动态注册
**文件**: `Core/KeyboardInterceptor.swift`, `App/AppDelegate.swift`
**改动**:
- `register(with:)` 仅保存引用，不立即注册
- 新增 `activate()` / `deactivate()` 方法
- MC 激活时调用 `activate()` 注册到 EventTapManager
- MC 退出时调用 `deactivate()` 从 EventTapManager 注销
- 删除 `HealthCheckTimer`（不再需要检查tap是否被禁用）
- AppDelegate MC 回调中添加 `interceptor?.activate()` / `deactivate()`
**效果**: 空闲时 CGEvent Tap 数量归零

### Phase 4: MissionControlDetector 事件驱动化
**文件**: `Core/MissionControlDetector.swift`
**改动**:
- 移除持续轮询（原3s间隔）
- 新增 `NSWorkspace.didActivateApplicationNotification` 监听
- Dock 激活时启动2s高频检测窗口（0.15s间隔）
- 检测窗口结束后停止轮询，等待下次通知
- 新增30s兜底定时器（捕获通知遗漏的极端情况）
**效果**: 空闲时零AX树遍历

### Phase 5: AudioProcessMonitor 纯事件驱动
**文件**: `Audio/AudioProcessMonitor.swift`, `UI/MenuBarController.swift`
**改动**:
- `start()` 不再启动轮询Task
- `setPollingInterval(0)` 停止轮询，`setPollingInterval(1)` 启动1s轮询
- 面板关闭时传0停止轮询，完全依赖 `kAudioHardwarePropertyProcessObjectList` Property Listener
- 面板打开时传1启动1s轮询保持UI刷新
**效果**: 空闲时零音频轮询

### 附加优化
**文件**: `Core/DockAXInspector.swift`, `Audio/AudioProcessMonitor.swift`, `Services/AccessibilityService.swift`
- DockAXInspector: `cacheDuration` 改为动态调整（空闲200ms，活跃100ms）
- AudioProcessMonitor: 新增 `CGWindowListCopyWindowInfo` 1s缓存 + PID→parent映射缓存
- AccessibilityService: 权限全部授予后自动停止5s轮询

---

## 优化后状态

### 空闲时活跃组件
| 组件 | 类型 | 开销 |
|------|------|------|
| NSEvent Monitor (EdgeDock) | AppKit通知 | 极低 |
| NSEvent Monitor (Arrangement) | AppKit通知 | 极低 |
| AudioProcessMonitor Property Listener | CoreAudio回调 | 极低（仅音频进程变化时） |
| SystemVolumeService Property Listener | CoreAudio回调 | 极低（仅音量变化时） |
| MC 兜底定时器 | 30s Timer | 极低 |
| CleanupTimer | 60s Timer | 极低 |
| NSWorkspace 通知 observers | 系统通知 | 零（被动接收） |

### CGEvent Tap 状态
- 空闲时：0个（ScrollWheelFlipper关闭时）
- MC激活时：1个（KeyboardInterceptor + HighlightOverlayManager）
- 滚轮翻转开启时：1个（ScrollWheelFlipper）

### Timer 数量
- 优化前：7个
- 优化后：3个常驻 + 按需创建的条件timer

---

## 文件变更清单

| 文件 | 改动类型 |
|------|---------|
| `Core/EventTapManager.swift` | 新建 — 统一CGEvent Tap管理器 |
| `Core/KeyboardInterceptor.swift` | 重构 — 动态注册/注销 |
| `Core/ScrollWheelFlipper.swift` | 重构 — 迁移到EventHandler协议 |
| `Core/HighlightOverlayManager.swift` | 重构 — 迁移到EventHandler协议 |
| `Core/MissionControlDetector.swift` | 重构 — 事件驱动检测 |
| `Core/DockAXInspector.swift` | 增强 — 动态缓存 + 组合查询方法 |
| `Core/WindowArrangementManager.swift` | 重构 — NSEvent Monitor |
| `EdgeDock/EdgeDockCoordinator.swift` | 重构 — NSEvent Monitor |
| `Audio/AudioProcessMonitor.swift` | 增强 — 纯事件驱动 + 缓存 |
| `Audio/AudioVolumeService.swift` | 无变更 |
| `Services/AccessibilityService.swift` | 增强 — 权限授予后停止轮询 |
| `UI/MenuBarController.swift` | 更新 — 面板关闭停止轮询 |
| `App/AppDelegate.swift` | 重构 — EventTapManager集成 + MC回调 |
| `build.sh` | 更新 — 添加EventTapManager.swift |

---

## 审查修复（2026-07-13 第二轮）

### Critical 修复
1. **EventTapManager `rebuildTap()` 首次注册不创建 tap** — 修改为 `if !handlers.isEmpty { createTap() }`，确保首次注册即创建
2. **ScrollWheelFlipper `updateState()` 条件反转** — 移除 `isInstalled` 检查，直接调用 `install()`（register 内部有幂等保护）

### High 修复
3. **`resolvedParentCache` 无 TTL** — 每次 `refreshProcesses()` 清空缓存，防止 PID 复用导致映射错误
4. **AudioProcessMonitor Property Listener 失败时静默** — 添加失败日志 + 回退到30s轮询

### Warning 修复
5. **`isInTitleBar` fallback 返回 true** — EdgeDockCoordinator 和 WindowArrangementManager 均改为返回 false，避免窗口查询失败时误触发拖拽

---

## 审查修复（2026-07-13 第三轮 — 项目经理评审）

### 严重 BUG 修复
1. **identifyWindow 坐标系混淆** — `cgBounds.origin`（CG坐标）被 `cgToFlipped()` 错误转为 AppKit 坐标后与 AX `kAXPositionAttribute`（CG坐标）比较，Y轴偏差~680pt，精确匹配永远失败。修复：移除 `cgToFlipped()`，直接用 CG 坐标比较。影响 EdgeDockCoordinator 和 WindowArrangementManager。

### 中等修复
2. **EventTapManager RunLoop 线程** — `CFRunLoopGetCurrent()` 改为 `CFRunLoopGetMain()`，确保 tap 回调在主线程执行
3. **`allListenOnly` 硬编码** — 在 `EventHandler` 协议添加 `needsDefaultTap` 属性（默认 false），ScrollWheelFlipper 覆写为 true。移除 `ScrollWheelFlipperHandler` 协议

### 低优先级修复
4. **hideHighlight 无效 rebuild** — 添加 `isRegistered` 检查，未注册时跳过 unregister

### 待优化（不影响功能）
5. **CGWindowListCopyWindowInfo 拖拽期间无缓存** — 每30ms调用一次，仅在拖拽期间活跃，不影响空闲功耗。后续优化

---

## 测试清单

### 1. EdgeDock 窗口吸附
- [ ] 拖拽窗口到屏幕左/右边缘 → 窗口吸附隐藏
- [ ] 鼠标悬停边缘 → 显示彩色线条
- [ ] 点击线条 → 窗口预览弹出
- [ ] Ctrl+Opt 热键 → 锁定/解锁窗口
- [ ] 锁定后拖拽远离边缘 → 解锁
- [ ] 点击线条 → 取消吸附恢复窗口
- [ ] 多个窗口吸附到同一侧 → 正确堆叠

### 2. KeyboardInterceptor 键盘拦截
- [ ] 打开 MC → 悬停窗口 → 按 Cmd+Q → 关闭应用
- [ ] 打开 MC → 悬停窗口 → 按 Cmd+W → 关闭窗口
- [ ] 未打开 MC → 按 Cmd+Q/W → 正常传递给系统
- [ ] 退出 MC → 键盘拦截停止

### 3. ScrollWheelFlipper 滚轮翻转
- [ ] 启用翻转 → 鼠标滚轮方向反转
- [ ] 启用翻转 → 触控板不受影响
- [ ] 禁用翻转 → 鼠标滚轮恢复正常

### 4. WindowArrangementManager 窗口排列
- [ ] 拖拽窗口到屏幕顶部 → 显示排列选项（左半/全屏/右半）
- [ ] 选择选项 → 窗口排列到对应位置
- [ ] 拖拽窗口远离顶部 → 取消排列

### 5. MissionControlDetector MC 检测
- [ ] 触发 MC（三指上滑/触发角）→ 正确检测到激活
- [ ] 退出 MC → 正确检测到退出
- [ ] MC 期间悬停窗口 → 显示交通灯高亮
- [ ] 点击交通灯圆点 → 关闭/最小化/最大化窗口

### 6. AudioProcessMonitor 音频检测
- [ ] 播放音频 → 面板显示音频应用
- [ ] 停止音频 → 应用从面板消失
- [ ] 打开面板 → 音频列表实时更新
- [ ] 关闭面板 → 音频检测降频/停止

### 7. 功耗验证
- [ ] Activity Monitor 查看 CPU 使用率（空闲时应极低）
- [ ] 空闲 5 分钟后检查 CPU 历史（应接近 0%）
- [ ] 打开 MC 后 CPU 上升（正常，退出后应恢复）
- [ ] 拖拽窗口到边缘后 CPU 上升（正常，完成后应恢复）
