---
feature: edgedock-interaction-v2
status: delivered
updated: 2026-09-17
branch: task/edgedock-v2
commits: d1bfd52..<head>
---

# EdgeDock 交互重构 v2：每窗独立线条 + fn 预览 / 单击锁定

## Report

**What was built** — EdgeDock 静止态从「磨砂条」改为**每窗独立彩色线条**：吸附成功立刻出线，不再变形、不再 2s 收拢。hover 分层：无 fn 只亮线条；按住 fn+悬停才 peek，松开 fn 或离开线条则缩回。单击=peek+锁定（灰线），再点灰线=再次吸附。移除 ⌃⌥ 钉住热键。配色改为**一应用一色**。MC/Dock 唤出与拖离边缘彻底解除保持不变；小米互联策略与 hideWindow settle 未触碰。

**Verification** — `./build.sh` 九道门禁全绿（含改写后的 EdgeDockColorIndexTests：一应用一色 + 最小空位）；SelfTest 82/0、UIProbe 通过。待李工实机验收。

**Journey log**
- 旧 `showLineStrip` 在条带活跃时故意 deferred 新窗口（防重排）；v2 线条常驻后必须允许超集重建，否则新吸附窗不显示。
- 点击锁定必须「先 isLocked 再 peek」（对齐 `peekAndLockWindow`）：若先 peek 再 lock，旧 `lockSession` 会 cancel 正在进行的 peek 动画，窗口停在屏外。
- 基线 d1bfd52 已无 `docs/INTERACTIONS.md` / `CHANGELOG.md`，交互说明以本 spec 为源。
- **误 peek（2026-09-17 用户实机）**：overlay 层级高于普通应用窗，呼出窗贴死屏幕边缘会盖住线条；用户点呼出窗近边缘处会打到 overlay 上的邻窗 lineView → 「点了 A、B 自己跑出来」。修复：peek 内缩 40px 让开线条条；单击/MC 呼出互斥（先收回其它锁定窗）；MC 期间也处理 flagsChanged 防 fn 粘住。

## [S1] Problem

现有 EdgeDock 静止态是**磨砂条**：吸附成功后彩线在约 0.75s 内变形为一根聚合磨砂条，点条才展开多条彩色线；空闲 2s 再收拢回磨砂条。悬停线条**无需任何修饰键**即 peek。这带来三类问题：

1. **可发现性差**：用户看不出「有几扇窗吸在同一边、各是谁」，必须先点条再看线。
2. **误触频繁**：扫过边缘就弹窗，fn/无修饰键无区分。
3. **单击语义过重**：点线=彻底解除吸附（restore），与「看一眼」意图错位；锁定依赖 ⌃⌥ 热键，与点击心智割裂。

## [S2] Design

### S2.1 交互总表（李工 2026-09-16 定稿）

| 动作 | 行为 |
|---|---|
| 拖到屏幕左右边缘吸附 | **不变**（performDock / hideWindow / 小米互联策略全保留） |
| 吸附成功静止态 | **立刻**显示该窗独立彩色线条；**不再有磨砂条**，不再延时变形，不再 auto-collapse |
| 同边多窗 | 各一条线，上下堆叠（现有 lineHeight 58 / gap 4 布局保留） |
| 悬停线条（**无 fn**） | 仅线条自身视觉反馈（加宽 8→10、图标/名称浮出）；**不 peek 窗口** |
| **按住 fn** + 悬停线条 | peek 窗口（贴边完全可见 + 同色描边）；**不锁定** |
| fn+悬停期间 **松开 fn**（鼠标仍在线上） | **立即** unpeek 缩回（不留 0.18s 宽限） |
| fn+悬停期间鼠标离开线条 | 0.18s 后 unpeek 缩回（沿用 peekLeaveTimer） |
| **单击**线条（未锁定） | peek + **锁定**：窗口停在呼出态；线条变灰；离开线条**不**自动缩回 |
| **单击**灰色线（已锁定呼出中） | **再次吸附**：窗口隐藏回边缘；解锁；线条恢复彩色 |
| 呼出/锁定中拖窗口离开屏幕边缘（>40px） | **彻底解除吸附**（沿用现有 drag-unlock；需再次拖到边缘才吸附） |
| 菜单栏 / Dock 图标 / 调度中心(MC) 点已吸附窗口 | 自动 peek+锁定（**保留** `peekAndLockWindow` / `handleDockApplicationClick`） |
| ⌃⌥ 钉住热键 | **移除**（锁定入口收敛为「单击线条」与「MC/Dock 唤出」两条） |

### S2.2 状态模型

会话态沿用 `EdgeDockSession`：

- `isSnapped`：是否仍归属某条边（吸附会话）。
- `isPeeking`：窗口当前可见（peek 或锁定呼出）。
- `isLocked`：呼出后不自动缩回；线条灰态。

**锁定 ≠ 解除吸附。** 点击锁定后会话仍在 `sessions` 且 `isSnapped=true`；再点灰线只是 `hideWindow` + 解锁，不 `performUndock`。

`lockedSessionIDs` / `lockOrder` 保留（MC 与 Dock 唤出仍用）。

### S2.3 线条视觉

| 状态 | 线条 |
|---|---|
| 已吸附（未呼出） | 本色（该 App 配色），宽 8 |
| 未锁定 hover | 本色，宽 10 + 发光；App 图标与名称浮出 |
| fn+hover peek 中 | 同上 + 窗口贴边可见 + 3pt 同色描边 |
| 锁定呼出中 | **灰**（`white 0.15` + 锁图标）；不再响应 hover peek |

灰态判定：**仅** `entry.isLocked == true`。其它仍吸附的窗口保持本色。

### S2.4 一应用一色（改动 `EdgeDockColorIndex`）

旧契约：同边缘**会话**索引唯一（P1-9）。
新契约：同边缘**应用**索引唯一——同一 `bundleID` 的多个窗口共用一色；不同 App 取最小未占用索引。

```swift
/// - Parameters:
///   - used: 同边缘上「其它应用」已占用的索引
///   - existingIndexForBundle: 同边缘同 bundle 已有色时直接复用
static func next(used: Set<Int>, existingIndexForBundle: Int?) -> Int {
  if let existingIndexForBundle { return existingIndexForBundle }
  var index = 0
  while used.contains(index) { index += 1 }
  return index
}
```

门禁 3 与 `EdgeDockColorIndexTests` 同步改写为应用级唯一 + 最小空位回收。

### S2.5 fn 检测

- `NSEvent.ModifierFlags.function`（`.function`）表示 fn 按下。
- 现有全局 monitor 已含 `.flagsChanged`，改为：
  - **fn 按下**且当前 hover 在未锁定线上 → `peekWindow`
  - **fn 松开**且当前有 `peekedSessionID` 且该会话**非 locked** → 立即 `unpeekWindow`
- hover 进入线条时读取 `NSEvent.modifierFlags.contains(.function)` 决定是否 peek。
- 锁定会话不参与 fn 预览/缩回（点击已呼出的语义优先）。

### S2.6 删除/退役的旧路径

| 项 | 处理 |
|---|---|
| `showDockAnimation`（彩线→磨砂条） | 吸附成功改走 `showLineStrip` 直出；可保留短淡入动画 |
| `Mode.bar` / `showBar` / `hideBar` / `collapseToBar` / barClickTap | 不再被调用；overlay 只有 `hidden` / `lineStrip` |
| `autoHideTimer` 2s 收拢 | 移除（线条是静止态） |
| `handleBarClicked` | 移除接线 |
| `handleFlagsChanged` 的 ⌃⌥ 锁定 | 删除；`toggleLock` 不再由热键触发 |
| 点击未锁定线 → `performUndock` | **改**为 peek+锁定（见 S2.1） |

### S2.7 必须保持不变的红线

1. **小米互联**（`EdgeDockWindowCompatibility`）：peek=jump、hide=directVisual、restore=jump，门禁 1 保持通过。
2. **hideWindow 三步隐藏 + settle 重试**、跨屏 `WindowBackingScale`、`hasShadow=false`。
3. **持久化 schema**：`EdgeDockPersistedSession` 新增字段必须 Optional；旧记录可解码（门禁 4）。
4. **能耗**：不新增常驻 Timer/EventTap；去掉 autoHideTimer 只降不升。
5. **文件边界**：只动 `Toolbox/EdgeDock/**`、`Tests/EdgeDockColorIndexTests.swift`、`docs/INTERACTIONS.md`、本 spec；`EdgeDockCoordinator` 属共享热点但本任务主责方，改动集中在交互层，不碰 hide/settle/迁移策略。
6. 不改主版本号；不新增 `as!` / `try!` / `fatalError`（coder unavailable 除外）。

### S2.8 边界行为

| 场景 | 期望 |
|---|---|
| fn+hover A，不松 fn 移到线 B | A 立即隐藏，B peek |
| 锁定 A 可见时，fn+hover B | B peek 叠在 A 上；A 保持锁定可见 |
| 锁定 A 后再单击 A 灰线 | A 缩回边缘并解锁，线变回本色 |
| 锁定 A 后拖 A 离边 >40px | 彻底 undock（线消失；其它线不动） |
| 全部解除吸附 | overlay `hideOverlay` |
| 1x 外接屏吸附/peek | 线条与描边不发虚（`WindowBackingScale.apply`） |
| 应用退出 / 睡眠唤醒 / 显示器热插拔 | 沿用现有 cleanup / suspend-resume / reconcile |

## [S3] Out of Scope

- 不新增四分格、键盘快照键、长按手势。
- 不改窗口排列（顶部 Snap）、Mission Control 交通灯、剪切板、截图。
- 不做 EdgeDockCoordinator 大拆分（C-6 另卡）。
- 不改 `ignoredBundleIDs`（访达仍不吸附）。
- 不做磨砂条的「可选保留」开关——直接退役。

## Tasks

- [ ] T1: `EdgeDockColorIndex` 改为一应用一色，并改写门禁用例 — acceptance: 同 bundle 复用索引；不同 App 最小空位；`build.sh` 门禁 3 全绿 (covers: S2.4)
- [ ] T2: Overlay 退役 bar 模式，吸附成功直出线条条；移除 auto-collapse — acceptance: 新吸附立刻出现独立彩线，无磨砂条/无 2s 收拢；同边多窗各一条 (covers: S2.1 S2.3 S2.6; depends: T1)
- [ ] T3: hover 分层：无 fn 仅视觉反馈；fn+hover 才 peek；fn 松开立即缩回；离开 0.18s 缩回 — acceptance: 实机：无 fn 扫过不弹窗；按住 fn 悬停弹出；中途松 fn 立即收回 (covers: S2.1 S2.5)
- [ ] T4: 单击=peek+锁定（灰线）；再点灰线=再次吸附；移除 ⌃⌥ 锁定热键 — acceptance: 点线呼出且离开不收回、线变灰；再点缩回恢复彩色；⌃⌥ 无效 (covers: S2.1 S2.2 S2.3 S2.6; depends: T2 T3)
- [ ] T5: 保持 MC/Dock/菜单栏唤出与拖离解锁路径 — acceptance: MC 点吸附窗仍 peek+锁定；拖离 >40px 彻底 undock；build 门禁 1 不变 (covers: S2.1 S2.7 S2.8; depends: T4)
- [ ] T6: 文档与交付 — acceptance: `docs/INTERACTIONS.md` EdgeDock 节改写为 v2 交互；CHANGELOG 一行；`./build.sh` 全绿；装机启动 (covers: S2.1 S2.7; depends: T5)
