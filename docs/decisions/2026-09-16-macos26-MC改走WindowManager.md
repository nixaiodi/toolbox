# macOS 26+ Mission Control 检测改走 WindowManager

**日期**: 2026-09-16
**状态**: 已采纳

## 现象

升级 macOS 27.0（Build 26A428）后，调度中心增强（悬停缩略图高亮、关闭/最小化/最大化、⌘Q/⌘W）完全失效。日志中无任何 `MCDetect` 记录——AXObserver 注册成功（无 warning），但 `AXExposeShowAllWindows` 等私有通知**永远不会触发**。

## 根因

macOS 26（Tahoe）起，Mission Control / App Exposé 的渲染从 `Dock.app` 迁移到独立的 `WindowManager.app`（`com.apple.WindowManager`）：

| 信号 | macOS ≤ 25 | macOS ≥ 26 |
|---|---|---|
| Dock `AXExpose*` 通知 | 触发 | 注册成功但**永不触发** |
| Dock AX 树缩略图 | 有 `AXButton` | 始终为空（仅 Dock 图标） |
| WindowManager CG 窗口 layer 1–19 | 无 | MC 打开时出现，关闭时消失 |
| WindowManager AX 树 | 无子节点 | 有按屏幕分组的 `AXButton` 缩略图（带标题） |

旧代码的 `AXObserverCreate(Dock)` 在 26+ 上仍然返回 `.success`，因此不会走 2s 轮询兜底，整条检测链路静默死亡。

参考：mac-mouse-fix PR #1875 明确记录了这一架构变更（"On macOS 26+, Mission Control / App Exposé are rendered by the WindowManager process"）。

## 决策

1. **`DockAXInspector`** 增加 `usesWindowManager`（`#available(macOS 26.0, *)`）：
   - 26+：`dockPID` 改为查找 `com.apple.WindowManager`；遍历时跳过 `Spaces Bar` 子树
   - <26：行为完全不变（Dock PID + AXExpose 路径）
2. **`MissionControlDetector`** 26+ 不再安装 Dock AXObserver，改为 350ms 轮询：
   - 每次 tick 先做一次廉价的 CGWindowList layer 1–19 边沿检测，刚打开时置 `pendingAXExposeActivation` 跳过稳定性等待（复用旧路径的快速激活语义）
   - 再调 `performCheck()` 走原有缩略图稳定性/去抖逻辑
3. 宿主进程重启监听从 `com.apple.dock` 改为按版本选择 Dock / WindowManager

## 为什么不能只改轮询间隔

AXObserver 在 26+ 上**注册成功但通知不发**——加大轮询兜底也救不了，因为代码根本不会走进 fallback 分支。必须显式按版本切换路径。

## 为什么不能删掉旧路径

项目目标环境是 macOS 14.2+。14–25 上 Dock AXExpose 仍是事件驱动（零轮询开销），26+ 才需要轮询。两条路径按 `#available` 共存。

## 验证手段

真机 macOS 27.0 上：
- 诊断脚本确认 WM AX 树 MC 打开时有 `AXButton` 缩略图（带标题/坐标），关闭时 `top=0`
- CGWindowList：MC 打开时 WindowManager 有 layer 19/14/2 窗口，关闭时仅剩 Wallpaper（layer ≈ min）
- Dock AXExpose 通知注册成功但 25 秒内零触发

## macOS 27 缩略图重排（2026-09-16 追加）

macOS 27 的 MC 关闭/最小化窗口后，**剩余缩略图会重新排列位置**（旧系统保持固定位置）。若继续使用 MC 激活时冻结的快照，关闭一个窗口后 hover 命中区域会错位。

对策：`WindowActionExecutor` 增加 `onWindowLayoutChanged` 回调，在 `closeWindow` / `minimizeWindow` / `quitApplication` 后延迟 0.35s 调用 `DockAXInspector.invalidateCache()`，丢弃快照与缓存，下一次 hover 查询（100ms 轮询）重新遍历 WM AX 树。

## 高亮 UI 简化（2026-09-16 追加）

用户反馈：三交通灯按钮在 MC 中过于复杂，悬停切换时的动画移动干扰操作。

改为：高亮圆角边框（蓝色 2.5px + 微光）+ 左上角单个红色圆形关闭按钮（✕）。悬停切换**无动画直接跳变**。移除最小化/最大化按钮（⌘W / ⌘Q 仍可用）。
