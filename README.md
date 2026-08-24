# 调度中心 Pro / 工具箱

一个运行在 macOS 上的窗口调度工具，支持窗口排列、边缘吸附 Dock（EdgeDock）、调度中心增强与滚轮方向翻转。

## 主要特性

- **边缘 Dock（EdgeDock）**：窗口拖到屏幕边缘吸附隐藏成一条细线，悬停预览、点击取回、⌃⌥ 钉住、重启自动恢复
- **窗口排列**：拖拽窗口到屏幕顶部，选择左半屏 / 全屏 / 右半屏
- **Mission Control 增强**：在调度中心中悬停窗口缩略图即可关闭/最小化/最大化，⌘Q/⌘W 直接操作悬停窗口
- **剪切板历史**（⌥V 呼出）：全量记录复制内容，分类面板、搜索、一键回贴
- **清理模式**：一键锁定全键盘，安心擦拭屏幕与键盘；长按 ⌘L 三秒解锁，触控板不受影响
- **截图**（原独立应用「轻截图」并入）：⌥A 区域 / ⌥F 全屏 / ⌥D 上次区域 / ⌥T 贴图，
  冻结帧选区 + 标注（矩形/箭头/画笔/文字/数字/马赛克/像素橡皮擦）+ 贴图悬浮窗 + 截图历史
- **滚轮方向翻转**：仅翻转鼠标滚轮方向，触控板不受影响
- **极低能耗**：事件驱动设计，空闲时近乎零开销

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

首次运行时，需要在“系统设置 > 隐私与安全性”中授予以下权限：

- **辅助功能**：用于检测窗口位置、移动与缩放窗口
- **屏幕录制**：用于获取窗口标题以匹配窗口（应用无主窗口，需按应用内指引手动「+」添加）

应用每 5 秒自动检测权限状态，授权后无需重启即可生效；也可点击菜单栏面板中的「刷新检测」立即生效。

## 常见问题

**构建失败，提示找不到 `swiftc`**
请先安装 Xcode Command Line Tools：
```bash
xcode-select --install
```

**应用启动后无响应**
确认已授予「辅助功能」与「屏幕录制」权限（见上方权限配置），必要时重启应用。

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
│   ├── Clipboard/      # 剪切板历史
│   ├── Screenshot/     # 截图模块（原「轻截图」并入：CaptureKit/HotkeyKit/AnnotateKit/HistoryKit/UI）
│   ├── Models/         # 数据模型与设置
│   ├── Overlay/        # 覆盖层窗口与视图
│   ├── Services/       # 辅助功能、自启动、设置服务
│   ├── UI/            # 菜单栏、弹窗与设置界面
│   ├── Utils/          # 日志与窗口辅助方法
│   ├── Resources/      # 图标等资源
│   └── Info.plist     # 应用配置
├── Tests/              # 回归测试（小米兼容门禁 + 截图 SelfTest 门禁，构建时自动运行）
├── docs/               # 交互基线规格等文档
├── build.sh           # 构建脚本
└── README.md          # 本说明
```

## 版本说明

版本号遵循以下规则：

- `CFBundleShortVersionString`：主版本号，例如 `1.1.6`——**仅经作者明确同意后修改**
- `CFBundleVersion`：打包时间戳，月日时分（`mmddhhmm`），例如 `08211634` 表示 8 月 21 日 16 时 34 分

`CFBundleVersion` 由 `build.sh` 在每次打包时自动生成，无需手动更新；源码中的该字段仅为占位。
