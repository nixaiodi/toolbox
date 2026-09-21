#!/bin/bash
# ============================================================
# 工具箱 卸载脚本
# ============================================================
# 此脚本会移除工具箱应用，并（可选）删除真实数据目录。
# 双击即可运行，或通过终端执行：
#   /Applications/工具箱.app/Contents/Resources/uninstall.sh
#
# A-5（2026-09-08）：旧脚本只删 ~/.toolbox，而真实数据在
#   Application Support/Toolbox 或用户自定义根（toolboxStorageRoot），
#   含剪贴板明文库与截图历史，卸载后残留。现改为读取真实 root。
# ============================================================

set -euo pipefail

APP_NAME="工具箱"
BINARY_NAME="Toolbox"
BUNDLE_ID="com.toolbox.app"

APP_PATH="/Applications/$APP_NAME.app"
LOG_DIR="$HOME/Library/Logs/Toolbox"
CACHE_DIR="$HOME/Library/Caches/$BUNDLE_ID"
PREFS_FILE="$HOME/Library/Preferences/$BUNDLE_ID.plist"
LEGACY_DIR="$HOME/.toolbox"
DEFAULT_DATA_ROOT="$HOME/Library/Application Support/Toolbox"

echo ""
echo "=========================================="
echo "  工具箱 卸载程序"
echo "=========================================="
echo ""

read -p "确定要卸载工具箱吗？此操作不可撤销。(y/N) " confirm
if [[ "$confirm" != "y" && "$confirm" != "Y" ]]; then
    echo "已取消卸载。"
    exit 0
fi

echo ""

# 解析真实数据根目录：UserDefaults toolboxStorageRoot 优先，空则默认
DATA_ROOT="$DEFAULT_DATA_ROOT"
if command -v defaults >/dev/null 2>&1; then
    CUSTOM_ROOT="$(defaults read "$BUNDLE_ID" toolboxStorageRoot 2>/dev/null || true)"
    if [[ -n "${CUSTOM_ROOT}" ]]; then
        DATA_ROOT="$CUSTOM_ROOT"
    fi
fi

echo "数据根目录：$DATA_ROOT"

# 1. 终止运行中的进程
echo "[1/6] 停止应用..."
if pgrep -x "$BINARY_NAME" > /dev/null 2>&1; then
    killall "$BINARY_NAME" 2>/dev/null || true
    sleep 1
    echo "      ✓ 已停止"
else
    echo "      ✓ 应用未在运行"
fi

# 2. 移除应用本体
echo "[2/6] 移除应用..."
if [ -d "$APP_PATH" ]; then
    rm -rf "$APP_PATH"
    echo "      ✓ 已移除 $APP_PATH"
else
    echo "      - 应用不存在，跳过"
fi

# 3. 敏感历史数据（剪贴板/截图）——单独确认
echo "[3/6] 历史数据（剪贴板库 / 截图历史，可能含敏感内容）..."
HAS_HISTORY=0
for sub in Clipboard Screenshots ScreenshotHistory; do
    if [ -e "$DATA_ROOT/$sub" ]; then
        HAS_HISTORY=1
        break
    fi
done
if [ "$HAS_HISTORY" -eq 1 ]; then
    echo "      将删除："
    for sub in Clipboard Screenshots ScreenshotHistory; do
        [ -e "$DATA_ROOT/$sub" ] && echo "        - $DATA_ROOT/$sub"
    done
    read -p "      是否删除上述历史数据？(y/N) " del_hist
    if [[ "$del_hist" == "y" || "$del_hist" == "Y" ]]; then
        for sub in Clipboard Screenshots ScreenshotHistory; do
            if [ -e "$DATA_ROOT/$sub" ]; then
                rm -rf "$DATA_ROOT/$sub"
                echo "      ✓ 已删除 $sub"
            fi
        done
        # 数据根若已空则一并移除
        if [ -d "$DATA_ROOT" ] && [ -z "$(ls -A "$DATA_ROOT" 2>/dev/null)" ]; then
            rmdir "$DATA_ROOT" 2>/dev/null || true
        fi
    else
        echo "      ✓ 已保留历史数据：$DATA_ROOT"
    fi
else
    echo "      - 未发现历史数据目录"
fi

# 4. 配置 / 偏好 / 旧版残留
echo "[4/6] 移除配置文件..."
REMOVED=0
if [ -f "$PREFS_FILE" ]; then
    rm -f "$PREFS_FILE"
    echo "      ✓ 已移除 $PREFS_FILE"
    REMOVED=1
fi
if [ -d "$LEGACY_DIR" ]; then
    rm -rf "$LEGACY_DIR"
    echo "      ✓ 已移除旧版残留 $LEGACY_DIR"
    REMOVED=1
fi
# 默认数据根若为空目录也清掉
if [ -d "$DEFAULT_DATA_ROOT" ] && [ -z "$(ls -A "$DEFAULT_DATA_ROOT" 2>/dev/null)" ]; then
    rmdir "$DEFAULT_DATA_ROOT" 2>/dev/null || true
    echo "      ✓ 已移除空数据根 $DEFAULT_DATA_ROOT"
    REMOVED=1
fi
[ "$REMOVED" -eq 0 ] && echo "      - 无配置文件，跳过"

# 5. 日志和缓存
echo "[5/6] 移除日志和缓存..."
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

# 6. 清理隔离属性残留
echo "[6/6] 完成"
echo ""
echo "=========================================="
if [ "$HAS_HISTORY" -eq 1 ] && { [[ "$del_hist" != "y" && "$del_hist" != "Y" ]]; }; then
    echo "  卸载完成。历史数据已保留在："
    echo "    $DATA_ROOT"
else
    echo "  卸载完成！工具箱 已移除。"
fi
echo "=========================================="
echo ""
read -p "按回车键关闭此窗口..."
