# EdgeDock 线条命中区收缩到贴边 1pt

- 日期：2026-10-22
- 任务卡：EDGE-HIT-1
- 报修人：李工（测试版 2.1.2.1021beta 真机体验）

## 症状

窗口吸附成功、隐藏成线以后，「线条」的命中区域远大于可见线条：

- 宽度 40pt（整个 overlay 窗口宽），纵向是整个屏幕高度；
- 鼠标/点击落在远离线条的位置也会算命中，容易误触（真机日志
  `~/Library/Logs/Toolbox/debug.log` 里 16:02–16:16 连续出现
  `Line clicked: peek+lock …` / `Line clicked (locked): re-docking …`，即为误触证据）；
- 诉求：命中宽度改成 1px，「必须紧贴屏幕边缘才可以操作」。

## 根因

`EdgeDockOverlayWindow`（40pt 宽 × 屏高）在 lineStrip 模式里
`ignoresMouseEvents = false`，鼠标事件由整个窗口接收；每条线条的
`EdgeDockLineView` 又是 40pt 宽（含透明留白），所以「线条的命中区」
等于 overlay 窗口本体。视觉上线条只有 8pt 宽、44pt 高，命中区却是 40pt × 58pt，
而 40pt × 屏高的不可见区域还会吞掉下层应用的点击。

## 方案（为什么不是直接把窗口改窄）

直接把 overlay 窗口改成 1pt 宽会裁掉线条/图标/名称，视觉层必须保留 40pt 宽。
但 macOS 的鼠标事件只会投递给光标下最上层的**窗口**：只要窗口
`ignoresMouseEvents = false`，40pt 宽窗口内所有点击都会被它吃掉且无法转交下层。
所以拆成两层：

1. **视觉层** `EdgeDockOverlayWindow`：保持 40pt 宽 × 屏高，**全程
   `ignoresMouseEvents = true`**。点击一律穿透给下层应用，40pt 盲区消失。
2. **命中层** `EdgeDockHitStripWindow`：贴屏幕边缘的 **1pt 宽**小窗口，
   高度 = 线条条本体（`58×n + 4×(n-1)`，屏幕内居中），比视觉层高一级
   （floating+6）。只有它接收 hover/点击/双击，纵向按
   `EdgeDockStripGeometry.lineIndex(atLocalY:count:)` 映射到具体线条；
   条间 4pt 间距与条带外一律不命中（宁可点空，不可取回错窗）。

几何抽成纯逻辑 `源码/Toolbox/EdgeDock/EdgeDockStripGeometry.swift`
（视觉排版与命中映射同源），并加门禁 `EdgeDockStripGeometryTests`
（`EDGE_DOCK_STRIP_GEOMETRY_OK`）。

## 关键验证：1pt 窗口能收到鼠标事件吗？

仓库旧注释写着「Overlay is 40px wide to ensure macOS delivers mouse events
reliably」，所以先用离线探针实测（当前 CLI 进程有辅助功能权限，可直接
`CGEventPost`）：

- 建一个 `width = 1` 的 borderless 窗口贴在屏幕左边缘（`level = floating+5`）；
- 合成 `mouseMoved` 到 `x = 0.5`、再 `leftMouseDown`：
  窗口的 tracking area **收到** `mouseEntered` / `mouseMoved` / `mouseDown`
  （`DOWN local=(0.5, 100.0)`）；
- 光标移到屏幕内 `x = 20`：**收到** `mouseExited`。

结论：1pt 宽贴边窗口事件投递可靠，旧注释的 40pt 只是历史经验，不是硬限制。

## 验证数据

- 新门禁 `EDGE_DOCK_STRIP_GEOMETRY_OK` 全绿（1pt 宽度、index 0 在最上、
  4pt 间距死区、上下越界不命中、满屏条数下每条都能命中）。
- `./build.sh` 全绿（十道门禁，0 错误 0 警告）。
- 真机复验判据（交付后由李工点验）：
  - 鼠标离屏幕边缘 > 1pt：线条不放大、不弹名称、点击穿透到下层应用；
  - 贴边 1pt 内且正对某条线：线放大 + 出名称/图标；单击取回并锁定；
    锁定灰线双击 = 彻底解除吸附。

## 沉淀的通用规则

1. **「命中区」与「视觉区」解耦时，必须靠窗口边界而不是视图边界**：
   透明窗口只要接收鼠标，就会按**窗口 frame** 吞事件，视图再窄也没用；
   要真正只在边缘可操作，就用一个独立的小窗口当命中层，视觉层
   `ignoresMouseEvents = true` 全程穿透。
2. **视觉与命中共享几何时必须抽纯逻辑 + 门禁**：否则「看着点中了却取回
   别的窗口」这类错位只会在真机上偶发，日志里查不出来。
3. **「窗口太窄收不到鼠标事件」不是 macOS 的限制**：1pt 贴边窗口实测正常；
   以后遇到同类需求先做 30 行探针，不要靠旧注释拍脑袋。
