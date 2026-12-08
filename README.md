# 调度中心 Pro / 工具箱

一个运行在 macOS 上的菜单栏窗口调度工具：外接屏息屏、晾衣绳剪贴板、截图与本地 OCR、边缘吸附（细线 / 悬浮球）、Mission Control 增强、清理模式与鼠标滚轮方向反转。

- **当前版本**：`2.1.2`（真源 = `源码/Toolbox/Info.plist` 的 `CFBundleShortVersionString`；`CFBundleVersion` 由构建脚本自动盖时间戳）
- **环境**：Apple Silicon / macOS 14.2+ / Xcode Command Line Tools（无 Xcode 工程，`swiftc` 直接编译）

## 主要特性

- **外接屏息屏**：一键只关外接显示器（DDC 硬件息屏 + 全黑遮罩兜底），息屏时菜单栏图标染黑，内建屏继续工作；退出/休眠自动点亮
- **晾衣绳剪贴板**：纯公开 API 阶梯退避感知（关闭零驻留），快捷键在屏幕顶部呼出晾衣绳，支持 Pin 钉住、摘下悬浮、跨应用拖放与双击自动直贴
- **截图与原位 OCR**：区域截图 / 贴图 + 标注 + 剪贴板导出 + 工具栏本地 Vision OCR（简繁中英三语原位实况文本划选复制）
- **边缘 Dock（EdgeDock）**：支持「侧边细线」与「桌面悬浮球 + 气泡列表」两种外观；按住 `fn` 预览、点击呼出锁定、右键快捷菜单，悬浮球自动跟随新吸附的屏幕与位置，显示器热插拔自动救援
- **Mission Control 增强**：悬停缩略图关闭 / 最小化 / 最大化，⌘Q / ⌘W
- **清理模式**：锁定全键盘，长按 ⌘L 解锁
- **鼠标滚轮反转与平滑**：独立线程仅监听滚轮事件，基于 IOHID 硬件归因区分鼠标与触控板（触控板原样放行），提供两段惯性平滑、首格保底与高速回弹去抖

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

## 仓库结构与多设备协作

本项目以东京私有 Git 仓库（`ssh://ubuntu@43.133.3.183/home/ubuntu/git/toolbox.git`，`tokyo`）为唯一代码真源，并在 `main` 更新时自动镜像纯文件到网盘 `/home/ubuntu/网盘/调度中心Pro/`；`安装包/`、`归档/`、`软件网站/` 只在本地维护。

```
调度中心Pro/
├── AGENTS.md                 # 智能体入口与多设备协作规范
├── PROJECT_CONVENTIONS.md    # 项目约定（红线、发布、并行规范）
├── 项目进度.md               # 当前版本、已上线功能与里程碑总览
├── build.sh                  # 唯一构建入口（仅在 Mac 上执行）
├── 文档/                     # 决策记录（踩坑归档）
└── 源码/
    ├── Toolbox/              # Swift 应用源码
    ├── Tests/                # 构建门禁回归用例
    └── 诊断工具/             # MC 等离线诊断脚本
```

## 开发与协作

- **动手前必读**：`AGENTS.md` → `PROJECT_CONVENTIONS.md` → `项目进度.md`。
- **严禁直接改网盘目录或直推 `main`**：其他设备/智能体开发必须基于 `tokyo/main` 单独开 `task/*` 分支并推回 `tokyo`，回到 Mac 跑通 `./build.sh` 并真机验收后再合并进 `main`。

## 常见问题

**构建提示找不到 `swiftc`**

```bash
xcode-select --install
```

**签名身份不同**

```bash
TOOLBOX_SIGNING_IDENTITY="Your Certificate Name" ./build.sh
```
