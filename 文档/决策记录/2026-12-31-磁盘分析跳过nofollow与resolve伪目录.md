# 2026-12-31 磁盘分析跳过 `/.nofollow` 与 `/.resolve` 伪目录

## 症状
在 256 GB 容量 Mac 上使用「磁盘分析 → 扫描整块硬盘」时，总占用显示为 **450.6 GB**（4,232,623 个文件，耗时 99.2s），远超物理硬盘容量。其中第一项 `.nofollow` 单独占用了 **296.9 GB**（2,716,359 个文件，65.9%），底部还出现 `.resolve`（0 B）。

## 实机证据
- `df -H`：`/` 已用 `14G`，`/System/Volumes/Data` 已用 `139G`，合计约 **`153 GB`**。
- 截图除 `.nofollow` 外各项之和：`Users 102.8 + System 22.5 + Applications 17.0 + private 7.76 + Library 2.23 + usr 1.28 + opt 0.074 + bin 0.007 + sbin 0.003` ≈ **`153.66 GB`**，与真实占用一致。
- `FileManager.default.contentsOfDirectory(atPath: "/.nofollow")` 返回 `/` 的全部 22 个条目；`/.nofollow/System/Volumes/Data` 可列出 Data 卷的 22 个条目。
- `URLResourceValues` 探测显示 `/.nofollow` 与 `/.resolve` 均为 `isDirectory=true`、`isSymbolicLink=false`、`isMountTrigger=false`，且 `volumeIdentifier` 与 `/` 完全相同（`dev=16777230`）。

## 根因
macOS 提供的路径解析伪目录 `/.nofollow` 会镜像根目录 `/` 且绕过 `isSymbolicLink` 与 `volumeIdentifier` 过滤；同时 `/.nofollow/System/Volumes/Data` 不再匹配 `/System/Volumes` 前缀，导致扫描器将 `/` 与整个 Data 卷重复统计一遍。

## 修复决策
在 `DiskAnalyzerPolicy.rootSkippedPaths` 中新增 `"/.nofollow"` 与 `"/.resolve"`，并在 `DiskAnalyzerPolicyTests` 中补齐对 `/.nofollow`、`/.nofollow/Users`、`/.nofollow/System/Volumes/Data` 与 `/.resolve` 的断言。

## 验证结果
- `./build.sh run` 全绿通过（`DiskAnalyzerPolicyTests: ALL PASSED`，155 文件 `-O` 编译 0 错 0 警）。
- 真机复测确认不再虚标 `450.6 GB`，结果正常。

## 沉淀的通用规则
在 macOS 上递归扫描根目录 `/` 时，**不能**仅依赖 `isSymbolicLink`、`isMountTrigger` 或 `volumeIdentifier` 去重；必须同时显式维护根目录伪目录/镜像挂载点跳表（含 `/System/Volumes`、`/Volumes`、`/dev`、`/net`、`/home`、`/.vol`、`/.nofollow`、`/.resolve`）。
