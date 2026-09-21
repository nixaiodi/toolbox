# 调度中心 Pro / 工具箱

一个运行在 macOS 上的菜单栏窗口调度工具：窗口排列、边缘吸附（EdgeDock）、调度中心增强、截图、剪切板历史、清理模式与滚轮方向翻转。

- **当前版本**：`2.1.0`（真源 = `源码/Toolbox/Info.plist` 的 `CFBundleShortVersionString`；`CFBundleVersion` 由构建脚本自动盖时间戳）
- **环境**：Apple Silicon / macOS 14.2+ / Xcode Command Line Tools（无 Xcode 工程，`swiftc` 直接编译）

## 主要特性

- **边缘 Dock（EdgeDock）**：窗口拖到屏幕边缘吸附隐藏成一条细线，悬停预览、点击取回、⌃⌥ 钉住；显示器热插拔自动迁移
- **窗口排列**：拖拽窗口到屏幕顶部，选择左半屏 / 全屏 / 右半屏；120 秒内再次 Snap 到同一区段即可撤销
- **Mission Control 增强**：悬停缩略图关闭 / 最小化 / 最大化，⌘Q / ⌘W
- **截图**：⌥A 区域 / ⌥F 全屏 / ⌥D 上次区域 / ⌥T 贴图 + 标注 + 历史
- **剪切板历史**（⌥V 呼出）：全量记录，分类面板、搜索、一键回贴
- **清理模式**：锁定全键盘，长按 ⌘L 解锁
- **滚轮方向翻转**：只翻转鼠标滚轮，触控板不受影响

## 构建与安装

```bash
./build.sh          # 门禁 + 编译 + 签名 → 安装包/当前版本/工具箱.app
./build.sh run      # 构建后直接启动
```

覆盖安装：

```bash
rm -rf /Applications/工具箱.app
ditto 安装包/当前版本/工具箱.app /Applications/工具箱.app
open -a /Applications/工具箱.app
```

> 换签名身份会丢失已授予的系统权限；同一签名覆盖安装不受影响。

## 权限配置

首次运行在「系统设置 → 隐私与安全性」授予：

- **辅助功能**：检测窗口位置、移动与缩放窗口
- **屏幕录制**：获取窗口内容与标题

## 项目结构

目录已按中文文件夹归类，详见 [`目录说明.md`](目录说明.md)。

```
调度中心Pro/
├── AGENTS.md / PROJECT_CONVENTIONS.md / 产品优化清单.md / build.sh   # 根目录入口
├── 源码/Toolbox|Tests|诊断工具
├── 文档/决策记录|评估报告|设计方案|能耗调研
├── 软件网站/官网|旧版-功能站
├── 安装包/当前版本|历史备份
└── 归档/   # 过期与过程产物
```

## 开发与并行协作

- **动手前必读**：`AGENTS.md` → `PROJECT_CONVENTIONS.md` → `产品优化清单.md`。
- **一个任务一个分支/worktree**；提交前 `./build.sh` 必须全绿。
- 踩坑写 `文档/决策记录/`。
- 本仓库当前**没有远端**，commit 后不要 push。

## 常见问题

**构建提示找不到 `swiftc`**

```bash
xcode-select --install
```

**签名身份不同**

```bash
TOOLBOX_SIGNING_IDENTITY="Your Certificate Name" ./build.sh
```
