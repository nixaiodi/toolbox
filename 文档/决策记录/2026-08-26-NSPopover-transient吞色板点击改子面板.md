# NSPopover transient 在 macOS 26 吞掉弹层内部点击：色板改自建子面板

日期：2026-08-26 · 模块：Screenshot/UI/ToolbarPanel · 任务卡：F4-8 追加修复

## 症状

颜色二级色板（NSPopover）能弹出、能收起，但**点击里面的颜色切换不生效**——
弹层直接关闭，色值不变（李工实机反馈）。

## 实机证据（合成 CGEvent 真实点击探针，走完整事件管线）

- transient 方案：4/4 轮失败（快/慢点击一致）——弹层被当「外部点击」收起，`colorIndex` 不变；
- 同一按钮 `performClick`（纯 target-action，不经事件管线）100% 成功——接线无误；
- 换 `.applicationDefined`（绕开 transient 关闭机制）后真实点击立即生效——锁定 transient 为嫌犯；
- 另发现：外部修改 popover 窗口层级（为压过覆盖层所必需）后，`performClose` 后 `isShown`
  长时间粘滞为 true，关闭状态机失准。

## 根因

macOS 26 液态玻璃下，NSPopover 的 transient 关闭机制与本项目悬浮窗体系冲突：
色板必须抬到 `screenSaver+2` 才能盖住全屏覆盖层，而 transient 的「内外点击」判定在该层级
组合下把弹层内部的 mouseDown 误判为外部点击——先收弹层、再吞事件，按钮永远收不到完整点击。
症状（点了没反应）与根因（系统控件的关闭监视器）相距甚远，靠「performClick 通、合成点击不通」
的对照探针才定位。

## 修复决策

弃用 NSPopover，改用与工具栏同源、本项目已长期验证可靠的**无铬边框子面板模式**
（`ColorPalettePanel`：`addChildWindow` 挂工具栏窗口下、层级 `screenSaver+2`、随工具栏拖动）：

- 外部点击关闭：自装**展开期限定**的本地点击监视器——show时装、close时拆、teardown兜底拆，
  非常驻（能耗红线①纪律与 P0-9 同源）；点在主钮上放行（由主钮自身开合切换，避免关了又开），
  其余外部点击收起色板且事件继续投递（工具钮等照常响应）；
- 视觉：深空底色 + 发丝描边 + 直角，与工具栏（F4-6 裁定）统一。

## 验证数据

- 合成真实点击压测：slow1/fast2/slow2 三轮全部成功（colorIndex 依次 4→5→4，选中即收起）；
- 李工物理点击实机抓栈：`dotTapped → sendAction → selectColor` 全链路命中；
- ./build.sh 成功（小米兼容门禁 + 截图 SelfTest 门禁全绿）；零新增常驻监视器/定时器。

## 沉淀的通用规则

1. **悬浮工具体系里不要用 NSPopover 承载可点击内容（macOS 26）**：transient 的内外点击
   判定在「高层级覆盖层 + 子窗口」组合下会吞掉内部点击；要弹层就用自建无边框子面板
   （ToolbarPanel/ColorPalettePanel 同源模式）。
2. **不要外部修改 NSPopover 窗口的 level**：其关闭状态机依赖自管层级，外部改动后
   `isShown` 粘滞、行为不可预期。
3. **「控件点了没反应」类问题用双通道探针定位**：`performClick`（纯 action 链）与
   合成 CGEvent（全事件管线）分叉处即根因层——前者通后者断 = 事件路由问题，
   两者都断 = 接线/目标生命周期问题。
4. 自动化 UI 探针必须**单实例运行**（双实例会因热键/窗口焦点互扰产生假失败），
   且合成点击前确认目标窗口已在最终位置（避开开窗动画期）。
