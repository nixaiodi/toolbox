---
feature: mc-gesture-wake
status: designed
updated: 2026-09-18
branch: task/fix-screenshot-flicker-blur
commits: # filled at delivery
---

# MC 手势唤醒与红点即时化

## [S1] Problem
用户 99% 用三指上滑打开 Mission Control，但小红点要 3–5s 才出现；打开后快速移动鼠标时红点大概率丢失。
根因（已实证）：macOS 27 上 MultitouchSupport 私有框架触点回调彻底失效（探针 120s 窗口 0 回调）、
WM AXExpose 通知被拒（日志 "WM AXExpose notifications rejected"）、空间切换通知在 27 上未触发——
MC 打开没有任何事件信号，只能等兜底轮询（空闲档 3s）+ 稳定性校验；悬停红点首次查询会同步重遍历 AX 树。

## [S2] Design
1. **三指上滑事件监听**（重写 ThreeFingerSwipeDetector，保持类名与 API 不变）：
   - CGEventTap（cghidEventTap、headInsert、**listen-only**、掩码 NSEventMaskGesture）独立 tap；
     listen-only 使 WindowServer 不等待本进程回调（alt-tab-macos 1a85669 实证，
     active tap 会拖慢鼠标）。始终常驻但空闲零功耗（无触摸即无回调）。
   - 事件处理：CGEvent → NSEvent(eventWithCGEvent:) → allTouches()；过滤 began/moved 触点
     （忽略 stationary 防掌压误判），按 identity 记录 startPositions；
     全部触点 ended/cancelled 时重置。
   - 触发：activeTouches 数量 3–4 且触点质心相对起始位置纵向位移 ≥0.12（归一化，取绝对值——
     下滑误触发仅一次廉价探测，零副作用）→ 触发一次（单手势去重）→ 主队列回调 onSwipeUp。
   - onSwipeUp → MissionControlDetector.armBurstFromKey()（既有）：arm 90ms burst + 立即探测。
2. **激活即判**（已实现）：layer 出现即置 pending 豁免稳定性双轮，激活延迟 = 检测 + 0.2s。
3. **悬停红点即时与防丢**（已实现 + 微调）：悬停命中纯本地缓存（getThumbnailAtForHover，
   缓存过期走后台异步刷新，鼠标路径零 AX 遍历）；邻近命中范围 16pt→24pt 降低快速移动灭点率。
4. **降级链**：CGEventTap 创建失败（辅助功能缺失）→ 键盘 F3/⌃↑ 直连 + 空间切换通知 + 兜底轮询（动态间隔），零功能风险。

## [S3] Out of Scope
- 不改变 MC 检测的激活判定语义（除豁免稳定性双轮）。
- 不处理 Universal Control 下 NSTouch.normalizedPosition 抛 ObjC 异常的场景（单机无 UC）。
- 不动剪贴板/截图等其它模块。

## Tasks
- [ ] T1: 重写 ThreeFingerSwipeDetector 为 CGEventTap 手势检测 — acceptance: 编译 0 错 0 警；
      启动日志确认 tap 创建；三指上滑触发日志 "3-finger vertical swipe detected"（covers: S2.1/S2.4）
- [ ] T2: 邻近命中范围 16→24pt — acceptance: 编译通过；快速移动红点灭点率下降（用户复验）（covers: S2.3）
- [ ] T3: build.sh 九道门禁全绿 + 新版本启动 — acceptance: ./build.sh 0 失败（covers: S2）
