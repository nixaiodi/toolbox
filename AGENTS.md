# AGENTS.md — 智能体入口（本仓库）

> 任何智能体（包括并行运行与跨设备的多个实例）动手前，按顺序读：
> **本文件 → `PROJECT_CONVENTIONS.md`（宪法） → `项目进度.md`**。
> 冲突时优先级：宪法 > 本文件。
> 当前基线：**v3.0**（源 `源码/Toolbox/Info.plist`）；更早版本以产物内 Info.plist 为准。
> **MC 红点/快捷键基准 = v2.1.2（李工 2026-09-23：完美解决版）**。
> 本仓库入库源码、开发规则、`项目进度.md` 与 `文档/`（决策记录）；`安装包/`、`归档/`、`软件网站/` 等大文件/过程产物只在本地维护，不入库。

---

## 1. 这是什么

macOS 菜单栏工具「工具箱」。纯本地、事件驱动、极低能耗是核心设计目标。

| 模块 | 位置 | 说明 |
|---|---|---|
| EdgeDock 边缘吸附 | `源码/Toolbox/EdgeDock/` | 招牌功能：拖到屏幕边缘隐藏成线、悬停预览、点击取回、⌃⌥ 钉住、热插拔迁移 |
| Mission Control 增强 | `源码/Toolbox/Core/MissionControlDetector` 等 | 悬停缩略图关闭/最小化/最大化，⌘Q/⌘W |
| 截图（原「轻截图」并入） | `源码/Toolbox/Screenshot/` | 区域/贴图 + 标注 + 剪贴板导出，最大子系统 |
| 清理模式 | `源码/Toolbox/Core/CleaningModeController` | 锁键盘，长按 ⌘L 解锁 |
| 外接屏息屏 | `源码/Toolbox/Core/ExternalDisplay*.swift` | DDC 硬件息屏 + 全黑遮罩兜底 |
| 鼠标滚轮反转 | `源码/Toolbox/Core/ScrollWheelFlipper.swift` 等 | 独立线程仅滚轮 Tap + IOHID 硬件归因区分触控板 + 两段惯性平滑 |
| 剪贴板（晾衣绳） | `源码/Toolbox/Clipboard/` | `tendedero` 晾衣绳视觉 + 快捷键呼出 + 低唤醒 `changeCount` + 关闭零驻留 |
| 系统监控 / 卸载 / 磁盘分析 | `源码/Toolbox/SystemMonitor/` | 状态栏单图标合一读数、M 芯片最高温度、悬停关闭进程、软件卸载与 APFS 磁盘分析 |
| 共用服务租约 | `源码/Toolbox/Core/SharedServiceLeaseRegistry.swift` | 统一管理共用底座引用计数，无活跃依赖方立即停机 |

> **剪贴板模块演进说明（2026-12-08）**：2026-10-19 曾因旧版私有 API 推送桥损坏读取通道与高频轮询耗电整删旧版；现已基于 `alejandrobujan/tendedero` 的纯公开 API + 晾衣绳设计重新立项上线，禁止使用任何私有 API，且引入「活跃期宽容度 + 闲置阶梯退避 + 锁屏停表」及「关闭即零驻留」与「共用服务引用计数」机制。

> **模块演进说明（2026-12-08，`SCROLL-PURE-1`）**：旧版滚轮模块曾于 2026-11-12 移除；现已基于全新架构重新上线正式版——采用独立专用线程 `CGEventTap`（仅监听 `scrollWheel`）、`IOHID` 硬件归因彻底隔离鼠标与触控板、仅滚动期运行的 `CADisplayLink` 两段惯性平滑引擎及物理回弹去抖状态机，底部保留独立「翻转滚轮」开关可随时切回。

目标环境：Apple Silicon / macOS 14.2+ / Xcode Command Line Tools（无 Xcode 工程，`swiftc` 直编）。

---

## 2. 构建与门禁（唯一入口）

```bash
./build.sh          # 构建 + 全部门禁 + 签名 → 安装包/当前版本/工具箱.app
./build.sh run      # 构建后顺便启动
```

`./build.sh` 依次跑门禁（纯逻辑 + 截图 SelfTest/UIProbe + 全量 `-O` 编译 0 错 0 警），任一失败即中断。

**提交前必须 `./build.sh` 全绿。** 新增纯逻辑模块时，同步加一个门禁（照 `build.sh` 里现成的模板写）。测试源在 `源码/Tests/`。

---

## 3. 多设备与多智能体协作流程（东京私服 + 网盘镜像）

> **唯一代码真源** = 东京服务器 Git 仓库 `ssh://ubuntu@43.133.3.183/home/ubuntu/git/toolbox.git`（本机 remote 名 `tokyo`）。
> **网盘只读镜像** = `/home/ubuntu/网盘/调度中心Pro/`（网页 `https://43.133.3.183/drive/`），每次 `main` 推向 `tokyo` 后自动同步。
> - **严禁直接在网盘目录 `/home/ubuntu/网盘/调度中心Pro/` 里改文件或放 `.git`**（下次推 `main` 会覆盖，且网盘同步 `.git` 易损坏仓库）。
> - **服务端不编译、不打包**：macOS `swiftc` 构建、全套门禁与真机测试只能在李工本机 Mac 上执行。

```bash
# A) 只看进度 / 读源码（任意设备 / 服务器智能体）：
#    直接读网盘 /home/ubuntu/网盘/调度中心Pro/ 下的：
#    AGENTS.md → PROJECT_CONVENTIONS.md → 项目进度.md → 文档/决策记录/ → 源码/

# B) 需要改代码（任意设备 / 智能体）：
# 1) 从 tokyo 拉最新主线，并单独开一条任务分支（禁止直接在 main 上开发提交）
git fetch tokyo
git checkout -b task/<任务号> tokyo/main
#    本机 Mac 并行开发也可用 worktree：
#    git worktree add .worktrees/<任务号> -b task/<任务号>

# 2) 只改任务卡列出的文件；需要跨模块改动时先停下来说明，不要顺手重构
# 3) 本机 Mac：跑 ./build.sh 全绿 + ./build.sh run 真机验收；
#    非 Mac 环境（如 Linux 服务器）：严禁伪造验证结果，必须明确写「待回 Mac 编译验收」
# 4) 提交（每任务一个 commit）并推到自己的任务分支：
git commit -m "[任务号] 一句话变更"
git push tokyo task/<任务号>

# 5) 最终合入主线（仅在 Mac 上验收通过后执行）：
#    更新 项目进度.md（必要时补 文档/决策记录/）→ 合并回 main →
#    git push tokyo main（自动刷新网盘展示目录）→ 删除已合并的 task/* 分支
```

规则：
- **一个任务只动归属模块的文件**（见第 4 节）；跨模块改动必须单独立卡。
- **共享文件**（下列）改动前必须在任务卡里写明：
  `build.sh`、`源码/Toolbox/Info.plist`、`源码/Toolbox/App/AppDelegate.swift`、`源码/Toolbox/EdgeDock/EdgeDockCoordinator.swift`。
- **严禁未通过 Mac `./build.sh` 验收就向 `tokyo/main` 推送**；非 Mac 智能体一律只推 `task/<任务号>` 分支并向李工汇报待验收。
- 未完成的实验不要留在工作区：要么提交到自己的分支，要么丢弃。
- 不要改主版本号 `CFBundleShortVersionString`；如同时需同步 GitHub 历史备份（`origin`），必须在本地 `./build.sh` 全绿后按李工指示执行。
- **多智能体必须错开模型**（李工 2026-09-28 指令）：同一团队里各角色（产品/开发/测试/评审）**不得全部使用同一个模型**——同一模型并发极易触发限流超限，导致成员启动失败或中途断掉。建团队时逐个指定不同 provider/model，并在任务卡里记下各角色所用模型。

---

## 4. 文件归属（防止并行冲突）

| 归属 | 目录 / 文件 | 备注 |
|---|---|---|
| EdgeDock | `源码/Toolbox/EdgeDock/*` | `EdgeDockCoordinator.swift` 是共享热点 |
| MC 增强 | `源码/Toolbox/Core/{MissionControlDetector,KeyboardInterceptor,WindowHoverTracker,HighlightOverlayManager,DockAXInspector}.swift`、`源码/Toolbox/Core/MissionControlRedDot.swift` | |
| 截图 | `源码/Toolbox/Screenshot/**` | 改几何/渲染必须保持 SelfTest + UIProbe 全绿 |
| 清理模式 | `源码/Toolbox/Core/CleaningModeController.swift`、`源码/Toolbox/Overlay/CleaningMode*` | |
| 外接屏息屏 | `源码/Toolbox/Core/ExternalDisplay*.swift`、`源码/Toolbox/UI/ExternalDisplaySettingsView.swift` | DDC 私有 API 收敛在 `ExternalDisplayDDC.swift`，改 macOS 大版本必须回归 |
| 鼠标滚轮反转 | `源码/Toolbox/Core/Scroll{WheelFlipper,DeviceClassifier,FlipPolicy,GesturePhase,SmoothingEngine}.swift` | IOHID 私有探测收敛在 `ScrollDeviceClassifier.swift`，改 macOS 大版本必须回归 |
| 设置与界面 | `源码/Toolbox/UI/**`、`源码/Toolbox/Services/**`、`源码/Toolbox/Models/**` | 设置项改动要同步 `AppSettings` |
| 通用工具 | `源码/Toolbox/Utils/**` | **共享**：`AXValueHelpers` / `WindowBackingScale` 是全项目依赖 |
| 测试 | `源码/Tests/**` | 一模块一文件，别改别人的用例 |
| 构建脚本 / 入口规范 | 根目录 `build.sh`、`AGENTS.md`、`PROJECT_CONVENTIONS.md` | 共享，改动需在任务卡写明 |

---

## 5. 前人踩过的坑（改动前先看这几条）

1. **小米互联（`com.xiaomi.hyperConnect`）**：peek 只能单次 jump、隐藏只能 directVisual、解除吸附必须单次写最终坐标。绕过即主线程卡死数秒。策略集中在 `EdgeDockWindowCompatibility.swift`，有门禁保护。
2. **CF 类型的 `as!` 不会崩，但会静默返回零值**（`AXValueGetValue` 失败 → `(0,0)`）。一律走 `AXValueHelpers`。
3. **透明覆盖窗必须 `hasShadow = false`**：否则 1x 外接屏可见中性灰硬边阴影。
4. **跨屏后 `layer.contentsScale` 不会自动更新**：必须调 `WindowBackingScale.apply(_:for:)`。
5. **持久化结构新增字段必须 Optional**：否则升级后整份解码失败。
6. **「视觉反馈时长」与「操作确认时长」不要共用常量**（现在分别是 0.22s 与 0.6s）。
7. **真机两块不同缩放比的屏**（内建 2x + Redmi 1x）：改完两块屏都要看。
8. **系统会在显示器变化时搬动窗口**：只能检测 + 拉回（停放台账 + 屏外救援）。
9. **`CFAbsoluteTime` 是类型别名（= Double）**：`CFAbsoluteTime()` 恒为 0.0；计时一律 `CFAbsoluteTimeGetCurrent()`。

---

## 6. 文档地图与流程

| 文件 | 作用 | 何时更新 |
|---|---|---|
| `PROJECT_CONVENTIONS.md` | 宪法：红线、发布流程、并行规范、关键常量 | 出现新约定/新红线时 |
| `AGENTS.md`（本文件） | 智能体入口、多设备协作流程与避坑速查 | 新增全局坑或流程/路径变化时 |
| `项目进度.md` | 当前基线、已上线功能与近期里程碑总览 | 每次功能/修复合并回 `main` 时 |
| `文档/决策记录/` | 踩坑与关键设计决策归档 | 满足踩坑触发条件时当天记录 |

`项目进度.md` 与 `文档/决策记录/` 随私有仓库一起入库并同步到东京网盘，方便多设备与多智能体查阅；`安装包/`、`归档/`、`软件网站/` 只在本地保留，不入库。

完成定义（DoD）：`./build.sh` 全绿 + 验收标准逐条有证据 + 无新增 `as!`/`try!`/`fatalError` + 不新增权限/私有 API 使用点 + 记账（提交信息 + 更新 `项目进度.md` + 必要时的决策记录）。
**⚠ 用户报修/改功能类任务：修完必须在 Mac 上执行 `./build.sh run` 启动新版本交付用户真机测试**——只汇报「已修复」不启动 = 任务未完成（若智能体在非 Mac 环境完成代码编写，则推 `task/*` 分支并明确回报「待回 Mac 编译启动验收」）。

---

## 7. 环境事实

- **主仓库（东京私服）**：`ssh://ubuntu@43.133.3.183/home/ubuntu/git/toolbox.git`（remote `tokyo`）；推送 `main` 自动同步网盘展示目录 `/home/ubuntu/网盘/调度中心Pro/`。
- **历史远端**：GitHub 私有仓库 `nixaiodi/toolbox`（remote `origin`，仅按需同步）。
- 装机：`ditto 安装包/当前版本/工具箱.app /Applications/工具箱.app`；旧包在 `安装包/历史备份/`。
- 运行日志：`~/Library/Logs/Toolbox/debug.log`（Release 只记 INFO 及以上）。
- 权限：辅助功能 + 屏幕录制；换签名身份会丢权限。
- 视觉验证需要真机截图；命令行进程没有屏幕录制权限（TCC 会拒绝）。
