# 开源剪贴板项目调研（2026-08-21）

> **这个文件夹是什么**：为「工具箱」开发新功能**剪切板** 前做的 GitHub 开源项目调研。
> 里面只有两类东西：
> 1. `源码/` —— 从 GitHub 浅克隆（`--depth 1`，无历史记录）的 25 个开源剪贴板项目源码，仅用于阅读分析，**不参与本项目构建**；
> 2. `技术方案与能耗评估报告.md` —— 调研结论报告。
>
> **如何清理**：不需要时直接删除整个 `开源剪贴板项目调研/` 文件夹即可，无任何外部依赖。
> （该文件夹已加入 `.gitignore`，不会污染仓库。）

## 关键发现速览（详见评估报告）

1. **macOS 公开 API 下只能轮询 `NSPasteboard.changeCount`**——Maccy 0.5s、Clipy 500ms、Flycut 1s、CopyQ 500ms+5s tolerance、EcoPaste 120ms……无一例外；Windows/Linux 才有事件驱动。轮询是平台限制，不是设计缺陷。
2. **节能三板斧**（开源界只有 tinycast/CopyQ 部分做到）：timer tolerance 合并唤醒 + 场景化启停（用户切换停表）+ 动态间隔（闲置放宽）。动态间隔无人做过，是差异化机会。
3. **捕获+写回零新增权限**；模拟粘贴所需辅助功能权限本项目已具备。
4. **必抄细节**：防自捕获标记、concealed/transient 敏感过滤、密码管理器黑名单、大内容只哈希长度的两级去重门、小内联大外置分层存储、5MB 大小上限。
5. **Tauri/Electron 技术路线排除**：常驻 WebView 数百 MB 内存（QuickClipboard 低占用模式自证），与极低能耗红线冲突。

## 调研背景

- 本项目（调度中心Pro / 工具箱）是 **原生 macOS Swift 应用**（菜单栏常驻、事件驱动、极低能耗红线）。
- 因此调研重点：macOS 原生（Swift/AppKit）剪贴板实现 > 跨平台方案（技术参考）> 同步类（未来扩展）> Linux 机制参考。

## 项目清单（按类别）

### A. macOS 原生（与本项目技术栈一致，重点分析）
| 项目 | Stars | 语言 | 说明 |
|---|---|---|---|
| p0deje/Maccy | ~21.3k | Swift | macOS 剪贴板管理标杆 |
| Clipy/Clipy | ~8.8k | Swift | 经典老牌 |
| TermiT/Flycut | ~2.7k | ObjC | 开发者向老牌 |
| abue-ammar/tinycast | ~1.7k | Swift | 原生启动器+剪贴板历史 |
| FuzzyIdeas/Clop | ~1.6k | Swift | 剪贴板内容优化器 |
| yuzeguitarist/Deck | ~1.4k | Swift | 新一代原生隐私剪贴板 |
| samirpatil2000/Buffer | ~0.4k | Swift | 轻量隐私剪贴板 |
| Dhahd/ClipPocket | ~0.2k | Swift | 轻量剪贴板 |
| akalikbergenov/cyclop | ~0.2k | Swift | 刘海区剪贴板历史 |
| sindresorhus/Pasteboard-Viewer | ~0.8k | Swift | 粘贴板结构调试工具 |

### B. 跨平台（技术方案与功能参考）
| 项目 | Stars | 技术栈 | 说明 |
|---|---|---|---|
| hluk/CopyQ | ~12.2k | C++/Qt | 功能最全的跨平台剪贴板 |
| EcoPasteHub/EcoPaste | ~7.3k | Tauri/Rust/TS | 中文社区最热门 |
| Slackadays/Clipboard | ~5.9k | C++ | CLI 型剪贴板 |
| jimuzhe/tiez-clipboard | ~2.5k | Tauri/TS | 中文，贴纸式交互 |
| mosheng1/QuickClipboard | ~1.9k | Tauri2/Rust/React | 中文，Win/Android |
| PasteBar/PasteBarApp | ~2.1k | Tauri/React/TS | Mac/Win 免费剪贴板 |
| 0PandaDEV/Qopy | ~0.4k | Electron/Vue | 轻量跨平台 |
| Y-ASLant/ElegantClipboard | ~0.5k | Rust | 低占用剪贴板 |

### C. 跨设备同步类（未来扩展参考）
| 项目 | Stars | 技术栈 | 说明 |
|---|---|---|---|
| Jeric-X/SyncClipboard | ~4.9k | C# | 跨平台剪贴板同步 |
| CrossPaste/crosspaste-desktop | ~2.3k | Kotlin/Compose | 万能粘贴板 |
| Sathvik-Rao/ClipCascade | ~1.9k | Python | 端到端加密同步 |
| UniClipboard/UniClipboard | ~1.6k | Rust | P2P 本地优先同步 |

### D. Linux / 机制参考（捕获机制与存储设计）
| 项目 | Stars | 技术栈 | 说明 |
|---|---|---|---|
| sentriz/cliphist | ~1.5k | Go | Wayland 剪贴板+多媒体 |
| Tudmotu/gnome-shell-extension-clipboard-indicator | ~1.2k | JS | GNOME 最流行，轮询机制典型样本 |
| SUPERCILEX/clipboard-history (Ringboard) | ~0.5k | Rust | SQLite 剪贴板存储设计 |

## 未克隆但值得知道的项目
- **microsoft/PowerToys**（Windows，仓库过大未克隆）：其 Advanced Paste / 粘贴为文件 模块可作功能参考；Windows 11 自带 Win+V 历史是系统级方案。
- **espanso/espanso**（Rust 文本展开器）：全平台事件驱动剪贴板/输入注入的工程实现可参考。
- **KDE Klipper / GPaste**：Linux 桌面内置方案。
- **Apple 通用剪贴板（Universal Clipboard）**：系统私有实现，第三方无法接入，只能自建同步。
