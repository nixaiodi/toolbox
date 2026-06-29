#!/bin/bash
# 工具箱 一键安装脚本
set -euo pipefail

APP_NAME="工具箱"
INSTALL_DIR="/Applications"
SRC="$(cd "$(dirname "$0")" && pwd)/$APP_NAME.app"

if [[ ! -d "$SRC" ]]; then
  echo "错误：找不到 $SRC"
  exit 1
fi

# 杀掉正在运行的旧版本
pkill -f "$APP_NAME" 2>/dev/null || true
sleep 0.5

# 复制到 /Applications
cp -R "$SRC" "$INSTALL_DIR/"

echo "安装完成！"
echo "应用已安装到: $INSTALL_DIR/$APP_NAME.app"
echo ""

# 请求辅助功能权限提示
echo "首次运行请在 系统设置 → 隐私与安全性 → 辅助功能 中授权本应用。"
echo ""

open "$INSTALL_DIR/$APP_NAME.app"
