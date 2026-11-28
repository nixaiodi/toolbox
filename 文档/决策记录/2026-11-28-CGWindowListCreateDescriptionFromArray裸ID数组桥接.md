# 2026-11-28 `CGWindowListCreateDescriptionFromArray` 传 `[NSNumber]` 静默返回空数组导致 MC 失效

## 症状

`2.1.2.1126Z (11261532)`（`BUGFIX-1` 合入后版本）运行后，打开调度中心（Mission Control）不再激活红点，悬浮缩略图无任何小红点、`⌘W`/`⌘Q` 无效。

## 实机证据

1. 运行日志 `~/Library/Logs/Toolbox/debug.log` 中出现连续：
   - `Burst ignored (not host, n=2, channel=adjacent)`
   - 全程无 `MC 突发信号`、`MC 覆盖窗命中` 或 `Mission Control activated`。
2. 本机 `swift -e` 实测（macOS 27.2.1 build `26B131`，`wmPids=[1093] dockPids=[1355]`）：
   - 传入 `wids.map { NSNumber(value: $0) } as CFArray`：`CGWindowListCopyWindowInfo` 有 3 个宿主窗口，但 `CGWindowListCreateDescriptionFromArray` 返回 `desc count=0`（空数组 `[]`，非 `nil`）。
   - 改为 `CFArrayCreate(nil, ptrs, count, nil)` 传入裸 `CGWindowID`（`UnsafeRawPointer(bitPattern: UInt(wid))`）：正确返回 3 条描述，其中 `wid=15176`（Wallpaper）`onscreen=1`，`wid=19388`（WM layer=16 离屏窗）`onscreen=nil`。

## 根因

`BUGFIX-1` 在 `WindowServerEvents.activeHostMCOverlayExists(in:)` 中使用了 `CGWindowListCreateDescriptionFromArray(idArray)`，并将 `idArray` 构造为 `[NSNumber] as CFArray`。

CoreGraphics C API `CGWindowListCreateDescriptionFromArray(CFArrayRef windowArray)` 要求传入存放裸 `CGWindowID` 值（cast 为 `const void *`、无对象引用回调 `callbacks = nil`）的 `CFArray`，而非 `NSNumber`/`CFNumber` 对象数组。传入 `[NSNumber]` 时不报错也不返回 `nil`，而是静默返回空数组 `[]`，导致 `activeHostMCOverlayExists(in:)` 恒返回 `false`：

- `isHostMCOverlayWindow(wid:)` 恒为 `false` → `811` 相邻突发与 `815` ordered-in 通道全灭；
- `mcOverlayWindowsGone()` 恒为 `true` → 即使经其他通道激活也会被看门狗/失活复检立即强制关闭。

## 修复决策

1. 新增纯逻辑+桥接模块 `源码/Toolbox/Core/MCOverlayWindowPolicy.swift`，使用 `CFArrayCreate(nil, buf.baseAddress, buf.count, nil)` 构造裸 `CGWindowID` `CFArray`，并统一在屏宿主 `layer 2–19`（排除 `Wallpaper`）判据（`kCGWindowIsOnscreen` 使用 `(as? NSNumber)?.boolValue == true`）。
2. `WindowServerEvents.activeHostMCOverlayExists(in:)` 改为调用 `MCOverlayWindowPolicy`。
3. 新增门禁测试 `源码/Tests/MCOverlayWindowPolicyTests.swift` 并接入 `build.sh`（校验裸指针元素、过滤 `0`、`CGWindowListCreateDescriptionFromArray` 实测非空返回及边界判据）。

## 验证数据

- `./build.sh` 全部门禁通过，含 `MC_OVERLAY_WINDOW_POLICY_OK`、82 条截图 SelfTest、UIProbe 及全量 77 文件 `-O` 编译（0 错 0 警）。

## 沉淀的通用规则

1. **禁止向 `CGWindowListCreateDescriptionFromArray` 传入 `[NSNumber] as CFArray`**：必须使用 `CFArrayCreate(..., nil)` 构造裸 `CGWindowID` 指针数组，并通过 `MCOverlayWindowPolicy` 复用与门禁保护。
2. **CoreGraphics/SkyLight 包装函数不得只测「不崩溃」，必须做实机真值回归**：返回空数组与返回 `nil` 语义截然不同，未覆盖实值校验会在编译全绿下静默失效。
3. **Swift `compactMap` 遇双层可选链陷阱**：目标数组类型为 `[T?]` 时，闭包返回的 `T?` 会被提升为 `T??`，`nil` 不会被 `compactMap` 滤除；过滤条件应显式 `for ... where` 或 `.filter`。
