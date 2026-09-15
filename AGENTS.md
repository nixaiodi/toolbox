# AGENTS.md — 智能体入口（本仓库）

> 任何智能体（包括并行运行的多个实例）动手前，按顺序读：
> **本文件 → `PROJECT_CONVENTIONS.md`（宪法）→ `产品优化清单.md`（任务来源）**。
> 冲突时优先级：宪法 > 产品优化清单 > 本文件。
> 当前基线：**v2.0.9**（2026-09-10），以此为起点并行开发；更早的版本与文档已清理，不必追溯。

---

## 1. 这是什么

macOS 菜单栏工具「工具箱」。纯本地、事件驱动、极低能耗是核心设计目标。

| 模块 | 位置 | 说明 |
|---|---|---|
| EdgeDock 边缘吸附 | `Toolbox/EdgeDock/` | 招牌功能：拖到屏幕边缘隐藏成线、悬停预览、点击取回、⌃⌥ 钉住、热插拔迁移 |
| 窗口排列 | `Toolbox/Core/` + `Toolbox/Overlay/` | 拖窗口到屏幕顶部 → 左半屏/全屏/右半屏（120s 内同区段再 Snap 即撤销） |
| Mission Control 增强 | `Toolbox/Core/MissionControlDetector` 等 | 悬停缩略图关闭/最小化/最大化，⌘Q/⌘W |
| 截图（原「轻截图」并入） | `Toolbox/Screenshot/` | 区域/全屏/上次区域/贴图 + 标注 + 历史，最大子系统 |
| 剪切板历史 | `Toolbox/Clipboard/` | ⌥V，全量记录 |
| 清理模式 | `Toolbox/Core/CleaningModeController` | 锁键盘，长按 ⌘L 解锁 |

规模：83 个 Swift 文件 / 约 2.1 万行；测试用例 6 个纯逻辑/兼容性二进制 + 截图 SelfTest（96 条）+ UIProbe。
目标环境：Apple Silicon / macOS 14.2+ / Xcode Command Line Tools（无 Xcode 工程，`swiftc` 直编）。

---

## 2. 构建与门禁（唯一入口）

```bash
./build.sh          # 构建 + 全部门禁 + 签名
./build.sh run      # 构建后顺便启动
```

`./build.sh` 依次跑 **九道门禁**，任一失败即中断（均为秒级）：

| # | 门禁 | 保护的东西 |
|---|---|---|
| 1 | 小米互联兼容性 | 特殊窗口策略不得被绕过（`EdgeDockWindowCompatibility`） |
| 2 | AX 值安全提取 | 类型不符必须返回 nil，不得回退零值（`AXValueHelpers`） |
| 3 | 配色索引分配 | 同边缘索引唯一（`EdgeDockColorIndex`） |
| 4 | 持久化 schema 兼容 | 旧记录必须仍能整份解码（新增字段必须 Optional） |
| 5 | 窗口策略 | 撤销只在同区段生效；屏外救援落点（`WindowVisibilityPolicy`） |
| 6 | 排列条几何 | 绘制与命中检测共用几何，命中区跟随动画 |
| 7 | 截图 SelfTest | 96 条像素/坐标用例 |
| 8 | 截图 UI 探针 | 离屏合成鼠标/滚轮交互 |
| 9 | 全量 `-O` 编译 | 必须 0 错误 0 警告（新增警告即视为未完成） |

**提交前必须 `./build.sh` 全绿。** 新增纯逻辑模块时，同步加一个门禁（照 `build.sh` 里现成的 6 行模板写）。

---

## 3. 一个任务怎么做（并行安全流程）

```bash
# 1) 领任务：产品优化清单.md 里挑一张卡（一卡 = 一个智能体 = 一个分支）
# 2) 建隔离工作区（不要直接在 main 上开发）
git worktree add .worktrees/<任务号> -b task/<任务号>
cd .worktrees/<任务号>

# 3) 只改任务卡列出的文件；需要跨模块改动时先停下来说明，不要顺手重构
# 4) ./build.sh 全绿 + 逐条自检验收标准
# 5) 提交（每任务一个 commit）
git commit -m "[任务号] 一句话变更"
# 6) 回到主工作区合并，并在产品优化清单里更新该卡状态
```

规则：
- **一个任务只动归属模块的文件**（见第 4 节）；跨模块改动必须单独立卡。
- **共享文件**（下列）改动前必须在任务卡里写明，避免两个智能体同时改：
  `build.sh`、`Toolbox/Info.plist`、`Toolbox/App/AppDelegate.swift`、`Toolbox/EdgeDock/EdgeDockCoordinator.swift`。
- 未完成的实验不要留在工作区：要么提交到自己的分支，要么丢弃。
- 不 push（本仓库无远端，单机）；不要改主版本号 `CFBundleShortVersionString`。

---

## 4. 文件归属（防止并行冲突）

| 归属 | 目录 / 文件 | 备注 |
|---|---|---|
| EdgeDock | `Toolbox/EdgeDock/*` | `EdgeDockCoordinator.swift` 是共享热点（2200+ 行，上帝对象，见待办 C-6） |
| 窗口排列 | `Toolbox/Core/WindowArrangement*.swift`、`Toolbox/Overlay/{SnapLayoutGeometry,SnapLayoutsOverlayView,ArrangementOverlayWindow}.swift` | 几何改动必须同时跑第 6 道门禁 |
| MC 增强 | `Toolbox/Core/{MissionControlDetector,KeyboardInterceptor,WindowHoverTracker,HighlightOverlayManager,DockAXInspector}.swift`、`Toolbox/Overlay/Highlight*` | |
| 截图 | `Toolbox/Screenshot/**` | 改几何/渲染必须保持 SelfTest + UIProbe 全绿 |
| 剪切板 | `Toolbox/Clipboard/**` | |
| 清理模式 / 滚轮 | `Toolbox/Core/{CleaningModeController,ScrollWheelFlipper}.swift`、`Toolbox/Overlay/CleaningMode*` | |
| 设置与界面 | `Toolbox/UI/**`、`Toolbox/Services/**`、`Toolbox/Models/**` | 设置项改动要同步 `AppSettings` |
| 通用工具 | `Toolbox/Utils/**` | **共享**：`AXValueHelpers` / `WindowBackingScale` 是全项目依赖，改接口要通知所有使用方 |
| 测试 | `Tests/**` | 一模块一文件，别改别人的用例（除非修改是任务本身） |

---

## 5. 前人踩过的坑（改动前先看这几条）

1. **小米互联（`com.xiaomi.hyperConnect`）**：peek 只能单次 jump、隐藏只能 directVisual、解除吸附必须单次写最终坐标。绕过即主线程卡死数秒。策略集中在 `EdgeDockWindowCompatibility.swift`，有门禁保护。详见 `docs/decisions/2026-08-21-小米互联解除吸附卡死.md`。
2. **CF 类型的 `as!` 不会崩，但会静默返回零值**（`AXValueGetValue` 失败 → `(0,0)`），曾导致窗口匹配失败并错配窗口。一律走 `AXValueHelpers`，不要在业务代码里再写 `as! AXValue`。
3. **透明覆盖窗必须 `hasShadow = false`**：WindowServer 会按窗口 alpha 形状投出中性灰硬边阴影，在 1x 外接屏上是肉眼可见的"毛边"。
4. **跨屏后 `layer.contentsScale` 不会自动更新**：窗口从 2x 屏移到 1x 屏会按 2 倍渲染再缩回 → 发虚。摆窗口到某块屏时必须调 `WindowBackingScale.apply(_:for:)`。
5. **持久化结构新增字段必须 Optional**：合成 `Codable` 对非可选新字段会整份解码失败，而调用方用 `try?` 吞掉 → 静默丢全部状态。
6. **"视觉反馈时长"和"操作确认时长"不要共用一个常量**：曾经两者共用 0.6s，导致动画拖沓且无法单独调（现在分别是 0.22s 与 0.6s）。
7. **真机有两块不同缩放比的屏**（内建 2x + Redmi 1x）：渲染/命中类问题常常只在 1x 屏上暴露，改完要在两块屏上都看一眼。
8. **系统会在显示器变化时搬动窗口**（把窗口还原到它上次在该屏的停放位）。我们无法阻止，只能"检测 + 拉回"（`EdgeDockCoordinator` 的停放台账 + 屏外救援）。
9. **`CFAbsoluteTime` 是类型别名（= Double），不是函数**（2026-09-15）：`CFAbsoluteTime()` 在 Swift 里是 `Double()` = **0.0**，编译不报错但计时恒 0——曾致剪切板热键去重恒拦截（完全失效）与截图性能埋点假 0ms。计时一律用 `CFAbsoluteTimeGetCurrent()`（照 EdgeDock 模块写法）。

---

## 6. 文档地图与流程

| 文件 | 作用 | 何时更新 |
|---|---|---|
| `PROJECT_CONVENTIONS.md` | 宪法：红线、发布流程、并行规范、关键常量 | 出现新约定/新红线时 |
| `产品优化清单.md` | **唯一任务来源**：任务卡 + 状态 | 每个任务开始/结束时更新该卡状态 |
| `AGENTS.md`（本文件） | 智能体入口与避坑速查 | 新增全局坑或流程变化时 |
| `docs/decisions/YYYY-MM-DD-一句话标题.md` | 踩坑记录（为什么绝不能换一种做法） | 每次踩坑立即写（模板见该目录 README） |

完成定义（DoD）：`./build.sh` 全绿 + 验收标准逐条有证据 + 无新增 `as!`/`try!`/`fatalError` + 不新增权限/私有 API 使用点 + 记账（提交信息 + 清单状态 + 必要时的 decisions 记录）。
**⚠ 用户报修/改功能类任务（2026-09-15 追加红线）：修完必须 `./build.sh run` 启动新版本交付用户真机测试**——只汇报"已修复"不启动 = 任务未完成；用户测出的交互/时序类缺陷（如标注丢失、渲染异常）必须由用户在新版本上复验后才算闭环。

---

## 7. 环境事实

- **无 git remote**（单机单点，李工已决策暂不加）；不要执行 push。
- 装机：构建后替换 `/Applications/工具箱.app`（当前已装 v2.0.9/09101119）；旧版本备份在 `备份/`。
- 运行日志：`~/Library/Logs/Toolbox/debug.log`（Release 只记 INFO 及以上，`Logger.debug` 不进日志）。
- 权限：辅助功能 + 屏幕录制（两者齐全才会初始化核心引擎）；换签名身份会丢权限。
- 视觉验证需要真机截图；命令行进程**没有**屏幕录制权限（TCC 会拒绝），截图请由用户在 GUI 侧完成。
