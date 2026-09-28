# watch list 无出局机制 → 打字/触控板功耗回归（MC-R3 引入）

- 日期：2026-09-28
- 卡：ENERGY-E（修复落在 `task/mc-space-isolation7` v7.5，需随 DOT-3 合并回 main）
- 引入：MC-R3（`6d43663`，09-27 10:51 合入 main）——**晚于用户 9/23 的良好版本**，与 v7.x 无关（`WindowServerEvents.swift` 在 main 与 iso7 逐字节一致）

## 现象（用户 2026-09-28 报修）

v7.4 测试版：触控板单指/双指、打字均产生功耗；9/23 版本没有。

## 根因（日志实证）

1. MC-R3 为修复「高 churn 应用下 MC 无法激活」，让 **idle 期 811（windowCreated）事件也插入 watch list 并补增量 opt-in**（`scheduleWatchListOptIn` 不受 mcActive 门闩拦截）。设计假设是「有界、功耗仍为 0」。
2. 但出局机制缺失：
   - 815 移除路径（`windowOrderedIn` → remove）只对「opt-in 已生效后才升层」的窗口有效；**0.5s 节流窗内创建+升层都完成的窗口**，其 815 先于 opt-in 到达 → 永远不被投递 → wid 永远留在列表里；
   - `>128` prune 只剔「`mcLayerWindowLevel` 查询失败」的 wid——`SLSGetWindowLevel` 对死 wid 同样返回 success → prune 形同虚设。
3. 结果：watch list 只增不减。真机 9/28 实测 **328→360 个且持续 +2/几秒**；`811 到达计数 60s n=12→35`（G2「剩 811 空唤醒理论下限」被打破）。REPLACE 全集 IPC 与 WindowServer 事件投递随列表线性膨胀；IME 候选窗（打字）与系统窗 churn（触控板）本身就在制造 811/815 → 直接变成本应用功耗。

## 修复（v7.5，`WindowServerEvents.swift`）

- `watchedWids: Set<UInt32>` → `[UInt32: TimeInterval]`（wid → 插入时刻）；
- 每次插入先 TTL 清扫（45s：MC 覆盖窗只在创建后数秒内升层，过期 wid 永远不可能成为覆盖窗，出局不影响 MC-R3 兜底环），再按上限 64 逐最老；
- 删除形同虚设的 >128 level-prune；815 移除、REPLACE 语义、锚点机制不变。

## 验证口径

```bash
grep -E "811 到达计数|watch list 已更新" ~/Library/Logs/Toolbox/debug.log | tail -20
```

- 空闲（不碰 MC）时：`811 到达计数` 行应基本消失或 n 个位数；`watch list 已更新（N 个）` 的 N 应稳定在两位数以内、不再单调增长。
- MC 激活兜底不受影响：打开 MC 红点正常出现（含单屏）。
