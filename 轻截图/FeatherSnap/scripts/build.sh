#!/bin/bash
# 轻截图 build.sh — SPM 编译 + 组装 .app + ad-hoc 签名（无 Xcode 工作流）
# 用法: ./scripts/build.sh [release|debug]
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${1:-release}"
APP_NAME="轻截图"
BUNDLE_ID="com.feathersnap.app"

echo "▶ swift build (-c $CONFIG)..."
swift build -c "$CONFIG" --product FeatherSnap

BIN="$(swift build -c "$CONFIG" --show-bin-path)/FeatherSnap"
[ -x "$BIN" ] || { echo "✗ 未找到可执行文件: $BIN"; exit 1; }

APP="build/${APP_NAME}.app"
rm -rf "build"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/FeatherSnap"
cp resources/Info.plist "$APP/Contents/Info.plist"
printf 'APPL%s' '????' > "$APP/Contents/PkgInfo"

echo "▶ 签名（固定证书，保证屏幕录制授权跨版本持久）..."
# 与工具箱同一策略：固定证书签名 + 显式 Designated Requirement。
# TCC 以签名身份识别应用——证书与 identifier 不变，则重建后无需重新授权。
# 证书优先级：FeatherSnap Developer > Toolbox Developer > ad-hoc（仅本地临时用）
SIGNING_IDENTITY="${FEATHERSNAP_SIGNING_IDENTITY:-}"
if [ -z "$SIGNING_IDENTITY" ]; then
    if security find-identity -v -p codesigning | grep -q "FeatherSnap Developer"; then
        SIGNING_IDENTITY="FeatherSnap Developer"
    elif security find-identity -v -p codesigning | grep -q "Toolbox Developer"; then
        SIGNING_IDENTITY="Toolbox Developer"
    fi
fi

if [ -n "$SIGNING_IDENTITY" ]; then
    # 不显式传 -r：默认 DR 基于证书 CN + identifier，重建后保持不变（同工具箱策略）
    codesign --force --sign "$SIGNING_IDENTITY" "$APP"
    echo "已签名 ($SIGNING_IDENTITY)"
else
    codesign --force --sign - "$APP" 2>/dev/null
    echo "⚠️ 未找到固定证书身份，已回退 ad-hoc（每次重建需重新授权屏幕录制权限）"
fi

echo "✅ 完成: $(pwd)/$APP"

# 防呆：菜单栏应用常驻后台，重建后旧进程仍持有旧代码（2026-08-24 实测：
# 修复已落盘但用户验证的仍是昨天启动的实例）。检测到运行中的实例则自动重启。
STALE_PIDS="$(pgrep -x FeatherSnap 2>/dev/null || true)"
if [ -n "$STALE_PIDS" ]; then
    echo "▶ 检测到运行中的旧实例 (pid: $(echo $STALE_PIDS | tr '\n' ' '))，自动重启以加载新二进制..."
    kill $STALE_PIDS 2>/dev/null || true
    sleep 1
    open "$APP"
    echo "   ✅ 已用新构建重启"
else
    echo "   启动: open \"$APP\"   （首次使用请在 系统设置→隐私与安全性→屏幕录制 中授权）"
fi
