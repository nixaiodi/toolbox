# 调度中心Pro — 项目约定（宪法）

> 本文件是本项目的最高约定，任何智能体（含并行与跨设备实例）改动前必须遵守。
> 配套：`AGENTS.md`（智能体入口与避坑速查）、`项目进度.md`（当前进度与功能总览）。`归档/`、`安装包/`、`软件网站/` 只在本地维护，不入库。
> 当前基线：**v3.0**（源 `源码/Toolbox/Info.plist`）。

---

## 1. 构建与发布流程

### 1.1 构建 = 唯一入口

```bash
./build.sh          # 全部门禁 + 编译 + 签名
./build.sh run      # 构建后启动
```

`./build.sh` 依次执行 **全部二十九道门禁**（26 项纯逻辑 + 截图 SelfTest + 截图 UI 探针 + 全量 `-O` 编译），任一失败即中断：

0. 共用服务引用计数租约（`SharedServiceLeaseRegistry`）
0a. 剪贴板与截图共用定时清理策略（`RetentionCleanupPolicy`）
0b. 剪贴板安全过滤与内容分类（`ClipboardFilterPolicy`）
0c. 剪贴板低功耗阶梯退避策略（`ClipboardPollingPolicy`）
0d. 晾衣绳 Pin 分区与容量淘汰几何（`ClotheslineLayoutPolicy`）
0e. 剪贴板双击直贴动作策略（`ClipboardPastePolicy`）
0f. 截图本地 OCR 语言锁定与排版（`ScreenshotOCRPolicy`）
0g. 截图本地英译中英文过滤与段落聚合（`ScreenshotTranslatePolicy`）
1. 小米互联兼容性（`EdgeDockWindowCompatibility` + 回归用例）
2. AX 值安全提取（`AXValueHelpers`）
3. 配色索引分配（`EdgeDockColorIndex`）
4. EdgeDock 贴边命中几何（`EdgeDockStripGeometry`：1pt 命中条纵向映射）
5. EdgeDock 激活召回门禁（`EdgeDockActivationGate`：自激活回声不召回同应用其它吸附窗）
6. EdgeDock 单窗关闭存活校验（`EdgeDockSessionLivenessPolicy`：不误杀跨 Space/屏外/最小化活窗）
6b. EdgeDock 悬浮球与气泡几何契约（`EdgeDockOrbPolicy`：多屏拼接禁止半贴边、系统 Dock 防震荡、锚点落位、气泡锚定）
7. EdgeDock 覆盖窗层级（`EdgeDockWindowLevels`：全部 >19，避开 MC 的 2–19 判据）
8. 持久化 schema 兼容（旧记录必须可解码）
9. 窗口策略（屏外救援落点 `WindowVisibilityPolicy`）
10. MC 关窗匹配（`WindowCloseMatchPolicy`）
11. 外接屏 DDC 封包（`ExternalDisplayDDCPacket`）
12. MC 覆盖窗裸 ID 数组桥接（`MCOverlayWindowPolicy`）
13. MC 悬停胶囊策略（`MissionControlBadgePolicy`）
14. MC 关窗 Metal 特效契约（`MCExitEffectPolicy`）
15. 滚轮方向反转与 85ms 回弹去抖策略（`ScrollFlipPolicy`）
16. 滚轮两段式手势相位序列（`ScrollGesturePhase`）
17. 滚轮平滑与两段惯性引擎（`ScrollSmoothingEngine`）
18. 截图 SelfTest（89 条用例）
19. 截图 UI 探针
20. 全量 `-O` 编译（**0 错误 0 警告**）

新增纯逻辑模块时同步加一道门禁（照 `build.sh` 现有模板，6 行）。

### 1.2 版本号（唯一真源 = `源码/Toolbox/Info.plist`）

- `CFBundleShortVersionString` 主版本号本体 = **2.1.2**；源文件未经李工明确允许禁止修改。
- `CFBundleVersion` = 打包时间戳 `mmddhhmm`，**由 `build.sh` 每次打包自动盖章**，不得手改；源文件里的是占位。
- **版本标签规范（2026-09-16 李工裁定）**：`build.sh` 打包时按分支把标签盖进**产物内副本**的 `CFBundleShortVersionString`（源文件不回写）：
  - **主线**（main 分支打包）：`版本号.日期Z` → 例：`2.1.2.1126Z`（日期取打包日 `mmdd`）
  - **支线**（`task/*` 等分支打包）：`版本号.日期beta` → 例：`2.1.2.1126beta`
  - 支线合并回 main 后，下次打包自动升级为主线标签。
- 文档里不再重复写死版本号（历史上因此产生过三处漂移）；需要时读**产物内** `Info.plist`。

### 1.3 提交与同步政策

- 每个任务完成后立即 commit，**一任务一 commit**，格式：`[任务号] 一句话变更`（修复类可加 `[任务号-补]`）。
- 提交信息要写：改了什么、为什么、验证方式（门禁结果，非 Mac 写明「待回 Mac 验收」）；**变更记账就在这里**，不再维护单独的 CHANGELOG。
- **推送与备份**：
  - 主远端为东京私服 `tokyo`（`ssh://ubuntu@43.133.3.183/home/ubuntu/git/toolbox.git`）。
  - 跨设备/非 Mac 智能体**只允许推送 `task/<任务号>` 分支**，严禁直接推送 `main`。
  - 合入 `main` 必须在 Mac 上跑通 `./build.sh` 全绿与真机验收后进行；推 `tokyo main` 会自动同步纯文件镜像到网盘 `/home/ubuntu/网盘/调度中心Pro/`；严禁直接在网盘目录手动修改文件或放置 `.git`。
  - 如需同步至 GitHub 私有仓库 `nixaiodi/toolbox`（`origin`），同样必须 `./build.sh` 全绿；不改主版本号。

---

## 2. 并行开发规范（2026-09-10 起生效）

1. **一任务 = 一智能体 = 一分支 = 一 worktree**
   ```bash
   git worktree add .worktrees/<任务号> -b task/<任务号>
   ```
   不在 `main` 上直接开发；完成后回主工作区合并（`--no-ff` 便于回溯），再删除 worktree。
2. **只动任务卡列出的文件**（归属见 `AGENTS.md` 第 4 节）。跨模块改动必须单独立卡，不夹带。
3. **共享文件改动前必须在任务卡写明**：`build.sh`、`源码/Toolbox/Info.plist`、`源码/Toolbox/App/AppDelegate.swift`、`源码/Toolbox/EdgeDock/EdgeDockCoordinator.swift`、`源码/Toolbox/Utils/**`。
4. **接口冻结**：`源码/Toolbox/Utils` 下的公共工具（`AXValueHelpers`/`WindowBackingScale` 等）改接口必须同步全部使用方，并在提交信息里列出。
5. **门禁是硬门槛**：自己的分支上必须 `./build.sh` 全绿才能合并；合并后主工作区再跑一次。
6. **不留下半成品**：未完成的工作要么提交到自己分支，要么 `git worktree remove` 丢弃，不要留在主工作区。
7. **任务状态回报**：开始/结束时向李工回报对应任务的状态，避免多个智能体重复领同一任务。

---

## 3. 全局红线（违反即任务失败）

| # | 红线 | 具体含义 |
|---|---|---|
| R1 | **能耗只降不升** | 禁止新增无节制的常驻 Timer / 常驻 EventTap / 常驻轮询；新增定时器必须有 `invalidate` 路径与启停条件；交互期轮询（拖拽 30ms / hover 100ms）是现有上限标准。**例外准入（2026-12-08）**：剪贴板（晾衣绳版）开启态可运行纯公开 `NSPasteboard.changeCount` 混合感知（切应用事件补查 + 活跃期 `0.8s` / `0.4s` leeway → 轻闲置 `3.0s` → 深度闲置/锁屏/息屏停表）；模块关闭即彻底停表释放、**0 驻留**；共用服务采用引用计数租约，无活跃依赖方即释放 |
| R2 | **改动隔离** | 只动任务卡列出的模块及其直接 UI；禁止顺手重构；禁止在修复任务里夹带功能改动 |
| R3 | **小米互联兼容策略** | `com.xiaomi.hyperConnect` 的 peek/hide/restore 策略不得绕过，门禁必须保持通过 |
| R4 | **不新增系统权限** | 现有权限集（辅助功能 + 屏幕录制）是上限，禁止新增任何 Info.plist 权限键 |
| R5 | **不改变冻结交互** | 第 5 节常量表所列的触发方式与操作节奏不得改变；优化只能加反馈、加引导、修 bug。确需改动须在任务卡标注「⚠️ 交互变更，需李工批准」 |
| R6 | **版本号政策** | 主版本号源文件不动；产物内标签（Z/beta，见 §1.2）与 `CFBundleVersion` 由 build.sh 盖章；改主版本号本体必须先征得李工同意 |
| R7 | **私有 API 纪律**（2026-09-20 修订，李工批准） | 允许新增私有 API 使用点，**前提是同时满足全部四条**：① 无公开等价物（有公开路径则禁止）；② 启动时运行时探测三件套（类存在/方法存在/类型编码匹配），任一失败不启用；③ 失败自动回退公开 API 路径；④ 触碰点收敛单一文件并注明「macOS 大版本升级需回归」。现有 `@_silgen_name` 三件套（`CGSMainConnectionID` / `CGSSetWindowAlpha` / `_AXUIElementGetWindow`）只许收敛封装。新增适用点：`ScrollDeviceClassifier.swift`（`dlopen`+`dlsym` 运行时探测 `CGEventCopyIOHIDEvent` / `IOHIDEventGetSenderID`，失败回退公开 `isContinuous` 字段；macOS 大版本升级需回归）；`SystemTemperatureReader.swift`（`dlopen`+`dlsym` 运行时探测 `IOHIDEventSystemClient` 6 符号读取 Apple Silicon `tdie` 最高温，失败自动隐藏温度项；macOS 大版本升级需回归） |
| R8 | **编码规范** | AX 写入必须检查返回值；禁止新增 `as!`（用 `as?` + 兜底）与 `try!`/`fatalError`；用户可见文案一律纯中文；`Logger` 分级沿用现有约定 |

> 当前债务基线（2026-09-10 全库扫描）：`try!` 0 处；`as!` 1 处（`ToolbarIcons.swift:73` 的 `path.copy()`，类型上不可能失败）；`fatalError` 9 处，全部是 `@available(*, unavailable) required init?(coder:)` 的标准写法。

---

## 4. 完成定义（DoD）

1. `./build.sh` 全绿（含十二道门禁，0 警告）。
2. 任务卡验收标准逐条满足，**每条都有证据**（命令输出 / 日志 / 真机现象描述）。
3. 涉及交互链路的任务：对照第 5 节常量表逐条回归。
4. 无新增 `as!` / `try!` / `fatalError` / 权限键 / 私有 API 使用点 / 硬编码版本号文案。
5. 新增源文件无需登记（`build.sh` 已改为 `find` 动态收集）；新增纯逻辑模块要加门禁。
6. 记账：提交信息写清改动与验证；必要时在本地 `文档/决策记录/` 补一篇踩坑记录（不入库）。

---

## 5. 关键常量与行为基线（改动需在任务卡说明理由）

| 项 | 值 | 位置 |
|---|---|---|
| 边缘感应区 / 磁吸就绪距离 | 60pt / 5pt | `EdgeDockCoordinator` |
| 标题栏判定高度 / 拖离解锁距离 | 60pt / 40pt（按窗口实际位移判定） | `EdgeDockCoordinator` |
| 深隐藏偏移 / 隐藏透明度 | 20000px / alpha 0.01 | `EdgeDockCoordinator` |
| 隐藏贴边 settle 重试 | 首轮 0.1s，之后 0.3 / 0.6 / 1.0s | `EdgeDockCoordinator` |
| 解除吸附滑入动画 | 0.4s，起点 = 屏幕边缘 +300pt | `EdgeDockCoordinator` |
| EdgeDock 覆盖窗层级 | 21 / 22（**必须 > 19**，避开 MC 的 2–19 覆盖窗判据） | `EdgeDockWindowLevels`（EDGE-MC-1） |
| 吸附 overlay 宽度 / 磨砂条宽度 / 贴边命中条宽度 | 40pt / 8pt / **1pt**（必须紧贴屏幕边缘，40pt×屏高的不可见区域不接收鼠标） | `EdgeDockView` / `EdgeDockStripGeometry`（EDGE-HIT-1） |
| 自动隐藏延时 / peek 收回延时 | 2.0s / 0.18s（挂 `.common` modes） | `EdgeDockCoordinator` / `EdgeDockSession` |
| 屏外救援观察窗 | 显示变化后 +0.3 / 1 / 2 / 4 / 7s | `EdgeDockCoordinator` |
| MC 激活稳定阈值 / WM 兜底轮询 | 0.35s / 1.0s（空间切换 burst 90ms） | `MissionControlDetector`（2026-09-18 能耗审查放缓，激活走 P-8 空间通知 burst，延迟不变） |
| 权限轮询间隔 | 5.0s（授权后自停；无权限依赖模块开启时自停） | `AccessibilityService` |
| 剪贴板监测阶梯 | 活跃 0.8s（leeway 0.4s）→ 闲置 25s 退避 3.0s → 90s/锁屏/休眠停表；切应用即查 | `ClipboardPollingPolicy` / `ClipboardMonitor` |

---

## 6. 踩坑记录规范（`文档/决策记录/`，随私有仓库同步网盘）

- **触发条件**（满足其一即必须写）：排查超过半小时；症状与根因相距甚远；未来极易重犯；结论推翻了旧认知。
- **命名与位置**：`文档/决策记录/YYYY-MM-DD-一句话标题.md`，一坑一文，不合并、不省略；模板见该目录 `README.md`。
- **必含要素**：症状 / 实机证据（日志、数据）/ 根因 / 修复决策 / 验证数据 / **沉淀的通用规则**（最重要）。
- **时机**：修复验证通过的当天写，宁可简短。

---

## 7. 文档随私有仓同步、永不进 App 包

`build.sh` 只编译 `源码/Toolbox/` 下的 `.swift`，所有 Markdown 都不影响产物与体积；`文档/`、`项目进度.md` 与开发规则随东京私有仓入库并镜像至网盘供多智能体查阅，`安装包/`、`归档/`、`软件网站/` 只在本地维护。
分工：**代码注释解释"怎么做"，决策记录解释"为什么绝不能换一种做法"**。
