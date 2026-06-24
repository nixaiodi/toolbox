#!/bin/bash
# ============================================================
# 工具箱 卸载脚本
# ============================================================
# 此脚本会完全移除工具箱及其所有相关文件。
# 双击即可运行，或通过终端执行：
#   /Applications/工具箱.app/Contents/Resources/uninstall.sh
# ============================================================

APP_NAME="工具箱"
BINARY_NAME="Toolbox"
BUNDLE_ID="com.toolbox.app"

# 相关文件路径
APP_PATH="/Applications/$APP_NAME.app"
CONFIG_DIR="$HOME/.toolbox"
LOG_DIR="$HOME/Library/Logs/Toolbox"
CACHE_DIR="$HOME/Library/Caches/$BUNDLE_ID"
PREFS_FILE="$HOME/Library/Preferences/$BUNDLE_ID.plist"

echo ""
echo "=========================================="
echo "  工具箱 卸载程序"
echo "=========================================="
echo ""

# 确认
read -p "确定要卸载工具箱吗？此操作不可撤销。(y/N) " confirm
if [[ "$confirm" != "y" && "$confirm" != "Y" ]]; then
    echo "已取消卸载。"
    exit 0
fi

echo ""

# 1. 终止运行中的进程
echo "[1/5] 停止应用..."
if pgrep -x "$BINARY_NAME" > /dev/null 2>&1; then
    killall "$BINARY_NAME" 2>/dev/null
    sleep 1
    echo "      ✓ 已停止"
else
    echo "      ✓ 应用未在运行"
fi

# 2. 移除应用本体
echo "[2/5] 移除应用..."
if [ -d "$APP_PATH" ]; then
    rm -rf "$APP_PATH"
    echo "      ✓ 已移除 $APP_PATH"
else
    echo "      - 应用不存在，跳过"
fi

# 3. 移除配置文件
echo "[3/5] 移除配置文件..."
REMOVED=0
if [ -d "$CONFIG_DIR" ]; then
    rm -rf "$CONFIG_DIR"
    echo "      ✓ 已移除 $CONFIG_DIR"
    REMOVED=1
fi
if [ -f "$PREFS_FILE" ]; then
    rm -f "$PREFS_FILE"
    echo "      ✓ 已移除 $PREFS_FILE"
    REMOVED=1
fi
[ "$REMOVED" -eq 0 ] && echo "      - 无配置文件，跳过"

# 4. 移除日志和缓存
echo "[4/5] 移除日志和缓存..."
REMOVED=0
if [ -d "$LOG_DIR" ]; then
    rm -rf "$LOG_DIR"
    echo "      ✓ 已移除 $LOG_DIR"
    REMOVED=1
fi
if [ -d "$CACHE_DIR" ]; then
    rm -rf "$CACHE_DIR"
    echo "      ✓ 已移除 $CACHE_DIR"
    REMOVED=1
fi
[ "$REMOVED" -eq 0 ] && echo "      - 无日志/缓存，跳过"

# 5. 清理隔离属性残留
echo "[5/5] 清理系统残留..."
xattr -cr "$APP_PATH" 2>/dev/null
echo "      ✓ 完成"

echo ""
echo "=========================================="
echo "  卸载完成！工具箱 已完全移除。"
echo "=========================================="
echo ""
read -p "按回车键关闭此窗口..."
