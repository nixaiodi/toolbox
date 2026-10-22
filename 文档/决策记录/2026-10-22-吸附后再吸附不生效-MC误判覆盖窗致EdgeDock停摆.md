# 吸附一个窗口后再吸附不生效 —— EdgeDock 覆盖窗被 MC 检测误判，isMCActive 卡死

- 日期：2026-10-22
- 任务卡：EDGE-MC-1
- 报修人：李工（测试版 2.1.2.1022beta 真机体验）

## 症状

吸附第一个窗口成功；紧接着把第二个窗口拖到边缘，**完全没反应**：
磁吸指示器不出现、线条不变、日志里没有任何 EdgeDock 记录。用户原话：
「我刚刚吸附了一个窗口，再吸附时就不生效了」。

## 实机证据（日志 + 窗口枚举）

1. 17:41:16 吸附 SunBrowser（右边缘）成功。同一毫秒级时间窗内出现：
   ```
   17:41:16.239 | MCDetect | MC 覆盖窗命中（event=815 wid=35733）→ MC 信号
   17:41:16.253 | MCDetect | MC 覆盖窗命中（event=815 wid=35734）→ MC 信号
   ```
2. 用 CGWindowList 枚举本进程窗口，**wid=35733 正是 EdgeDock 新增的贴边 1pt
   命中条窗口**（layer=9，bounds=3629,101,1x58）；35734 是同一时刻创建的另一
   EdgeDock 窗口。即：**EdgeDock 自己的窗口被 MC 检测当成了 MC 覆盖窗**。
3. 17:41:37 用户双击灰线解除吸附（overlay/命中条隐藏）→ 17:41:38.187 又出现
   一次 `MC 覆盖窗命中（event=816 wid=35733）→ MC 信号`，MC 进入「激活待确认」。
4. 随后 3 分钟内日志反复出现：
   ```
   MC absent re-check: not confirmed (surfaceAbsent=true, overlayGone=false) — deactivation cancelled
   ```
   即 surface 已消失，但 `mcOverlayWindowsGone()` 判「还有 MC 覆盖窗」→ 失活被
   无限推迟；直到 17:44:45 才 `MC absent confirmed … → deactivate`。
5. 这段时间 EdgeDock 的 `isMCActive` 一直为 true，`handleNSEvent` 第一道
   `guard !isMCActive else { return }` 把**所有鼠标拖拽事件丢掉**——日志零记录、
   拖拽零反应，与用户复现完全吻合（17:41:38–17:44:45 无任何 EdgeDock 日志）。

## 根因

`MCWindowSignal.mcLayerWindowLevel` 的判据是 **CGWindowLevel ∈ 2...19**
（单屏 MC 覆盖窗实测 19/14/2；Wallpaper 在 Int32.min 不会误入）。
而 EdgeDock 的覆盖窗原本用 `floatingWindow(3) + 2~6`：

| EdgeDock 窗口 | 旧层级 | 落在 2...19？ |
|---|---|---|
| 视觉 overlay | 8 | 是 |
| 贴边 1pt 命中条（EDGE-HIT-1 新增） | 9 | 是 |
| 拖拽磁吸指示器 | 5 | 是 |
| 吸附成功涟漪 | 6 | 是 |
| 呼出胶囊 / 呼出边框 | 3 | 是 |

于是每次吸附/呼出/解除吸附产生窗口创建、层级变化、隐藏事件时，都会命中
`WindowServerEvents` 的「MC 覆盖窗」判据 → 假 MC 信号 → 进 watch list；
`mcOverlayWindowsGone()` 只要 watch list 里还有一个 level 2...19 的窗口就返回
false（**即使它已经 orderOut，CGSGetWindowLevel 仍返回原层级**）→ MC 失活确认
永远被挡 → `isMCActive` 卡死数分钟（本次 187s）→ EdgeDock 拖拽吸附整体停摆。

## 修复

新增 `EdgeDockWindowLevels`（唯一真源），把 EdgeDock 全部覆盖窗层级抬到
**21 / 22（> 19）**：

- overlay 21、命中条 22（保持命中条高于视觉层）、指示器/涟漪/呼出胶囊/边框 21；
- 仍低于主菜单（24）/状态栏（25），不会盖住系统菜单；高于普通窗与 Dock（20）；
- 只改层级，不改任何交互逻辑/几何/时序；
- 门禁 `EdgeDockWindowLevelsTests`（`EDGE_DOCK_WINDOW_LEVELS_OK`）锁定：
  每个登记层级必须 >19 且 <24、命中条必须高于 overlay —— 以后新增窗口
  若落回 2...19 会直接构建失败。

## 验证

- 门禁实跑：`EDGE_DOCK_WINDOW_LEVELS_OK`。
- `./build.sh` 全绿（十二道门禁，0 错误 0 警告）。
- 真机复验判据（交付后由李工点验）：
  - 吸附/呼出/解除吸附时，日志**不再**出现带本次 EdgeDock 窗口 wid 的
    `MC 覆盖窗命中`；
  - 连续吸附 2~3 个窗口，每次都生效；中途点线/解除吸附后立刻再吸附也生效；
  - 若日志仍出现 `MC absent re-check … deactivation cancelled`，检查是否来自
    其它应用的 level 2–19 窗口（本次只清掉我方的污染源）。

## 沉淀的通用规则

1. **底层全局信号判据（层级/事件）必须避开自家覆盖窗**：任何「按窗口层级识别
   别人窗口」的启发式，都要先把自己的窗口层级挪出该区间；否则自家的每次
   show/hide 都会喂给判据，制造假信号并可能把状态机卡死。
2. **状态机的「卡住」往往不是判据错，而是失活条件依赖了不会消失的输入**：
   orderOut 后 CGS 层级不变，watch list 里残留的 wid 会让「overlay gone」永远
   为 false；失活判定应基于「当前屏上可见窗口集合」而不是历史 wid 的层级查询。
3. **日志判据要能一眼定位凶手 wid**：`MC 覆盖窗命中（… wid=…）` + 本进程窗口
   枚举对一下 wid，就能确认是不是自己人。
