# 剪切板热键 CGEventTap 兜底（F-5）

**日期**：2026-09-15　**任务**：F-5　**结论**：绝不能只靠 Carbon RegisterEventHotKey

## 现象

用户报修：部分界面按 ⌥V 剪切板不呼出，字符被打进输入框。

## 根因

Carbon `RegisterEventHotKey` 的事件在「输入法激活态 / 对方 App 装了事件监听（企业微信、Electron 系）」等场景下会被抢派发给前台输入框，热键回调不触发。这是系统分发层的问题，App 侧无参数可调。

## 为什么绝不能换一种做法

- **Carbon 仍是主路**：进程空闲零唤醒，符合能耗最优红线①；兜底 handler 经统一 `EventTapManager` 挂载（keyDown 已在统一 tap 掩码内，KeyboardInterceptor 早就在听 keyDown——**不新增 tap、不新增唤醒源**），两者并存。
- **兜底 handler 必须 `needsDefaultTap`（消费事件）**：listen-only 不能吞事件，组合键仍会打进输入框——只改回 listen-only = 缺陷重现。
- **Tap 掩码只听 `keyDown`**：加 `flagsChanged` 会让每次按修饰键也唤醒回调；组合键的 keyDown 自带修饰位，无需 flagsChanged。
- **非匹配键必须放行**（`.passthrough`）：否则整个系统键盘被吞。
- **tap 被系统禁用的恢复由 EventTapManager 统一处理**（`.tapDisabledByTimeout/.tapDisabledByUserInput` → 重新使能），handler 侧不得自行重建。
- **双路去重（0.15s）必须有，但计时必须用 `CFAbsoluteTimeGetCurrent()`**：
  ⚠ 2026-09-15 实测踩坑——`CFAbsoluteTime` 是 CoreFoundation 的**类型别名**（= Double），
  `CFAbsoluteTime()` 在 Swift 里是 `Double()` = **0.0**，delta 恒 0 → 去重把唯一一次触发全部拦掉 → **热键完全失效**（当日用户报修）。
  全仓库同类误用 6 处已一并修复（含截图性能埋点一直在上报 0ms 的假数据）。
  EdgeDock 模块一直用的是正确的 `CFAbsoluteTimeGetCurrent()`，新代码照它写。

## 能耗权衡（红线①的显式豁免）

统一 tap 已含 keyDown 掩码（MC 增强的 KeyboardInterceptor），剪切板 handler 挂上去后**增量唤醒成本为零**；
回调为一次 O(1) 键值+修饰位比较（微秒级）。换取：全界面热键呼出可靠性。
