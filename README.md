# 调度中心 Pro / 工具箱

一个运行在 macOS 上的窗口调度与 Mission Control 增强工具，支持自定义分屏、边缘 Dock、按键拦截与窗口高亮等功能。

## 主要特性

- Mission Control 增强：在调度中心中直接预览、切换与排列窗口
- 窗口分屏与快照布局：一键应用预设的窗口排列方案
- 边缘 Dock（EdgeDock）：屏幕边缘悬浮 Dock，快速切换窗口
- 按键与滚轮拦截：自定义快捷键触发窗口操作
- 辅助功能集成：通过 Accessibility API 读取和控制窗口

## 系统要求

- macOS 14.2 及以上
- Apple Silicon（arm64）
- Xcode Command Line Tools（提供 `swiftc` 和 SDK）

## 从源码构建

### 1. 克隆仓库

```bash
git clone <your-repo-url>
cd 调度中心Pro
```

### 2. 确认构建依赖

```bash
xcode-select --install
```

### 3. 执行构建脚本

```bash
chmod +x build.sh
./build.sh
```

构建成功后会生成 `工具箱.app`，并自动进行代码签名。

### 4. 运行

```bash
./build.sh run
```

也可以直接打开生成的应用：

```bash
open 工具箱.app
```

## 安装

构建产物位于项目根目录的 `工具箱.app`。

### 首次安装

将构建好的 `工具箱.app` 复制到 `/Applications`：

```bash
cp -R 工具箱.app /Applications/工具箱.app
```

> 如果 `/Applications` 下已有同名应用，构建脚本会在替换前自动关闭正在运行的实例。

### 覆盖更新

直接重新执行构建脚本即可，脚本会清理旧产物并生成新应用。

## 权限配置

首次运行时，需要在“系统设置”中授予以下权限：

- ** accessibility（辅助功能）**
- **Input Monitoring（输入监控）**

若功能未生效，请在“系统设置 > 隐私与安全性”中确认 `工具箱` 已勾选上述权限，然后重启应用。

## 常见问题

**构建失败，提示找不到 `swiftc`**
请先安装 Xcode Command Line Tools：
```bash
xcode-select --install
```

**应用启动后无响应**
确认已授予 Accessibility 与 Input Monitoring 权限，必要时重启应用或系统。

**签名问题导致系统拦截**
可通过环境变量指定签名身份后重新构建：
```bash
TOOLBOX_SIGNING_IDENTITY="Your Certificate Name" ./build.sh
```

## 项目结构

```
调度中心Pro/
├── Toolbox/
│   ├── App/            # 应用入口与代理
│   ├── Core/           # 窗口管理、高亮、键盘拦截等核心逻辑
│   ├── EdgeDock/       # 边缘 Dock 相关实现
│   ├── Models/         # 数据模型与设置
│   ├── Overlay/        # 覆盖层窗口与视图
│   ├── Services/       # 辅助功能、自启动、设置服务
│   ├── UI/            # 菜单栏、弹窗与设置界面
│   ├── Utils/         # 日志与窗口辅助方法
│   ├── Resources/     # 图标等资源
│   └── Info.plist     # 应用配置
├── 网站/              # 发布用的 zip 安装包
├── build.sh           # 构建脚本
└── README.md          # 本说明
```

## 版本说明

版本号遵循以下规则：

- `CFBundleShortVersionString`：主版本号，例如 `1.1.2`
- `CFBundleVersion`：`mmddhh`，例如 `080316` 表示 8 月 3 日 16 时

发版前请在 `Toolbox/Info.plist` 中同步更新这两个字段。
